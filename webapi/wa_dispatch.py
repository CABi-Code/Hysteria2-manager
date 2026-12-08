#!/usr/bin/env python3
# ================================================
# Мутации и справочники через webapi/dispatch.sh: тарифы, ноды, платежи, ссылки.
# Часть hy2-webapi (точка входа — webapi/hy2-webapi.py, контракт — docs/guide/API.md).
# ================================================
import base64
import hashlib
import hmac
import json
import math
import os
import re
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.parse
import urllib.request
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from wa_core import *  # noqa: F403
from wa_users import *  # noqa: F403
from wa_online import *  # noqa: F403
from wa_payload import *  # noqa: F403

# ---------- dispatch (мутации и сборка ссылок через lib/*.sh) ----------

def run_dispatch(verb, *args, extra_env=None):
    """Возвращает (dict из key=value строк, None) либо (None, (http_код, api_код, сообщение)).

    extra_env — секреты, которые нельзя класть в argv (`ps` видит его всем,
    P-196). Пароль прокси едет именно так.
    """
    env = dict(os.environ, HY2M_DATA_DIR=DATA_DIR, HY2M_CONFIG=CONFIG_YAML)
    if extra_env:
        env.update({k: str(v) for k, v in extra_env.items() if v is not None})
    try:
        proc = subprocess.run([DISPATCH, verb, *args], capture_output=True,
                              text=True, timeout=60, env=env)
    except subprocess.TimeoutExpired:
        return None, (504, "dispatch_timeout", "менеджер не ответил за 60 секунд")
    except OSError as e:
        # Детали (путь, errno) — только в лог: наружу они раскрывают устройство
        # сервера и бесполезны клиенту.
        sys.stderr.write(f"dispatch {verb}: запуск не удался: {e!r}\n")
        return None, (500, "dispatch_unavailable", "менеджер недоступен")
    out = {}
    for line in proc.stdout.splitlines():
        if "=" in line:
            k, _, v = line.partition("=")
            out[k] = v
    if proc.returncode == 0:
        return out, None
    return None, _dispatch_error(proc, verb, out)


def run_dispatch_lines(verb, *args):
    """Как run_dispatch, но для read-verb'ов, печатающих ПОВТОРЯЮЩИЙСЯ ключ
    (link=… построчно). Возвращает (list[str] значений первого ключа, None)
    либо (None, (http, code, msg[, headers])). Обычный run_dispatch схлопнул бы
    повторы в одну запись dict — здесь сохраняем порядок и все значения."""
    env = dict(os.environ, HY2M_DATA_DIR=DATA_DIR, HY2M_CONFIG=CONFIG_YAML)
    try:
        proc = subprocess.run([DISPATCH, verb, *args], capture_output=True,
                              text=True, timeout=60, env=env)
    except subprocess.TimeoutExpired:
        return None, (504, "dispatch_timeout", "менеджер не ответил за 60 секунд")
    except OSError as e:
        sys.stderr.write(f"dispatch {verb}: запуск не удался: {e!r}\n")
        return None, (500, "dispatch_unavailable", "менеджер недоступен")
    if proc.returncode == 0:
        values = []
        for line in proc.stdout.splitlines():
            k, sep, v = line.partition("=")
            if sep and k not in ("error", "message"):
                values.append(v)
        return values, None
    return None, _dispatch_error(proc, verb, {
        k: v for k, _, v in (l.partition("=") for l in proc.stdout.splitlines()) if _
    })


def _dispatch_error(proc, verb, out):
    """Единая трактовка ненулевых кодов возврата dispatch.sh (см. контракт).
    Возвращает кортеж ошибки (http, code, msg[, headers]); заворачивание в
    (None, err) — на вызывающем."""
    if proc.returncode == 2:
        return (404, out.get("error", "not_found"), out.get("message", "объект не найден"))
    if proc.returncode == 3:
        return (409, out.get("error", "conflict"), out.get("message", "конфликт состояния"))
    if proc.returncode == 75:
        # flock -w в dispatch.sh не дождался блокировки: менеджер занят другой
        # мутацией. Это не ошибка менеджера, а «попробуйте позже» — 503 + Retry-After.
        return (503, "busy", "менеджер занят, повторите позже",
                {"Retry-After": "15"})
    sys.stderr.write(f"dispatch {verb} rc={proc.returncode}: {proc.stderr.strip()}\n")
    return (502, "manager_error", "внутренняя ошибка менеджера")


