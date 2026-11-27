#!/bin/bash
# Возврат исключённой ноды: tombstone снимается записью state=0 даже в ту же
# секунду, нода снова попадает в реестр, а join-токен собирается из общего
# секрета. Проверяем и список исключённых — без него ноду нечем выбрать в меню.
# Запуск: bash tests/test-cluster-revive.sh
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
printf 'secret-value\n' > "$CLUSTER_SECRET_FILE"
printf 'peer-a|a.example\n' > "$CLUSTER_CONF"

# 1. Глобальное удаление: tombstone, нода ушла из реестра, видна в списке.
cluster_remove_peer_global a.example peer-a
cluster_tomb_has a.example || fail "tombstone не записан"
grep -q '|a.example$' "$CLUSTER_CONF" && fail "нода осталась в реестре"
[ "$(cluster_tomb_list)" = "a.example" ] || fail "убранная нода не попала в список для меню"

# 2. Возврат в ту же секунду: state=0 должен победить state=1 при равном ts.
cluster_revive_peer a.example peer-a
cluster_tomb_has a.example && fail "возврат в ту же секунду не снял tombstone"
grep -q '|a.example$' "$CLUSTER_CONF" || fail "нода не вернулась в реестр"
[ -z "$(cluster_tomb_list)" ] || fail "возвращённая нода осталась в списке исключённых"
grep -q '^a.example|.*|0$' "$CLUSTER_REMOVED_FILE" || fail "state=0 не записан"

# 3. После возврата gossip снова принимает ноду без force.
printf 'peer-b|b.example\n' > "$CLUSTER_CONF"
cluster_tomb_add b.example "$(date +%s)"
cluster_tomb_del b.example "$(date +%s)"
cluster_add_peer peer-b b.example
grep -q '|b.example$' "$CLUSTER_CONF" || fail "gossip не принял возвращённую ноду"

# 4. Join-токен: host|secret, base64 без переводов строки.
tok=$(cluster_join_token)
[ -n "$tok" ] || fail "join-токен пуст"
[ "$(printf '%s' "$tok" | base64 -d)" = "self.example|secret-value" ] \
    || fail "join-токен собран неверно"

# 5. Возврат самого себя запрещён: это не «вернуть», а сломать реестр.
cluster_revive_peer self.example && fail "разрешили вернуть себя"

# 6. Join после исключения: seed отдаёт свежий state=1 на наш host (в будущем —
#    как при расхождении часов). Join обязан слить его, но не отозваться, и
#    записать state=0 выше самого свежего ts.
printf 'self.example|9999999999|1\n' > "$PEERS_DIR/seed.removed"
peer_pull() { PEER_PULL_GOT=" removed"; }
cluster_join "$(printf 'seed.example|new-secret' | base64 -w0)" >/dev/null || fail "join не сработал"
cluster_is_revoked && fail "join самоотозвался на старом tombstone'е seed'а"
cluster_tomb_has self.example && fail "join не перекрыл state=1 своим state=0"
grep -q '^self.example|10000000000|0$' "$CLUSTER_REMOVED_FILE" \
    || fail "state=0 записан не выше свежего state=1"
grep -q '|self.example$' "$CLUSTER_CONF" || fail "join не вернул себя в реестр"
grep -q '|seed.example$' "$CLUSTER_CONF" || fail "join не записал seed"

# 7. Tombstone из сети с ESC не должен перекрашивать меню.
printf 'evil\033[31m.example|100|1\n' > "$CLUSTER_REMOVED_FILE"
case "$(cluster_tomb_list)" in
    *$'\033'*) fail "ESC из tombstone попал в вывод меню" ;;
esac

echo "✅ cluster revive: state=0, список исключённых и join-токен в порядке"
