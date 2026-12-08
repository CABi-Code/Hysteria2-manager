#!/bin/bash
# Параметры ссылок: devices/tg_id/kind, сводка, tombstone и жёсткий потолок
# при devices=0. Запуск: bash tests/test-sublinks.sh
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export HY2M_DATA_DIR=$(mktemp -d)
export HY2M_WEBROOT="$HY2M_DATA_DIR/web"
mkdir -p "$HY2M_WEBROOT/sub" "$HY2M_WEBROOT/cluster" "$HY2M_DATA_DIR/peers"
trap 'rm -rf "$HY2M_DATA_DIR"' EXIT

source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/limits.sh"
source "$SCRIPT_DIR/lib/sub_links.sh"

fail() { echo "❌ $1"; exit 1; }
sub_enabled() { return 0; }
secure_sub_files() { :; }
secure_web_files() { :; }
pwgen() { printf 'tok%s%s\n' "$(date +%s%N)" "$RANDOM$RANDOM"; }

printf 'ann:basepass\n' > "$USERS_DB"
set_user_limits ann 5 0 "" 0

primary=$(sub_token_for ann)
extra=$(sub_link_add ann 2 "" family)
[ -n "$extra" ] || fail "ссылка на 2 устройства не создалась"
[ "$(sub_link_devices ann "$extra")" = 2 ] || fail "devices ссылки не сохранились"
[ "$(sub_link_kind ann "$extra")" = family ] || fail "kind ссылки не сохранился"

summary=$(sub_links_summary ann)
[ "$summary" = "2|5|5|3|2|1" ] || fail "сводка: $summary (ждали 2|5|5|3|2|1)"

# Больше свободных, чем есть, закрепить нельзя.
sub_link_set_devices ann "$extra" 9 >/dev/null 2>&1 && fail "закрепили 9 устройств при 2 свободных"
[ "$(sub_link_devices ann "$extra")" = 2 ] || fail "неудачная правка изменила devices"

# Ссылка с Telegram-ом считается семейной.
family=$(sub_link_add ann 1 12345 family)
[ -n "$family" ] || fail "ссылка с tg_id не создалась"
[ "$(sub_links_family ann)" = 2 ] || fail "семейных не 2"

# Упавший лимит ужимает/снимает ссылки, но основную не трогает.
set_user_limits ann 3 0 "" 0
[ "$(sub_links_allocated ann)" -le 3 ] || fail "после снижения лимита закреплено больше 3"
[ -n "$(sub_token_for ann)" ] || fail "основная ссылка исчезла"

# Tombstone не считается ни ссылкой, ни устройством и не попадает в slotpass.
sub_link_remove ann "$family" >/dev/null 2>&1
sub_links_used ann | grep -qx '2' || fail "после снятия ссылки used=$(sub_links_used ann)"
sub_links_allocated ann | grep -qx '2' || fail "после снятия ссылки allocated=$(sub_links_allocated ann)"

# devices=0 — не бесконечность, а жёсткий потолок.
set_user_limits ann 0 0 "" 0
[ "$(sub_links_allowed ann)" = "${SUB_LINKS_HARD_MAX:-20}" ] || fail "devices=0 не дал жёсткий потолок"

echo "✅ test-sublinks: ok"
