#!/bin/bash
# Порядок ключей в подписке и описание протокола в #фрагменте.
# Порядок одинаков на всех нодах (host → протокол → порт), иначе «сервер по
# умолчанию» — это первая строка — выглядит сломанным на соседях. Описание
# уходит в ?serverDescription=, его Happ рисует второй строкой.
# Запуск: bash tests/test-sub-order-desc.sh
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export HY2M_DATA_DIR=$(mktemp -d)
trap 'rm -rf "$HY2M_DATA_DIR"' EXIT

# shellcheck disable=SC1090
source "$SCRIPT_DIR/lib/config.sh"
# shellcheck disable=SC1090
source "$SCRIPT_DIR/lib/node.sh"

fail() { echo "❌ $1"; exit 1; }

# sub_order_links живёт в sub_links.sh, но тянет за собой половину проекта.
# Берём функцию из файла без source: проверяем ровно её.
eval "$(awk '/^sub_order_links\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "$SCRIPT_DIR/lib/sub_links.sh")"
declare -F sub_order_links >/dev/null || fail "sub_order_links не найдена"

# Вход нарочно в «естественном» порядке каждой ноды: свои ключи, потом чужие.
in=$(
    printf '%s\n' \
        'hysteria2://u:p@z.example:9000/?sni=z#z' \
        'vless://u@a.example:443?type=tcp#a' \
        'tuic://u:p@z.example:2053?sni=z#z' \
        'hysteria2://u:p@a.example:11478/?sni=a#a' \
        'ss://x@a.example:8388#a'
)
out=$(printf '%s\n' "$in" | sub_order_links)
expected=$(
    printf '%s\n' \
        'hysteria2://u:p@a.example:11478/?sni=a#a' \
        'vless://u@a.example:443?type=tcp#a' \
        'ss://x@a.example:8388#a' \
        'hysteria2://u:p@z.example:9000/?sni=z#z' \
        'tuic://u:p@z.example:2053?sni=z#z'
)
[ "$out" = "$expected" ] || { echo "получили:"; printf '%s\n' "$out"; fail "порядок ключей не host→протокол→порт"; }

# Одинаковый вход в другом порядке даёт тот же выход (детерминизм).
shuffled=$(printf '%s\n' "$in" | tac)
[ "$(printf '%s\n' "$shuffled" | sub_order_links)" = "$expected" ] \
    || fail "порядок зависит от входного порядка"

# Описание: подпись остаётся читаемой, base64 декодируется обратно.
# По умолчанию описания ВЫКЛЮЧЕНЫ (Hiddify показывает хвост как имя сервера),
# поэтому тест включает SUB_DESC явно — как это сделал бы админ в настройках.
proto_ss_method() { printf '2022-blake3-aes-128-gcm'; }
proto_tuic_cc()   { printf 'bbr'; }
_proto_urlenc()   { printf '%s' "$1" | sed 's/ /%20/g'; }
node_set SUB_DESC 1
frag=$(sub_frag 'Метка | SS22' "$(sub_desc_for SS22)")
case "$frag" in *'?serverDescription='*) ;; *) fail "описание не попало в #фрагмент" ;; esac
label=${frag%%\?*}
desc_b64=${frag#*\?serverDescription=}
[ "$label" = 'Метка%20|%20SS22' ] || fail "подпись испорчена: $label"
desc=$(printf '%s' "$desc_b64" | base64 -d 2>/dev/null)
[ "$desc" = 'Shadowsocks-2022 · 2022-blake3-aes-128-gcm' ] \
    || fail "описание не декодировалось: $desc"

# Без описания — ровно прежний #фрагмент, без хвоста.
[ "$(sub_frag 'Метка')" = 'Метка' ] || fail "sub_frag добавил хвост без описания"

# Выключено (по умолчанию) — описание не попадает даже при переданном desc.
node_set SUB_DESC ''
[ "$(sub_frag 'Метка' 'что-то')" = 'Метка' ] || fail "SUB_DESC=выкл, а хвост добавился"
[ "$(_sub_desc_flag)" = 0 ] || fail "флаг SUB_DESC не 0 при выключенном описании"
node_set SUB_DESC 1
[ "$(_sub_desc_flag)" = 1 ] || fail "флаг SUB_DESC не 1 при включённом описании"

echo "✅ порядок ключей и описание протокола в порядке"
