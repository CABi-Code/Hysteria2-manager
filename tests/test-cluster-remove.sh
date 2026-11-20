#!/bin/bash
# Исключение ноды из кластера: tombstone не даёт gossip вернуть её, ручное
# добавление снимает запрет, а нода, увидевшая свой host, сама стирает токен.
# Запуск: bash tests/test-cluster-remove.sh
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export HY2M_DATA_DIR=$(mktemp -d)
export HY2M_WEBROOT="$HY2M_DATA_DIR/web"
mkdir -p "$HY2M_WEBROOT/cluster" "$HY2M_DATA_DIR/peers"
trap 'rm -rf "$HY2M_DATA_DIR"' EXIT

# shellcheck disable=SC1090
source "$SCRIPT_DIR/lib/config.sh"
# shellcheck disable=SC1090
source "$SCRIPT_DIR/lib/cluster.sh"

# Сеть, Caddy и пересборка подписок в тесте не нужны.
sub_enabled() { return 0; }
node_host() { echo self.example; }
node_name() { echo self; }
secure_web_files() { :; }
setup_caddy() { :; }
regen_subscriptions() { :; }
publish_peers_list() { :; }
publish_manifest() { :; }
cluster_sync() { :; }
cluster_post() { return 0; }

fail() { echo "❌ $1"; exit 1; }

printf 'self|self.example\n' > "$CLUSTER_CONF"

# 1. Tombstone убирает живого пира из реестра и кэша.
printf 'peer-a|a.example\n' > "$CLUSTER_CONF"
mkdir -p "$PEERS_DIR"
printf 'a.example|100\n' > "$PEERS_DIR/peer-a.removed"
printf 'alice\tkey\n' > "$PEERS_DIR/peer-a.manifest"
cluster_apply_removed
grep -q '|a.example$' "$CLUSTER_CONF" && fail "tombstone не убрал пира из реестра"
[ -e "$PEERS_DIR/peer-a.manifest" ] && fail "кэш убранного пира остался"
cluster_tomb_has a.example || fail "tombstone не сохранился локально"

# 2. Gossip не воскрешает: обычное добавление отказывает, force — снимает.
cluster_add_peer peer-a a.example
grep -q '|a.example$' "$CLUSTER_CONF" && fail "gossip вернул исключённую ноду"
cluster_add_peer peer-a a.example force
grep -q '|a.example$' "$CLUSTER_CONF" || fail "ручное добавление не сработало"
cluster_tomb_has a.example && fail "ручное добавление не сняло tombstone"

# 3. Свой host в tombstone: нода отзывает токен и очищает реестр.
printf 'self.example|100\n' > "$CLUSTER_SECRET_FILE"
printf 'peer-a|a.example\n' > "$CLUSTER_CONF"
printf 'self.example|200\n' > "$PEERS_DIR/a.example.removed"
cluster_apply_removed
cluster_is_revoked || fail "нода не поняла, что её исключили"
[ -s "$CLUSTER_SECRET_FILE" ] && fail "кластерный токен не стёрт"
[ -s "$CLUSTER_CONF" ] && fail "реестр пиров не очищен"
[ -n "$(cluster_secret)" ] && fail "исключённая нода всё ещё отдаёт токен"

# 4. Новый join снимает исключение и даёт новый токен.
cluster_join "$(printf 'seed.example|new-secret' | base64 -w0)" >/dev/null || fail "join не сработал"
cluster_is_revoked && fail "join не снял маркер исключения"
[ -s "$CLUSTER_SECRET_FILE" ] || fail "join не записал токен"

echo "✅ cluster remove: tombstone, gossip, self-revoke и повторный join в порядке"
