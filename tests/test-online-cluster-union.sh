#!/bin/bash
# Счётчик «сейчас в сети» на витрине: люди по ВСЕМ свежим нодам кластера, а не
# только по своей. Один человек, подключённый к двум нодам, — это ОДИН человек,
# но ДВА подключения; витрина показывает оба числа, чтобы не выглядело, будто
# нода потерялась.
# Запуск: bash tests/test-online-cluster-union.sh
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export HY2M_DATA_DIR=$(mktemp -d)
mkdir -p "$HY2M_DATA_DIR/peers"
trap 'rm -rf "$HY2M_DATA_DIR"' EXIT

# Своя нода: alice онлайн, bob — нет.
printf 'alice\t1\t0\t0\t0\t0\t1\t100\t10.0.0.1\n' > "$HY2M_DATA_DIR/self.stats"
printf 'bob\t0\t0\t0\t0\t0\t0\t0\t\n'             >> "$HY2M_DATA_DIR/self.stats"
# Пиры: alice повторяется (тот же человек), carol — только там.
printf 'alice\t1\t0\t0\t0\t0\t0\t0\t10.0.0.1\n'   > "$HY2M_DATA_DIR/peers/a.stats"
printf 'carol\t2\t0\t0\t0\t0\t1\t100\t10.0.0.2,10.0.0.3\n' > "$HY2M_DATA_DIR/peers/b.stats"
# Протухшая нода: её юзера в онлайне быть не должно.
printf 'dave\t5\t0\t0\t0\t0\t1\t100\t\n' > "$HY2M_DATA_DIR/peers/old.stats"
touch -d '2 hours ago' "$HY2M_DATA_DIR/peers/old.stats"

out=$(cd "$SCRIPT_DIR/webapi" && python3 - <<'PY'
import os
import wa_online as o
users = sorted(o.connected_users())
print(len(users), ",".join(users), o.connected_sessions())
PY
)

[ "$out" = "2 alice,carol 4" ] || { echo "получили: $out"; echo "❌ кластерный онлайн считается не по всем свежим нодам"; exit 1; }
echo "✅ онлайн: люди объединяются по нодам, протухшая нода не считается, подключения — сумма"
