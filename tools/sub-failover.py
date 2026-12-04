#!/usr/bin/env python3
"""Pick a working server from a subscription and keep the local sing-box on it.

Зачем: клиент на сервере (AG Unlocker, ИИ, что угодно) обычно прибит к одному
адресу. Адрес умирает — умирает всё. Здесь наоборот: скрипт забирает подписку,
проверяет каждый ключ настоящим туннелем и собирает sing-box из тех, что реально
ответили. Пока хоть один жив, локальный прокси на 127.0.0.1:1080 работает.

Дополнительно скрипт может завернуть трафик API в этот же прокси прозрачно:
nftables перенаправляет TCP/443 на адреса `--api-hosts` в redirect-inbound
sing-box. Так уже запущенный процесс (например, ИИ) начинает ходить через
рабочий сервер без перезапуска и без переменных HTTPS_PROXY.

Запуск:
  sub-failover.py --user <имя>
  sub-failover.py --url https://node.example.com/sub/TOKEN --dry-run -v
  sub-failover.py --user <имя> --api-hosts <api-хост>,<api-хост>

Ключи и токены никуда не печатаются: в лог идут только подписи серверов.
"""

from __future__ import annotations

import argparse
import base64
import fcntl
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.parse
from pathlib import Path

SING_BOX = shutil.which("sing-box") or "/usr/local/bin/sing-box"
LOCK_PATH = "/run/sub-failover.lock"
MANAGER_DIR = "/etc/hysteria/manager"


def log(msg: str, *, err: bool = False) -> None:
    stamp = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"{stamp} {msg}", file=sys.stderr if err else sys.stdout, flush=True)


# ---------------------------------------------------------------- subscription

def subscription_url(args) -> str:
    if args.url:
        return args.url
    if not args.user:
        raise SystemExit("нужен --url или --user")
    tokens = {}
    path = Path(args.manager_dir) / "subtokens.db"
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if ":" not in line:
            continue
        user, token = line.split(":", 1)
        tokens.setdefault(user.strip(), token.strip())
    token = tokens.get(args.user)
    if not token:
        raise SystemExit(f"в {path} нет токена для {args.user}")
    host = args.host
    if not host:
        for line in (Path(args.manager_dir) / "node.conf").read_text(encoding="utf-8", errors="replace").splitlines():
            if line.startswith("NODE_HOST="):
                host = line.split("=", 1)[1].strip()
                break
    if not host:
        raise SystemExit("не найден NODE_HOST; укажите --host")
    return f"https://{host}/sub/{token}"


def fetch_links(url: str) -> list[str]:
    out = subprocess.run(
        ["curl", "-fsS", "-k", "--max-time", "25", url],
        capture_output=True, check=False,
    )
    if out.returncode != 0:
        raise RuntimeError(f"подписка не получена: curl rc={out.returncode}")
    raw = out.stdout.decode("utf-8", "replace").strip()
    if "://" in raw and "\n" in raw:
        text = raw
    else:
        padded = raw + "=" * (-len(raw) % 4)
        try:
            text = base64.b64decode(padded).decode("utf-8", "replace")
        except Exception:
            text = raw
    return [line.strip() for line in text.splitlines() if "://" in line]


# -------------------------------------------------------------------- parsing

def _q(query: str) -> dict[str, str]:
    return {k: v[0] for k, v in urllib.parse.parse_qs(query, keep_blank_values=True).items()}


def _tls(host: str, q: dict[str, str]) -> dict:
    tls: dict = {"enabled": True, "server_name": q.get("sni") or host}
    if q.get("insecure") in ("1", "true") or q.get("allowInsecure") in ("1", "true"):
        tls["insecure"] = True
    if q.get("fp"):
        tls["utls"] = {"enabled": True, "fingerprint": q["fp"]}
    return tls


