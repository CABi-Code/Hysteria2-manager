#!/bin/bash
# Caddy жив, но слушает не тот IP, на который указывает домен (P-192).
# Тогда https://<домен>/cluster/* отдаёт чужой веб-сервер (на deu1 — nginx),
# пиры не забирают ключи ноды, а диагностика раньше показывала зелёный отчёт:
# «Caddy запущен», сертификат валиден, порты на IP ноды в порядке.
# Здесь проверяем, что разрыв находится и превращается в предложение починить.
# Запуск: bash tests/test-caddy-ip-mismatch.sh
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export HY2M_DATA_DIR=$(mktemp -d)
trap 'rm -rf "$HY2M_DATA_DIR"' EXIT
source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/caddy.sh"

FAIL=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAIL=1; }

HOST=node.example
NODE_IP=144.31.195.96
LOCALS=$'144.31.195.96\n194.28.224.218'
DNS_IPS="194.28.224.218"
HOLDERS=""

node_host()      { printf '%s' "$HOST"; }
node_ip()        { printf '%s' "$NODE_IP"; }
list_local_ips() { printf '%s\n' "$LOCALS"; }
resolve_domain() { printf '%s\n' "$DNS_IPS"; }
# Формат port_holder: «процесс|pid|unit».
port_holder() {   # port ip
    printf '%s' "$HOLDERS" | awk -F'|' -v k="$2:$1" '$1==k{print $2"|"$3"|"$4; exit}'
}
port_listening() {   # port ip
    printf '%s\n' "$HOLDERS" | awk -F'|' -v k="$2:$1" '$1==k{f=1} END{exit !f}'
}
caddy_owns_port() {   # port [ip]
    local ip="${2:-$(node_ip)}"
    printf '%s\n' "$HOLDERS" | awk -F'|' -v k="$ip:$1" '$1==k && $2 ~ /caddy/{f=1} END{exit !f}'
}

reset() { DIAG_CONFLICT_UNIT=""; DIAG_CONFLICT_PORT=""; DIAG_CONFLICT_PROC=""; DIAG_NODEIP_FIX=""; }
# Вызываем НЕ в $(...): там переменные DIAG_* остались бы в подоболочке.
run_mismatch() { _caddy_ip_mismatch > "$HY2M_DATA_DIR/out"; RC=$?; OUT=$(cat "$HY2M_DATA_DIR/out"); }

echo "── Caddy на втором IP, домен указывает на IP с nginx"
reset
HOLDERS=$'144.31.195.96:443|caddy|111|caddy.service\n194.28.224.218:443|nginx|222|nginx.service'
run_mismatch; rc=$RC; out=$OUT
[ "$rc" = 0 ] && ok "разрыв найден" || bad "разрыв не найден"
printf '%s' "$out" | grep -q '194.28.224.218' && ok "назван адрес из DNS" || bad "адрес из DNS не назван"
printf '%s' "$out" | grep -q 'nginx' && ok "назван чужой сервер" || bad "чужой сервер не назван"
[ "$DIAG_CONFLICT_UNIT" = nginx.service ] && ok "предложено остановить nginx.service" || bad "unit=${DIAG_CONFLICT_UNIT:-пусто}"
[ "$DIAG_NODEIP_FIX" = 194.28.224.218 ] && ok "предложено переключить IP ноды" || bad "DIAG_NODEIP_FIX=${DIAG_NODEIP_FIX:-пусто}"
[ "$DIAG_CONFLICT_PORT" = 443 ] && ok "порт 443" || bad "порт=${DIAG_CONFLICT_PORT:-пусто}"

echo "── Caddy на том же IP, что и домен"
reset
HOLDERS=$'194.28.224.218:443|caddy|111|caddy.service'
NODE_IP=194.28.224.218
run_mismatch; rc=$RC
[ "$rc" = 1 ] && ok "разрыва нет" || bad "ложная тревога"
[ -z "$DIAG_CONFLICT_UNIT$DIAG_NODEIP_FIX" ] && ok "ничего чинить не предлагается" || bad "выставлены DIAG_*"

echo "── Домен на другом IP, порт там свободен"
reset
NODE_IP=144.31.195.96
HOLDERS=$'144.31.195.96:443|caddy|111|caddy.service'
run_mismatch; rc=$RC
[ "$rc" = 0 ] && ok "разрыв найден" || bad "разрыв не найден"
[ -z "$DIAG_CONFLICT_UNIT" ] && ok "останавливать некого" || bad "unit=${DIAG_CONFLICT_UNIT}"
[ "$DIAG_NODEIP_FIX" = 194.28.224.218 ] && ok "предложено переключить IP" || bad "DIAG_NODEIP_FIX=${DIAG_NODEIP_FIX:-пусто}"

echo "── На IP ноды 443 держит не Caddy (Caddy на loopback)"
reset
NODE_IP=194.28.224.218
HOLDERS=$'194.28.224.218:443|nginx|222|nginx.service'
run_mismatch; rc=$RC
[ "$rc" = 0 ] && ok "разрыв найден" || bad "разрыв не найден"
[ "$DIAG_CONFLICT_UNIT" = nginx.service ] && ok "предложено остановить nginx.service" || bad "unit=${DIAG_CONFLICT_UNIT:-пусто}"

[ "$FAIL" = 0 ] && echo "✅ test-caddy-ip-mismatch: разрыв адресов находится" || { echo "❌ test-caddy-ip-mismatch"; exit 1; }
