#!/bin/bash
# Сетевой профиль: политика сервера, разрешения админа, выбор клиента, слоты,
# протоколы, свои прокси и фильтр подписки. Без сети и systemd.
# Запуск: bash tests/test-netprofile.sh
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export HY2M_DATA_DIR=$(mktemp -d)
export HY2M_CONFIG="$HY2M_DATA_DIR/config.yaml"
mkdir -p "$HY2M_DATA_DIR/peers" "$HY2M_DATA_DIR/web/cluster"
trap 'rm -rf "$HY2M_DATA_DIR"' EXIT

source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/node.sh"
source "$SCRIPT_DIR/lib/netprofile.sh"

fail() { echo "❌ $1"; exit 1; }

printf 'NODE_HOST=fin.test\nNODE_NAME=Fin\n' > "$NODE_CONF"
printf 'all|1\n' > "$SERVER_ACCESS_FILE"
printf 'deu.test|deu.test\n' > "$CLUSTER_CONF"
printf 'deu.test|limited|1\n' > "$PEERS_DIR/deu.test.serveraccess"
printf 'gr.test|limited|1\n' > "$PEERS_DIR/gr.test.serveraccess"
printf 'deu.test|deu.test\ngr.test|gr.test\n' > "$CLUSTER_CONF"
printf 'hy2|1|1|443|udp\nvless|1|1|8443|tcp\n' > "$PEERS_DIR/deu.test.protocols"
printf 'hy2|1|1|443|udp\n' > "$PEERS_DIR/gr.test.protocols"
proto_state_lines() { printf 'hy2|1|1|443|udp\nvless|1|1|8443|tcp\ntrojan|1|1|8444|tcp\n'; }
cluster_peer_name() { printf '%s' "$1"; }

# --- политика: all и limited включены по умолчанию, слоты считаются ---
net_server_selected u fin.test || fail "сервер all не включён по умолчанию"
net_server_selected u deu.test || fail "сервер limited не включён по умолчанию"
[ "$(net_slots_used u)" = 2 ] || fail "limited не заняли слоты"

# --- выключить и включить обратно ---
net_client_set u deu.test 0 '*'
net_server_selected u deu.test && fail "limited не выключился"
[ "$(net_slots_used u)" = 1 ] || fail "выключенный limited занимает слот"
net_client_set u deu.test 1 '*'
net_server_selected u deu.test || fail "limited не включился"

# --- слотов меньше, чем выбрано: лишний гасится явной записью ---
net_client_set u gr.test 1 '*'
printf 'u|1|%s\n' "$(date +%s)" > "$NETSLOTS_FILE"
net_enforce_slots u
net_server_selected u deu.test || fail "первый limited потерял место"
net_server_selected u gr.test && fail "сервер остался включён сверх слотов"
[ "$(net_client_mode u gr.test)" = 0 ] || fail "лишний сервер не записан как выключенный"

# --- порядок серверов: первый в списке и есть «по умолчанию» ---
net_order_set u gr.test fin.test
[ "$(net_servers u | cut -f1 | head -1)" = gr.test ] || fail "порядок серверов не сохранился"
[ "$(net_proto_order_csv u deu.test | cut -d, -f1)" = hy2 ] || fail "протоколы потеряли порядок"

# --- порядок протоколов клиента ---
net_client_set u fin.test 1 "vless,hy2"
[ "$(net_client_set u fin.test 1 "vless,hy2"; net_proto_order_csv u fin.test | cut -d, -f1)" = vless ] \
    || fail "порядок протоколов не сохранился"

# --- админ block и grant ---
printf 'u|1|%s\n' "$(date +%s)" > "$NETSLOTS_FILE"
net_admin_set u deu.test block
net_server_selected u deu.test && fail "block не подействовал"
case "$(net_state_lines u)" in *'|blocked|'*) ;; *) fail "block не виден в состоянии" ;; esac
net_admin_set u deu.test grant
net_server_selected u deu.test || fail "grant не включил сервер"
[ "$(net_slots_used u)" = 0 ] || fail "grant занял слот"

# --- протоколы: админ сузил до hy2 ---
net_admin_set u fin.test allow hy2
net_proto_allowed u fin.test hy2 || fail "hy2 запрещён"
net_proto_allowed u fin.test vless && fail "vless не запрещён админом"
net_filter_links u <<< $'fin.test\thysteria2://u:p@fin.test:443#HY2\nfin.test\tvless://x@fin.test:8443#VLESS' \
    | grep -q '^vless://' && fail "фильтр пропустил запрещённый vless"
net_filter_links u <<< $'fin.test\thysteria2://u:p@fin.test:443#HY2' | grep -q '^hysteria2://' \
    || fail "фильтр вырезал разрешённый hy2"

# --- via-прокси привязан к протоколу и даёт отдельный ключ ---
net_admin_clear u fin.test
net_client_set u fin.test 1 "vless,trojan" >/dev/null
HY2M_PROXY_PASS=pass net_proxy_set u fin.test via socks5 93.184.216.34 1080 user 1 vless >/dev/null || fail "via не сохранён"
[ "$(net_proxy_proto u fin.test)" = vless ] || fail "via не привязан к протоколу"
net_proxy_enabled_for u vless || fail "via не включён"
net_proxy_direct_keys u | grep -q 'socks://' && fail "via-прокси попал в список прямых"

