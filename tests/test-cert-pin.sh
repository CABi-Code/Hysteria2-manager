#!/bin/bash
# Самоподписанный серт Hysteria2: ссылка несёт pinSHA256 (отпечаток), а не
# слепой insecure=1. Старые клиенты без pin по-прежнему получают insecure.
# Запуск: bash tests/test-cert-pin.sh
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export HY2M_DATA_DIR=$(mktemp -d)
export HY2M_CONFIG="$HY2M_DATA_DIR/config.yaml"
trap 'rm -rf "$HY2M_DATA_DIR"' EXIT

fail() { echo "❌ $1"; exit 1; }

openssl req -x509 -newkey rsa:2048 -nodes -days 2 \
    -subj '/CN=node.example' -keyout "$HY2M_DATA_DIR/key.pem" \
    -out "$HY2M_DATA_DIR/cert.pem" >/dev/null 2>&1 || fail "серт не сгенерирован"

cat > "$HY2M_CONFIG" <<YAML
listen: :443
tls:
  cert: $HY2M_DATA_DIR/cert.pem
  key: $HY2M_DATA_DIR/key.pem
masquerade:
  type: file
  file:
    dir: /var/www/nodepage
obfs:
  type: salamander
  salamander:
    password: "obfs"
YAML

source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/node.sh"
source "$SCRIPT_DIR/lib/protocols.sh"
source "$SCRIPT_DIR/lib/sub_links.sh"

printf 'NODE_HOST=node.example\n' > "$NODE_CONF"
proto_tls_trusted() { return 1; }          # самоподписанный
_proto_urlenc() { printf '%s' "$1"; }

want=$(openssl x509 -in "$HY2M_DATA_DIR/cert.pem" -outform DER \
       | openssl dgst -sha256 -binary | base64 -w0)
[ -n "$want" ] || fail "эталонный отпечаток пуст"

link=$(build_user_link u p)
case "$link" in *"pinSHA256=$want"*) ;; *) fail "в ссылке нет pinSHA256: $link" ;; esac
case "$link" in *'insecure=1'*) fail "insecure=1 остался рядом с pin: $link" ;; esac

# Кэш: второй вызов не должен пересчитывать (проверяем по неизменному значению).
[ "$(cert_pin_sha256 "$HY2M_DATA_DIR/cert.pem")" = "$want" ] || fail "кэш отпечатка"

# Настоящий (доверенный) серт: ни pin, ни insecure.
proto_tls_trusted() { return 0; }
link=$(build_user_link u p)
case "$link" in *'pinSHA256='*|*'insecure=1'*) fail "доверенный серт: лишний параметр: $link" ;; esac

echo "✅ test-cert-pin: pinSHA256 вместо insecure на самоподписанном серте"