def _transport(q: dict[str, str]) -> dict | None:
    kind = q.get("type", "tcp")
    if kind in ("", "tcp", "raw"):
        return None
    if kind == "ws":
        t = {"type": "ws", "path": q.get("path") or "/"}
        if q.get("host"):
            t["headers"] = {"Host": q["host"]}
        return t
    if kind == "grpc":
        return {"type": "grpc", "service_name": q.get("serviceName") or ""}
    if kind == "httpupgrade":
        t = {"type": "httpupgrade", "path": q.get("path") or "/"}
        if q.get("host"):
            t["host"] = q["host"]
        return t
    if kind == "xhttp":
        t = {"type": "xhttp", "path": q.get("path") or "/", "mode": q.get("mode") or "auto"}
        if q.get("host"):
            t["host"] = q["host"]
        return t
    return None


def parse_link(link: str) -> dict | None:
    scheme, _, rest = link.partition("://")
    scheme = scheme.lower()
    if not rest:
        return None
    frag = ""
    if "#" in rest:
        rest, frag = rest.split("#", 1)
        frag = urllib.parse.unquote(frag).strip()
        # Счётчик «онлайн N» меняется каждые пару минут; в теге outbound'а он
        # превращал бы каждый прогон в пересборку конфига и рестарт sing-box.
        frag = re.sub(r"\s*\|\s*(?:онлайн|online)\s*\d+\s*$", "", frag, flags=re.I).strip()
    if scheme in ("hysteria2", "hy2"):
        u = urllib.parse.urlsplit("hysteria2://" + rest)
        if not u.hostname or not u.port:
            return None
        auth = urllib.parse.unquote(u.username or "")
        if u.password:
            auth += ":" + urllib.parse.unquote(u.password)
        q = _q(u.query)
        ob = {"type": "hysteria2", "tag": frag or f"hy2-{u.hostname}:{u.port}",
              "server": u.hostname, "server_port": u.port, "password": auth,
              "tls": _tls(u.hostname, q)}
        if q.get("obfs") == "salamander":
            ob["obfs"] = {"type": "salamander", "password": q.get("obfs-password", "")}
        return ob
    if scheme == "vless":
        u = urllib.parse.urlsplit(link)
        if not u.hostname or not u.port or not u.username:
            return None
        q = _q(u.query)
        ob = {"type": "vless", "tag": frag or f"vless-{u.hostname}:{u.port}",
              "server": u.hostname, "server_port": u.port,
              "uuid": urllib.parse.unquote(u.username)}
        if q.get("flow"):
            ob["flow"] = q["flow"]
        security = q.get("security", "")
        if security in ("tls", "reality"):
            tls = _tls(u.hostname, q)
            if security == "reality":
                tls["reality"] = {
                    "enabled": True,
                    "public_key": q.get("pbk", ""),
                    "short_id": q.get("sid", ""),
                }
            ob["tls"] = tls
        tr = _transport(q)
        if tr:
            ob["transport"] = tr
        return ob
    if scheme == "trojan":
        u = urllib.parse.urlsplit(link)
        if not u.hostname or not u.port or not u.username:
            return None
        q = _q(u.query)
        ob = {"type": "trojan", "tag": frag or f"trojan-{u.hostname}:{u.port}",
              "server": u.hostname, "server_port": u.port,
              "password": urllib.parse.unquote(u.username),
              "tls": _tls(u.hostname, q)}
        tr = _transport(q)
        if tr:
            ob["transport"] = tr
        return ob
    if scheme == "tuic":
        u = urllib.parse.urlsplit(link)
        if not u.hostname or not u.port or not u.username:
            return None
        q = _q(u.query)
        ob = {"type": "tuic", "tag": frag or f"tuic-{u.hostname}:{u.port}",
              "server": u.hostname, "server_port": u.port,
              "uuid": urllib.parse.unquote(u.username),
              "password": urllib.parse.unquote(u.password or "")}
        if q.get("congestion_control"):
            ob["congestion_control"] = q["congestion_control"]
        if q.get("udp_relay_mode"):
            ob["udp_relay_mode"] = q["udp_relay_mode"]
        tls = _tls(u.hostname, q)
        if q.get("alpn"):
            tls["alpn"] = [a for a in q["alpn"].split(",") if a]
        ob["tls"] = tls
        return ob
    if scheme == "ss":
        u = urllib.parse.urlsplit(link)
        if not u.hostname or not u.port:
            return None
        userinfo = u.username or ""
        if u.password:
            userinfo += ":" + u.password
        try:
            padded = userinfo + "=" * (-len(userinfo) % 4)
            decoded = base64.urlsafe_b64decode(padded).decode("utf-8", "replace")
        except Exception:
            decoded = urllib.parse.unquote(userinfo)
        if ":" not in decoded:
            return None
        method, password = decoded.split(":", 1)
        return {"type": "shadowsocks", "tag": frag or f"ss-{u.hostname}:{u.port}",
                "server": u.hostname, "server_port": u.port,
                "method": method, "password": password}
    return None