# Ключ прокси — дополнительный: обычный vless остаётся, рядом появляется «> proxy».
proto_build_vless() { printf 'vless://%s#%s\n' "$1" "$4"; }
proto_build_trojan() { printf 'trojan://%s#%s\n' "$1" "$4"; }
links=$(net_proxy_sub_links u pass fin.test 'Fin | {protocol} | online 0')
printf '%s\n' "$links" | grep -q 'u~proxy' || fail "прокси-ключ не получил служебный email"
printf '%s\n' "$links" | grep -q 'Fin > proxy' || fail "в подписи прокси-ключа нет «> proxy»"

# Второй протокол не затирает первый.
HY2M_PROXY_PASS=p2 net_proxy_set u fin.test via http 93.184.216.35 8080 user2 1 trojan >/dev/null || fail "второй via не сохранён"
[ "$(net_proxy_rows u fin.test | wc -l)" = 2 ] || fail "второй прокси затёр первый"
net_proxy_enabled_for u trojan || fail "trojan-прокси не включён"
net_proxy_xray_rules | grep -q '"user":\["u~proxy"\],"inboundTag":\["trojan-in"\]' \
    || fail "правило trojan-прокси не на служебный email"

# Снятие одного протокола не трогает второй.
net_proxy_del u fin.test vless >/dev/null
[ "$(net_proxy_rows u fin.test | awk -F'|' '$5!=""{print $11}')" = trojan ] || fail "снятие vless задело trojan"

# --- прямой прокси не привязан к серверу и даёт отдельный ключ ---
pid=$(net_proxy_direct_set u "" socks5 93.184.216.34 1080 user 1 0) || fail "direct не сохранён"
[ -n "$pid" ] || fail "direct не получил id"
net_proxy_direct_keys u | grep -q 'socks://' || fail "direct-прокси не дал ключ"
[ "$(net_proxy_direct_count u)" = 1 ] || fail "direct не посчитан"

# --- JSON-фрагмент Xray остаётся валидным даже с кавычкой в пароле ---
HY2M_PROXY_PASS='p"x' net_proxy_set u fin.test via socks5 93.184.216.34 1080 'u"x' 1 vless >/dev/null || fail "прокси с кавычкой не сохранён"
jq -e . >/dev/null <<<"{ \"outbounds\": [ {\"protocol\":\"freedom\",\"tag\":\"direct\"}$(net_proxy_xray_outbounds) ] }" \
    || fail "JSON Xray с прокси сломан"
jq -e . >/dev/null <<<"{ \"routing\": { \"rules\": [ $(net_proxy_xray_rules | sed 's/^,//') ] } }" \
    || fail "JSON правил Xray с прокси сломан"

# --- приватный прокси запрещён ---
HY2M_PROXY_PASS=pass net_proxy_set u fin.test via socks5 127.0.0.1 1080 '' 1 vless >/dev/null 2>&1
[ $? = 2 ] || fail "приватный адрес via принят"
net_proxy_direct_set u "" socks5 127.0.0.1 1080 '' 1 0 >/dev/null 2>&1
[ $? = 2 ] || fail "приватный адрес direct принят"

# --- удаление via — надгробие, direct — надгробие по id ---
net_proxy_del u fin.test
row=$(net_proxy_row u fin.test)
[ -n "$row" ] || fail "надгробие via не записано"
[ -z "$(printf '%s' "$row" | cut -d'|' -f5)" ] || fail "надгробие via содержит адрес"
net_proxy_direct_del u "$pid"
row=$(net_proxy_direct_row u "$pid")
[ -n "$row" ] || fail "надгробие direct не записано"
[ -z "$(printf '%s' "$row" | cut -d'|' -f4)" ] || fail "надгробие direct содержит адрес"

# --- прямые прокси: максимум и порядок ---
NET_PROXY_DIRECT_MAX=2
d1=$(net_proxy_direct_set u "" socks5 93.184.216.40 1080 '' 1 0) || fail "direct 1 не сохранён"
d2=$(net_proxy_direct_set u "" socks5 93.184.216.41 1080 '' 1 0) || fail "direct 2 не сохранён"
net_proxy_direct_set u "" socks5 93.184.216.42 1080 '' 1 0 >/dev/null 2>&1
[ $? = 4 ] || fail "прямые прокси не ограничены максимумом"
first=$(net_proxy_direct_keys u | head -1)
[ -n "$first" ] || fail "прямые прокси не попали в подписку"
net_proxy_direct_order u "$d2" "$d1"
first_after=$(net_proxy_direct_keys u | head -1)
case "$first_after" in *93.184.216.41*) ;; *) fail "порядок прокси не сохранился" ;; esac
net_proxy_direct_del u "$d1"; net_proxy_direct_del u "$d2"

# --- фильтр знает протокол по URI и хост сервера ---
[ "$(net_link_proto 'hysteria2://u:p@h:443#x')" = hy2 ] || fail "hy2 не распознан"
[ "$(net_link_proto 'vless://u@h:443?type=xhttp#x')" = vlessx ] || fail "vlessx не распознан"
[ "$(net_link_proto 'vless://u@h:443?type=tcp#x')" = vless ] || fail "vless не распознан"
[ "$(net_link_proto 'socks://abc@h:1080#x')" = proxy ] || fail "socks не распознан"

echo "✅ test-netprofile: политика, слоты, протоколы и прокси ок"
