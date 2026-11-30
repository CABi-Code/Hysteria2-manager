#!/bin/bash
# Внешние прокси (lib/proxies.sh): разбор «host:port:login:password», типы,
# генерация outbounds/balancer для Xray и outbounds/urltest для sing-box.
# Запуск: bash tests/test-proxies.sh
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export HY2M_DATA_DIR=$(mktemp -d)
trap 'rm -rf "$HY2M_DATA_DIR"' EXIT

source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/proxies.sh"

fail() { echo "❌ $1"; exit 1; }

# --- разбор формата из задачи ---
n=$(proxy_add_spec '82.39.238.49:23819:inhYYvf:L26eJXc2tDih') || fail "спек не разобран"
[ "$n" = "proxy" ] || fail "имя по умолчанию: $n"
row=$(proxy_get_row "$n")
[ "$(printf '%s' "$row" | cut -d'|' -f2)" = "socks5" ] || fail "тип по умолчанию не socks5"
[ "$(printf '%s' "$row" | cut -d'|' -f3)" = "82.39.238.49" ] || fail "host"
[ "$(printf '%s' "$row" | cut -d'|' -f4)" = "23819" ] || fail "port"
[ "$(printf '%s' "$row" | cut -d'|' -f5)" = "inhYYvf" ] || fail "login"
[ "$(printf '%s' "$row" | cut -d'|' -f6)" = "L26eJXc2tDih" ] || fail "pass"

# --- http:// и пароль с двоеточием ---
n2=$(proxy_add_spec 'http://proxy.example:3128:user:pa:ss') || fail "http-спек не разобран"
row=$(proxy_get_row "$n2")
[ "$(printf '%s' "$row" | cut -d'|' -f2)" = "http" ] || fail "http тип"
[ "$(printf '%s' "$row" | cut -d'|' -f6)" = "pa:ss" ] || fail "пароль с ':' потерян"

# --- без логина ---
n3=$(proxy_add_spec '10.0.0.5:1080') || fail "спек без логина не разобран"
[ "$(proxy_get_row "$n3" | cut -d'|' -f5)" = "" ] || fail "логин должен быть пуст"

# --- мусор не принимаем ---
proxy_add_spec 'not-a-proxy' >/dev/null 2>&1 && fail "мусор принят"
proxy_add_spec '1.2.3.4:99999' >/dev/null 2>&1 && fail "порт 99999 принят"

# --- выключение/включение ---
proxy_set_enabled "$n" 0
[ "$(proxy_enabled_rows | grep -c .)" = 2 ] || fail "выключенный прокси остался в enabled"
proxy_set_enabled "$n" 1
[ "$(proxy_enabled_rows | grep -c .)" = 3 ] || fail "включённый не вернулся"

# --- Xray: outbounds + balancer ---
proxy_route_set 1
xo=$(proxy_xray_outbounds)
case "$xo" in *'"protocol":"socks"'*'"protocol":"http"'*) ;; *) fail "Xray outbounds неполные: $xo" ;; esac
xb=$(proxy_xray_balancer)
case "$xb" in *'"tag":"upstream"'*'"strategy":{"type":"random"}'*) ;; *) fail "balancer: $xb" ;; esac
xr=$(proxy_xray_rule)
case "$xr" in *'"balancerTag":"upstream"'*) ;; *) fail "rule: $xr" ;; esac
# Собираем кусок конфига и проверяем, что это валидный JSON.
jq -e . >/dev/null 2>&1 <<<"{ \"outbounds\": [ {\"protocol\":\"freedom\",\"tag\":\"direct\"}${xo} ], \"routing\": { \"balancers\": [${xb#,}], \"rules\": [ {\"type\":\"field\",\"inboundTag\":[\"api\"],\"outboundTag\":\"api\"}${xr} ] } }" \
    || fail "Xray-фрагмент с прокси не JSON"

# --- sing-box: outbounds + urltest + final ---
so=$(proxy_singbox_outbounds)
case "$so" in *'"type":"urltest"'*'"tag":"upstream"'*) ;; *) fail "sing-box outbounds: $so" ;; esac
[ "$(proxy_singbox_final)" = "upstream" ] || fail "sing-box final"
jq -e . >/dev/null 2>&1 <<<"{ \"outbounds\": [ {\"type\":\"direct\",\"tag\":\"direct\"}${so} ] }" \
    || fail "sing-box-фрагмент с прокси не JSON"

# --- режим выключен: ничего не добавляем ---
proxy_route_set 0
[ -z "$(proxy_xray_outbounds)" ] || fail "выключенный режим всё ещё даёт outbounds"
[ -z "$(proxy_singbox_final)" ] || fail "выключенный режим всё ещё даёт final"

# --- удаление ---
proxy_del "$n"
[ -z "$(proxy_get_row "$n")" ] || fail "прокси не удалён"

echo "✅ test-proxies: разбор, типы, outbounds и режим ок"