# --------------------------------------------------------------------- testing

def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait_port(port: int, timeout: float = 2.5) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return True
        except OSError:
            time.sleep(0.05)
    return False


def test_outbound(ob: dict, test_url: str, timeout: int) -> tuple[bool, str]:
    port = free_port()
    cfg = {
        "log": {"level": "error"},
        "inbounds": [{"type": "mixed", "tag": "in", "listen": "127.0.0.1", "listen_port": port}],
        "outbounds": [ob, {"type": "direct", "tag": "direct"}],
        "route": {"final": ob["tag"]},
    }
    tmp = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False)
    try:
        json.dump(cfg, tmp)
        tmp.close()
        proc = subprocess.Popen([SING_BOX, "run", "-c", tmp.name],
                                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        try:
            if not wait_port(port):
                err = proc.stderr.read().decode("utf-8", "replace").strip().splitlines()
                return False, (err[-1] if err else "sing-box не поднялся")
            res = subprocess.run(
                ["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}",
                 "--socks5-hostname", f"127.0.0.1:{port}",
                 "--max-time", str(timeout), test_url],
                capture_output=True, text=True, check=False,
            )
            code = (res.stdout or "").strip()
            # Любой HTTP-ответ — признак того, что туннель несёт трафик. 401/403
            # от самого API — это успех проверки: значит, запрос до него дошёл.
            if res.returncode == 0 and code.isdigit() and 100 <= int(code) <= 599:
                return True, code
            return False, f"http {code or '—'} rc={res.returncode}"
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                proc.kill()
    finally:
        try:
            os.unlink(tmp.name)
        except OSError:
            pass


# ------------------------------------------------------------------- applying

def build_config(working: list[dict], args) -> dict:
    inbounds = [{"type": "mixed", "tag": "socks-in", "listen": "127.0.0.1",
                 "listen_port": args.listen_port}]
    if args.redirect_port:
        inbounds.append({"type": "redirect", "tag": "redir-in", "listen": "127.0.0.1",
                         "listen_port": args.redirect_port})
    tags = [ob["tag"] for ob in working]
    outbounds = list(working)
    if len(working) > 1 and not args.no_urltest:
        outbounds.append({
            "type": "urltest", "tag": "auto", "outbounds": tags,
            "url": args.test_url, "interval": "3m", "tolerance": 50,
        })
        final = "auto"
    else:
        final = tags[0]
    outbounds.append({"type": "direct", "tag": "direct"})
    return {
        "log": {"level": "warn", "timestamp": True},
        "dns": {"servers": [{"type": "udp", "tag": "dns_local", "server": "1.1.1.1"}]},
        "inbounds": inbounds,
        "outbounds": outbounds,
        "route": {"rules": [], "final": final,
                  "default_domain_resolver": {"server": "dns_local"}},
    }


def nft_apply(hosts: list[str], port: int) -> None:
    if not hosts:
        subprocess.run(["nft", "delete", "table", "ip", "cibpn_ai"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        return
    ips: set[str] = set()
    for host in hosts:
        try:
            for info in socket.getaddrinfo(host, 443, socket.AF_INET, socket.SOCK_STREAM):
                ips.add(info[4][0])
        except OSError as e:
            log(f"nft: {host} не разрешается: {e}", err=True)
    if not ips:
        log("nft: ни одного IPv4 у API-хостов; правило не ставлю", err=True)
        return
    # Не пересоздаём таблицу каждый прогон: удаление/добавление — это окно в
    # несколько миллисекунд, в которое новый коннект уходит напрямую. Сначала
    # смотрим, что уже стоит; меняем только набор адресов, цепочку не трогаем.
    current = subprocess.run(["nft", "list", "table", "ip", "cibpn_ai"],
                             capture_output=True, text=True, check=False)
    if current.returncode == 0:
        m = re.search(r"elements\s*=\s*\{([^}]*)\}", current.stdout, re.S)
        cur = set(re.findall(r"\b\d{1,3}(?:\.\d{1,3}){3}\b", m.group(1))) if m else set()
        has_rule = f"redirect to :{port}" in current.stdout
        if cur == ips and has_rule:
            log(f"nft: без изменений ({len(ips)} адрес(ов))")
            return
        if has_rule:
            subprocess.run(["nft", "flush", "set", "ip", "cibpn_ai", "api_ips"],
                           capture_output=True, check=False)
            res = subprocess.run(["nft", "add", "element", "ip", "cibpn_ai", "api_ips",
                                  "{ " + ", ".join(sorted(ips)) + " }"],
                                 capture_output=True, text=True, check=False)
            if res.returncode != 0:
                raise RuntimeError(f"nft: {res.stderr.strip() or 'не применилось'}")
            log(f"nft: набор обновлён → 127.0.0.1:{port} ({', '.join(sorted(ips))})")
            return
    body = ",\n        ".join(sorted(ips))
    ruleset = f"""table ip cibpn_ai {{
    set api_ips {{ type ipv4_addr; elements = {{
        {body}
    }} }}
    chain output {{ type nat hook output priority -100; policy accept;
        ip daddr @api_ips tcp dport 443 redirect to :{port}
    }}
}}
"""
    subprocess.run(["nft", "delete", "table", "ip", "cibpn_ai"],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    res = subprocess.run(["nft", "-f", "-"], input=ruleset, text=True,
                         capture_output=True, check=False)
    if res.returncode != 0:
        raise RuntimeError(f"nft: {res.stderr.strip() or 'не применилось'}")
    log(f"nft: {len(ips)} адрес(ов) API → 127.0.0.1:{port} ({', '.join(sorted(ips))})")


def verify_proxy(port: int, test_url: str, timeout: int) -> bool:
    res = subprocess.run(
        ["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}",
         "--socks5-hostname", f"127.0.0.1:{port}", "--max-time", str(timeout), test_url],
        capture_output=True, text=True, check=False,
    )
    code = (res.stdout or "").strip()
    return res.returncode == 0 and code.isdigit() and 100 <= int(code) <= 599


def main() -> int:
    ap = argparse.ArgumentParser(description="Рабочий сервер из подписки для локального sing-box")
    src = ap.add_mutually_exclusive_group()
    src.add_argument("--url", help="URL подписки (base64-список ключей)")
    src.add_argument("--user", help="имя пользователя менеджера: токен и хост берутся из --manager-dir")
    ap.add_argument("--manager-dir", default=MANAGER_DIR)
    ap.add_argument("--host", help="домен ноды для подписки (по умолчанию NODE_HOST)")
    ap.add_argument("--config", default="/etc/sing-box/config.json")
    ap.add_argument("--service", default="sing-box.service")
    ap.add_argument("--listen-port", type=int, default=1080)
    ap.add_argument("--redirect-port", type=int, default=0,
                    help="порт redirect-inbound для прозрачного API (0 — выключено)")
    ap.add_argument("--api-hosts", default="",
                    help="через запятую: чей TCP/443 заворачивать в прокси")
    ap.add_argument("--test-url", default="https://www.gstatic.com/generate_204")
    ap.add_argument("--timeout", type=int, default=8)
    ap.add_argument("--prefer", default="", help="regex: такие подписи серверов пробовать первыми")
    ap.add_argument("--no-urltest", action="store_true", help="не добавлять auto-группу")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--no-restart", action="store_true")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()

    lock = open(LOCK_PATH, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("уже выполняется другой прогон", err=True)
        return 1

    try:
        url = subscription_url(args)
        links = fetch_links(url)
        log(f"подписка: {len(links)} ключей")
        candidates = [ob for ob in (parse_link(l) for l in links) if ob]
        if not candidates:
            log("ни одного разбираемого ключа", err=True)
            return 1
        if args.prefer:
            rx = re.compile(args.prefer, re.I)
            candidates.sort(key=lambda ob: 0 if rx.search(ob["tag"]) else 1)

        working: list[dict] = []
        seen_tags: set[str] = set()
        for ob in candidates:
            tag = ob["tag"]
            base = tag
            n = 2
            while tag in seen_tags:
                tag = f"{base} #{n}"
                n += 1
            ob["tag"] = tag
            seen_tags.add(tag)
            if args.verbose:
                log(f"  проверяю {tag} …")
            ok, why = test_outbound(ob, args.test_url, args.timeout)
            if ok:
                log(f"  ✅ {tag} ({why})")
                working.append(ob)
            elif args.verbose:
                log(f"  ❌ {tag}: {why}")
        if not working:
            log("нет ни одного рабочего ключа; оставляю текущий конфиг", err=True)
            if args.api_hosts and not args.dry_run:
                nft_apply([], args.redirect_port)
            return 1
        log(f"рабочих: {len(working)} — {', '.join(ob['tag'] for ob in working)}")

        cfg = build_config(working, args)
        if args.dry_run:
            print(json.dumps(cfg, ensure_ascii=False, indent=2))
            return 0

        path = Path(args.config)
        old = None
        try:
            old = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            pass
        changed = json.dumps(old, sort_keys=True) != json.dumps(cfg, sort_keys=True)
        if changed:
            path.parent.mkdir(parents=True, exist_ok=True)
            if path.exists():
                shutil.copy2(path, str(path) + ".bak")
            tmp = path.with_suffix(".tmp")
            tmp.write_text(json.dumps(cfg, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
            os.chmod(tmp, 0o600)
            os.replace(tmp, path)
            log(f"конфиг обновлён: {path}")
        else:
            log("конфиг не изменился")

        if changed and not args.no_restart:
            subprocess.run(["systemctl", "restart", args.service], check=False)
            time.sleep(2)
            active = subprocess.run(["systemctl", "is-active", "--quiet", args.service]).returncode == 0
            if not active or not verify_proxy(args.listen_port, args.test_url, args.timeout):
                log("после рестарта прокси не отвечает — возвращаю прежний конфиг", err=True)
                if path.with_suffix(".bak").exists():
                    shutil.copy2(str(path) + ".bak", str(path))
                    subprocess.run(["systemctl", "restart", args.service], check=False)
                return 1
            log(f"прокси 127.0.0.1:{args.listen_port} отвечает")

        if args.api_hosts:
            hosts = [h.strip() for h in args.api_hosts.split(",") if h.strip()]
            nft_apply(hosts, args.redirect_port or 12345)
        return 0
    except Exception as e:
        log(f"ошибка: {e}", err=True)
        return 1
    finally:
        fcntl.flock(lock, fcntl.LOCK_UN)


if __name__ == "__main__":
    sys.exit(main())
