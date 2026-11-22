#!/bin/bash
# Подтверждение в TUI — только (y)es/(N)o. Русские «да»/«д» больше не считаются
# согласием: приглашение теперь английское, и ответ должен совпадать с ним.
# Запуск: bash tests/test-is-yes.sh
set -uo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export HY2M_DATA_DIR=$(mktemp -d)
trap 'rm -rf "$HY2M_DATA_DIR"' EXIT
# shellcheck disable=SC1090
source "$SCRIPT_DIR/lib/config.sh"

fail() { echo "❌ $1"; exit 1; }
for a in y Y yes Yes YES; do is_yes "$a" || fail "не приняли $a"; done
for a in '' n N no NO да Да д нет 1 0 x; do
    is_yes "$a" && fail "приняли не-подтверждение «$a»"
done
echo "✅ подтверждение: только (y)es/(N)o"