# ---------- данные для info/tariffs/nodes/payments ----------

def manager_version():
    try:
        with open(os.path.join(MANAGER_DIR, "VERSION"), encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return None


def enabled_protocols():
    """Список доп. протоколов, включённых на ноде (из protocols.conf).

    Подписка юзера физически содержит по ключу на каждый включённый протокол —
    это поле лишь позволяет кабинету показать бейджи «VLESS/SS2022/TUIC», не
    разбирая base64 подписки. Hysteria 2 присутствует всегда как базовый.
    """
    p = read_kv(data_path("protocols.conf"))
    out = ["hysteria2"]
    if p.get("PROTO_VLESS_ENABLED") == "1":
        # Основной VLESS ходит по raw-TCP с XTLS-Vision, а не по XHTTP (c5f37a8);
        # XHTTP — отдельный инбаунд ниже, у него свой флаг и свой порт.
        out.append("vless-reality")
    if p.get("PROTO_VLESSX_ENABLED") == "1":
        out.append("vless-reality-xhttp")
    if p.get("PROTO_TROJAN_ENABLED") == "1":
        out.append("trojan-ws")
    if p.get("PROTO_SS_ENABLED") == "1":
        out.append("shadowsocks-2022")
    if p.get("PROTO_TUIC_ENABLED") == "1":
        out.append("tuic-v5")
    return out


def node_info():
    node = read_kv(data_path("node.conf"))
    users = colon_db(data_path("users.db"))
    disabled = pipe_rows(data_path("disabled.dat"), 2)
    peers = pipe_rows(data_path("cluster.conf"), 2)
    return {
        "manager_version": manager_version(),
        "node_name": node.get("NODE_NAME"),
        "node_host": node.get("NODE_HOST"),
        "users_active": len(users),
        "users_disabled": len(disabled),
        "cluster_peers": len(peers),
        "protocols": enabled_protocols(),
    }


def pricing():
    """Режим звёздной цены (bot.conf) — тот же, по которому считает бот.

    Наружу отдаём и режим, и курс: надстройке они нужны только для админки,
    саму цену она получает уже посчитанной (см. tariffs()).
    """
    b = read_kv(data_path("bot.conf"))
    mode = "rate" if b.get("STARS_MODE") == "rate" else "fixed"
    try:
        rate = float(str(b.get("STARS_RUB_PER_STAR", "")).replace(",", "."))
    except ValueError:
        rate = 0.0
    return {"stars_mode": mode, "rub_per_star": rate if rate > 0 else 1.0}


def _apply_stars_mode(prices):
    """Цена в звёздах из рублёвой, если включён режим rate (lib/tariffs.sh:
    tariff_prices_effective — здесь та же формула, включая округление ВВЕРХ)."""
    p = pricing()
    if p["stars_mode"] != "rate":
        return prices
    rub = next((e["price"] for e in prices if e["currency"] == "RUB"), None)
    if rub is None:
        return prices
    stars = math.ceil(float(rub.replace(",", ".")) / p["rub_per_star"])
    out = [e for e in prices if e["currency"] != "XTR"]
    out.append({"currency": "XTR", "price": str(stars)})
    return out


def tariffs():
    out = []
    for r in pipe_rows(data_path("tariffs.conf"), 6):
        if not r[2].isdigit():
            continue
        # Поля цены/валюты могут быть '/'-списками одинаковой длины (мультивалютный
        # тариф). Разбираем в prices=[{currency, price}]; price/currency = первый
        # (основной) элемент — для обратной совместимости со старыми клиентами.
        prices_raw = (r[4] or "").split("/")
        curs_raw = (r[5] or "").split("/")
        prices = []
        for i, p in enumerate(prices_raw):
            p = p.strip()
            c = (curs_raw[i].strip().upper() if i < len(curs_raw) else "")
            if c and re.fullmatch(r"\d+([.,]\d+)?", p):
                prices.append({"currency": c, "price": p})
        if not prices:
            continue
        # Режим звёздной цены — свойство каталога, а не клиента: наружу уходит
        # уже посчитанная цена, чтобы её не пересчитывала каждая надстройка.
        prices = _apply_stars_mode(prices)
        # Конструктор (7-е поле): бесплатность и лимиты трафика. Для обычных
        # тарифов free=false и лимитов нет — клиенты, не знающие про поля,
        # продолжают работать как раньше.
        opts = tariff_options(r)
        out.append({
            "code": r[0], "title": r[1], "days": int(r[2]),
            "devices": int(r[3]) if r[3].isdigit() else 0,
            "price": prices[0]["price"], "currency": prices[0]["currency"],
            "prices": prices,
            "free": opts.get("free") == "1",
            "traffic_limits": {
                "week_bytes": size_bytes(opts.get("wk")),
                "month_bytes": size_bytes(opts.get("mo")),
            },
            "period_start": opts.get("start", "paid"),
        })
    return out


def nodes():
    node = read_kv(data_path("node.conf"))
    out = []
    if node.get("NODE_NAME") or node.get("NODE_HOST"):
        out.append({"name": node.get("NODE_NAME"), "host": node.get("NODE_HOST"),
                    "label": node.get("NODE_LABEL") or node.get("NODE_NAME"), "self": True})
    for r in pipe_rows(data_path("cluster.conf"), 2):
        out.append({"name": r[0], "host": r[1], "label": r[0], "self": False})
    return out


def payments(since_charge, limit):
    """payments.log: datetime|tg_id|user|code|amount|currency|charge_id.
    Курсор — charge_id (уникален у Telegram); datetime не монотонен (локальная TZ)."""
    rows = pipe_rows(data_path("payments.log"), 7)
    start = 0
    if since_charge:
        for i, r in enumerate(rows):
            if r[6] == since_charge:
                start = i + 1
                break
        else:
            start = 0  # курсор не найден (лог ротирован?) — отдаём с начала
    out = []
    for r in rows[start:start + limit]:
        out.append({"paid_at": r[0], "tg_id": r[1], "username": r[2],
                    "tariff_code": r[3], "amount": r[4], "currency": r[5],
                    "charge_id": r[6]})
    return {"payments": out, "next_since_charge": out[-1]["charge_id"] if out else since_charge}


# Человекочитаемые названия протоколов по схеме URI ключа.
PROTO_NAMES = {
    "hysteria2": "Hysteria2",
    "vless": "VLESS",
    "ss": "Shadowsocks 2022",
    "tuic": "TUIC v5",
    "trojan": "Trojan",
    "socks": "SOCKS5",
    "socks5": "SOCKS5",
    "http": "HTTP-прокси",
}


def parse_direct_link(uri):
    """Разбирает share-ссылку в {url, protocol, protocol_name, host, port, label}.
    Хост:порт — источник группировки по серверам на фронте; label (#фрагмент) —
    подпись ключа (обычно метка ноды). Пароль может содержать '@', поэтому хост
    берём после ПОСЛЕДНЕГО '@'."""
    scheme, _, rest = uri.partition("://")
    scheme = scheme.lower()
    body, _, frag = rest.partition("#")
    # Фрагмент бывает «подпись?serverDescription=<base64>»: подпись — имя сервера,
    # описание — вторая строка под ним в Happ (см. docs/guide/SUB-HEADERS.md).
    # Разделяем ДО unquote: base64 может содержать «+», и decodeURIComponent
    # превратил бы его в пробел.
    label_raw, _, desc_raw = frag.partition("?serverDescription=")
    label = urllib.parse.unquote(label_raw) if label_raw else None
    description = None
    if desc_raw:
        # Принимаем и обычный base64, и base64url: старые/новые ноды и клиенты
        # кодируют по-разному, а описание — украшение, ронять из-за него ключ нельзя.
        raw = urllib.parse.unquote(desc_raw).strip()
        padded = raw + "=" * (-len(raw) % 4)
        for decode in (base64.urlsafe_b64decode, base64.b64decode):
            try:
                description = decode(padded).decode("utf-8").strip() or None
                break
            except Exception:
                continue
    hostpart = body.split("/", 1)[0].split("?", 1)[0]
    hostport = hostpart.rsplit("@", 1)[-1]
    if hostport.startswith("["):            # IPv6-литерал [::1]:443
        host, _, port = hostport[1:].partition("]")
        port = port.lstrip(":")
    else:
        host, _, port = hostport.partition(":")
    return {
        "url": uri,
        "protocol": scheme,
        "protocol_name": PROTO_NAMES.get(scheme, scheme.upper() or "KEY"),
        "host": host,
        "port": port or None,
        "label": label,
        "description": description,
    }


NET_PROTO_ORDER = ["hy2", "vless", "vlessx", "ss", "trojan", "tuic"]
NET_PROTO_LABELS = {
    "hy2": "Hysteria2",
    "vless": "VLESS",
    "vlessx": "VLESS-XHTTP",
    "ss": "Shadowsocks 2022",
    "trojan": "Trojan",
    "tuic": "TUIC v5",
    "proxy": "Свой прокси",
}


def _csv_set(value):
    """«a,b» → множество; «*» → None (значит «все»)."""
    value = (value or "").strip()
    if value == "*":
        return None
    return {x for x in value.split(",") if x}


def network_payload(user):
    """Сетевой профиль: что доступно, что выбрано, слоты и свои прокси.

    Логика доступности/слотов — в lib/netprofile.sh (net_state_lines), здесь
    только разбор строк. Одна точка правды: кабинет не пересчитывает правила
    сам, иначе экран и подписка разъедутся. Порядок серверов и протоколов —
    тот же, что в подписке: его задаёт человек перетаскиванием.
    """
    active, disabled = user_exists(user)
    if not active and not disabled:
        return None
    rows, err = run_dispatch_lines("network-state", user)
    if err is not None:
        return None

    slots = {"used": 0, "total": 0, "default": 0, "extra": 0,
             "free": 0, "can_add": False}
    servers = []
    by_host = {}
    via = {}
    direct = []
    for row in rows or []:
        parts = row.split("|")
        if not parts:
            continue
        if parts[0] == "slots" and len(parts) >= 5:
            used, total, default, extra = (int(x) if x.isdigit() else 0 for x in parts[1:5])
            slots = {"used": used, "total": total, "default": default,
                     "extra": extra, "free": max(0, total - used),
                     "can_add": used < total}
        elif parts[0] == "server" and len(parts) >= 10:
            available = parts[4] == "1"
            selected = parts[5] == "1"
            prov = [k for k in (parts[8] or "").split(",") if k]
            psel = _csv_set(parts[9])
            protocols = []
            for key in prov:
                protocols.append({
                    "key": key,
                    "name": NET_PROTO_LABELS.get(key, key),
                    "available": True,
                    "selected": selected and (psel is None or key in psel),
                    "proxy": None,
                })
            srv = {
                "host": parts[1],
                "name": parts[2] or parts[1],
                "policy": parts[3],
                "available": available,
                "selected": selected,
                "granted": parts[6] == "1",
                "reason": parts[7] or None,
                "protocols": protocols,
                "proxy": None,
            }
            servers.append(srv)
            by_host[srv["host"]] = srv
        elif parts[0] == "proxy" and len(parts) >= 10:
            kind = parts[1]
            rec = {
                "type": parts[4],
                "host": parts[5],
                "port": int(parts[6]) if parts[6].isdigit() else None,
                "login": parts[7],
                "has_password": parts[8] == "1",
                "enabled": parts[9] == "1",
            }
            if kind == "v":
                rec.update({"kind": "via", "server": parts[2],
                            "protocol": parts[3], "id": None})
                via[parts[2]] = rec
                srv = by_host.get(parts[2])
                if srv:
                    srv["proxy"] = rec
                    for p in srv["protocols"]:
                        if p["key"] == parts[3]:
                            p["proxy"] = rec
            elif kind == "d":
                rec.update({"kind": "direct", "server": None, "protocol": None,
                            "id": parts[2], "pos": int(parts[10]) if parts[10].isdigit() else 0})
                direct.append(rec)

    direct.sort(key=lambda r: (r.get("pos", 0), r.get("id", "")))
    expiry = user_expiry(user)
    return {"username": user, "slots": slots, "servers": servers,
            "proxies": direct,
            "protocol_names": dict(NET_PROTO_LABELS),
            "expiry": expiry,
            "days_left": days_left(expiry),
            "unlimited": expiry is None}


def devices_payload(user):
    """Устройства = ссылки подписки: у каждой свой пароль, свой слот в движке и
    своё число закреплённых устройств (см. guide/SLOTS.md, guide/SUB-LINKS.md).
    Основную ссылку снять нельзя — она всегда остаётся рабочей подпиской."""
    active, disabled = user_exists(user)
    if not active and not disabled:
        return None
    node = read_kv(data_path("node.conf"))
    host = node.get("NODE_HOST")
    tokens = [t for t in sub_tokens(user) if sublink_meta(user, t)["kind"] != "deleted"]
    primary = tokens[0] if tokens else None
    # Последний адрес по слоту — slotmap.dat (хэш, 6 часов). Когда слот занимали
    # последний раз — slotlast.dat (без адреса, 30 дней): иначе устройство,
    # подключённое утром, после обеда выглядело «ещё не подключалось».
    seen = {}
    try:
        with open(data_path("slotmap.dat"), encoding="utf-8", errors="replace") as f:
            for line in f:
                p = line.rstrip("\n").split("|")
                if len(p) >= 4 and p[0] == user:
                    seen[p[1]] = {"ip": p[2], "ts": int(p[3]) if p[3].isdigit() else 0}
    except OSError:
        pass
    seen_last = {}
    try:
        with open(data_path("slotlast.dat"), encoding="utf-8", errors="replace") as f:
            for line in f:
                p = line.rstrip("\n").split("|")
                if len(p) >= 3 and p[0] == user:
                    ts = int(p[2]) if p[2].isdigit() else 0
                    seen_last[p[1]] = max(seen_last.get(p[1], 0), ts)
    except OSError:
        pass
    summary = sub_links_summary(user)
    devices = []
    for t in tokens:
        last = seen.get(t) or (seen.get("-") if t == primary else None) or {}
        # slotlast.dat пишет id слота, а не токен: у основной это имя юзера,
        # у доп. — user.<8 hex> (как sub_token_slotid в lib/sub_links.sh).
        slotid = user if t == primary else f"{user}.{hashlib.sha256(t.encode()).hexdigest()[:8]}"
        lastseen = seen_last.get(slotid) or 0
        meta = sublink_meta(user, t)
        devices.append({
            "token": t,
            "url": f"https://{host}/sub/{t}" if host else None,
            "primary": t == primary,
            # Сколько устройств закреплено за этой ссылкой и кому она выдана.
            "devices": meta["devices"],
            "tg_id": meta["tg_id"],
            "kind": meta["kind"],
            # last_ip оставлен для совместимости; это ХЭШ адреса, не IP (P-176).
            "last_ip": last.get("ip"),
            "last_ip_hash": last.get("ip"),
            "last_seen": lastseen or last.get("ts") or None,
        })
    return {
        "username": user,
        "devices": devices,
        "used": summary["used"],
        "allowed": summary["allowed"],          # 0 = без персонального лимита
        "limit": summary["limit"],
        "allocated": summary["allocated"],
        "free": summary["free"],
        "family": summary["family"],
        "can_add": summary["free"] > 0,
    }


def subscription_payload(user):
    active, disabled = user_exists(user)
    if not active and not disabled:
        return None
    node = read_kv(data_path("node.conf"))
    host = node.get("NODE_HOST")
    urls = [f"https://{host}/sub/{t}" for t in sub_tokens(user)] if host else []
    # Прямые ключи по ВСЕМ протоколам и всем нодам кластера (см. build_user_all_links).
    raw, err = run_dispatch_lines("user-all-links", user)
    raw = raw or []
    direct = [parse_direct_link(u) for u in raw]
    return {
        "username": user,
        "subscription_urls": urls,
        "subscription_url": urls[0] if urls else None,
        "links": raw,               # плоский список строк (обратная совместимость)
        "direct_links": direct,     # структурированные (протокол/хост/метка)
        # Какой ключ выбран первым («host/протокол», пусто = порядок как собрался).
        # Здесь же, а не отдельным запросом: кабинет рисует пометку «основной»
        # ровно в том списке, который только что получил (guide/SUB-PREFER.md).
        "prefer": user_limits(user).get("prefer", ""),
    }


