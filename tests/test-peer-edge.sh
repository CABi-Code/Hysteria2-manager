#!/bin/bash
# Диагноз пира: если :443 занят чужим веб-сервером, причина должна называть его,
# а не сваливаться в «секрет кластера / Caddy». Заголовок — данные из сети:
# в текст попадают только безопасные символы, длина ограничена.
# Запуск: bash tests/test-peer-edge.sh
set -uo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export HY2M_DATA_DIR=$(mktemp -d)
trap 'rm -rf "$HY2M_DATA_DIR"' EXIT
# shellcheck disable=SC1090
source "$SCRIPT_DIR/lib/config.sh"
# shellcheck disable=SC1090
source "$SCRIPT_DIR/lib/cluster.sh"

fail() { echo "❌ $1"; exit 1; }

edge=$(printf 'HTTP/2 200\r\nserver: nginx/1.22.1\r\ndate: today\r\n' | _peer_edge_name)
[ "$edge" = "nginx/1.22.1" ] || fail "nginx не распознан: «$edge»"

edge=$(printf 'HTTP/2 200\r\nServer: Caddy\r\n' | _peer_edge_name)
[ "$edge" = "Caddy" ] || fail "Caddy не распознан: «$edge»"

edge=$(printf 'HTTP/2 200\r\nserver: evil<script>alert(1)</script>\r\n' | _peer_edge_name)
case "$edge" in
    *'<'*|*'>'*|*'"'*|*'&'*) fail "в диагноз попала разметка: «$edge»" ;;
esac
[ "${#edge}" -le 40 ] || fail "заголовок не обрезан: ${#edge} символов"

edge=$(printf 'HTTP/2 200\r\ncontent-type: text/html\r\n' | _peer_edge_name)
[ -z "$edge" ] || fail "без Server должно быть пусто: «$edge»"

echo "✅ диагноз пира: чужой nginx назван, разметка вычищена"
