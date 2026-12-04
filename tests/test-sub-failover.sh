#!/bin/bash
# Разбор подписки и сборка конфига для tools/sub-failover.py. Без сети и sing-box:
# проверяем только то, что можно проверить детерминированно — типы, порты,
# Reality/WS/TUIC-поля, очистку тега от счётчика «онлайн N» и итоговый маршрут.
# Запуск: bash tests/test-sub-failover.sh
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

python3 - "$SCRIPT_DIR/tools/sub-failover.py" <<'PY'
import importlib.util
import sys
from types import SimpleNamespace

path = sys.argv[1]
spec = importlib.util.spec_from_file_location("sub_failover", path)
sf = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sf)

fail = lambda m: (print("❌", m), sys.exit(1))

# --- Hysteria2: user:pass, obfs, тег без счётчика онлайна
hy2 = sf.parse_link(
    "hysteria2://user:pass@example.com:443/?obfs=salamander&obfs-password=op"
    "&sni=example.com#%F0%9F%87%A9%F0%9F%87%AA%20Test%20%7C%20HY2%20%7C%20"
    "%D0%BE%D0%BD%D0%BB%D0%B0%D0%B9%D0%BD%2012"
)
if not hy2 or hy2["type"] != "hysteria2":
    fail("hy2 не разобран")
if hy2["password"] != "user:pass" or hy2["server"] != "example.com" or hy2["server_port"] != 443:
    fail("hy2: адрес/пароль")
if hy2["obfs"] != {"type": "salamander", "password": "op"}:
    fail("hy2: obfs")
if hy2["tag"] != "🇩🇪 Test | HY2":
    fail(f"hy2: тег не очищен от онлайна: {hy2['tag']!r}")

# --- VLESS Reality: uuid, flow, pbk/sid, utls
vless = sf.parse_link(
    "vless://11111111-1111-1111-1111-111111111111@example.com:8443"
    "?encryption=none&flow=xtls-rprx-vision&security=reality&sni=example.com"
    "&pbk=PUBKEY&sid=abcd1234&fp=firefox&type=tcp#Test%20%7C%20VLESS"
)
if not vless or vless["type"] != "vless":
    fail("vless не разобран")
if vless["uuid"] != "11111111-1111-1111-1111-111111111111" or vless["flow"] != "xtls-rprx-vision":
    fail("vless: uuid/flow")
r = vless["tls"]["reality"]
if r != {"enabled": True, "public_key": "PUBKEY", "short_id": "abcd1234"}:
    fail(f"vless: reality {r!r}")
if vless["tls"]["utls"]["fingerprint"] != "firefox":
    fail("vless: utls")

# --- Trojan WS/TLS
trojan = sf.parse_link(
    "trojan://secret@example.com:8444?security=tls&type=ws&path=%2Fws&sni=example.com#Trojan"
)
if not trojan or trojan["type"] != "trojan" or trojan["password"] != "secret":
    fail("trojan не разобран")
if trojan["transport"] != {"type": "ws", "path": "/ws"}:
    fail(f"trojan: ws {trojan.get('transport')!r}")

# --- TUIC
tuic = sf.parse_link(
    "tuic://11111111-1111-1111-1111-111111111111:pw@example.com:2053"
    "?congestion_control=bbr&udp_relay_mode=native&alpn=h3&sni=example.com#TUIC"
)
if not tuic or tuic["type"] != "tuic" or tuic["uuid"].startswith("1111") is False:
    fail("tuic не разобран")
if tuic["password"] != "pw" or tuic["tls"]["alpn"] != ["h3"]:
    fail("tuic: пароль/alpn")

# --- Shadowsocks (SIP002, base64 method:password)
import base64
ss_user = base64.urlsafe_b64encode(b"2022-blake3-aes-128-gcm:sspw").decode().rstrip("=")
ss = sf.parse_link(f"ss://{ss_user}@example.com:8388#SS")
if not ss or ss["type"] != "shadowsocks" or ss["method"] != "2022-blake3-aes-128-gcm" or ss["password"] != "sspw":
    fail("ss не разобран")

# --- итоговый конфиг: без urltest final = первый рабочий
args = SimpleNamespace(listen_port=1080, redirect_port=0,
                       test_url="https://www.gstatic.com/generate_204", no_urltest=True)
cfg = sf.build_config([hy2, trojan], args)
if cfg["route"]["final"] != hy2["tag"]:
    fail("без urltest final не первый")
if cfg["outbounds"][-1]["type"] != "direct":
    fail("нет direct")
if any(o.get("type") == "urltest" for o in cfg["outbounds"]):
    fail("urltest появился при --no-urltest")

# --- с urltest появляется auto и final=auto
args.no_urltest = False
cfg = sf.build_config([hy2, trojan], args)
auto = [o for o in cfg["outbounds"] if o.get("type") == "urltest"]
if cfg["route"]["final"] != "auto" or not auto:
    fail("urltest/auto не собраны")
if auto[0]["outbounds"] != [hy2["tag"], trojan["tag"]]:
    fail("urltest: неверный состав")

# --- redirect-inbound включается только при redirect_port
args.redirect_port = 12345
cfg = sf.build_config([hy2], args)
if not any(i["type"] == "redirect" and i["listen_port"] == 12345 for i in cfg["inbounds"]):
    fail("redirect-inbound не добавлен")

print("✅ test-sub-failover: разбор ключей и сборка конфига ок")
PY
