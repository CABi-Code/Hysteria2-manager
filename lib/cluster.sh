#!/bin/bash
# ================================================
# Кластеризация нод для единой подписки.
# Ноды обмениваются манифестами ключей (за заголовком X-Cluster-Auth поверх TLS).
# Каждая нода держит полный кэш ключей кластера, поэтому ЛЮБАЯ нода отдаёт
# объединённую подписку. Обмен — периодический (cluster_sync, cron) + при правках.
# Активного удалённого CRUD в v1 нет (статика Caddy не исполняет код): юзера
# заводят на каждой ноде локально тем же именем, подписка объединяет их ключи.
# ================================================

# Нода исключена из кластера (её убрали «на всех»). До нового join токена у
# неё нет, и кластерный обмен для неё закрыт.
cluster_is_revoked() { [ -s "$CLUSTER_KICK_FILE" ]; }

# Кластерный токен ЭТОЙ ноды (создаётся при первом обращении). У исключённой
# ноды токена нет намеренно: пустой ответ — сигнал всем вызывающим «в кластер
# больше нельзя», а Caddy в setup_caddy подставляет вместо него одноразовое
# случайное значение, которое не знает никто.
cluster_secret() {
    cluster_is_revoked && return 0
    if [ ! -s "$CLUSTER_SECRET_FILE" ]; then
        pwgen -s 48 1 > "$CLUSTER_SECRET_FILE" 2>/dev/null
        chmod 600 "$CLUSTER_SECRET_FILE" 2>/dev/null
    fi
    cat "$CLUSTER_SECRET_FILE" 2>/dev/null
}

# ---- Tombstone нод: «этот сервер убран из кластера навсегда» --------------
# Строка «host|ts|state»: state=1 — убран, state=0 — осознанно возвращён
# (force-add/join). Два поля — старый формат, считается state=1.
#
# Почему не просто «удалить строку при возврате»: копия tombstone уже лежит в
# кэшах соседей и вернётся оттуда на первой же синхронизации. Снятие запрета —
# такая же запись LWW с более свежим ts, поэтому доезжает до всех и не
# воскрешается старыми копиями.
_tomb_latest() {   # host -> «ts state» (пусто, если записи нет)
    [ -f "$CLUSTER_REMOVED_FILE" ] || return 0
    awk -F'|' -v h="$1" '
        $1==h && NF>=2 {
            s = ($3 == "" ? 1 : $3 + 0)
            if (($2 + 0) > best) { best = $2 + 0; st = s }
            else if (($2 + 0) == best && s == 1) st = 1
        }
        END { if (best != "") printf "%.0f %s\n", best, st }' \
        "$CLUSTER_REMOVED_FILE" 2>/dev/null
}
cluster_tomb_has() {   # host -> 0/1 (последнее состояние = «убран»)
    local r; r=$(_tomb_latest "$1")
    [ -n "$r" ] && [ "${r#* }" = 1 ]
}
_tomb_set() {   # host ts state
    local host="$1" ts="$2" state="$3" tmp cur cts
    [ -n "$host" ] || return 1
    mkdir -p "$DATA_DIR"; touch "$CLUSTER_REMOVED_FILE"
    # Возврат (state=0) должен побеждать уже известный tombstone даже в ту же
    # секунду и при часах, отставших от соседа. Иначе «убрал и сразу вернул»
    # молча оставляет state=1: сравнение ts равное, а при равенстве побеждает
    # удаление. Сдвигаем только возврат — удаление по-прежнему проигрывает
    # более свежей записи, иначе старый узел мог бы отменить свежий возврат.
    if [ "$state" = "0" ] && [ -f "$CLUSTER_REMOVED_FILE" ]; then
        cur=$(_tomb_latest "$host"); cts="${cur%% *}"
        [[ "$cts" =~ ^[0-9]+$ ]] || cts=0
        [ "$ts" -le "$cts" ] && ts=$((cts + 1))
    fi
    tmp=$(mktemp) || return 1
    awk -F'|' -v h="$host" -v t="$ts" -v s="$state" '
        $1==h {
            os = ($3 == "" ? 1 : $3 + 0)
            if (($2 + 0) > (t + 0)) { t = $2 + 0; s = os }
            else if (($2 + 0) == (t + 0) && os == 1) s = 1
            next
        }
        NF>=1 { print }
        END { if (t != "") printf "%s|%.0f|%s\n", h, t, s }
    ' "$CLUSTER_REMOVED_FILE" > "$tmp" 2>/dev/null
    cat "$tmp" > "$CLUSTER_REMOVED_FILE"; rm -f "$tmp"
    chmod 600 "$CLUSTER_REMOVED_FILE" 2>/dev/null || true
}
cluster_tomb_add() { _tomb_set "$1" "${2:-$(date +%s)}" 1; }
cluster_tomb_del() {   # host — снять запрет более свежей записью state=0
    _tomb_set "$1" "$(date +%s)" 0
}
# Host'ы, которые сейчас считаются убранными (последняя запись state=1).
# Нужен меню: убранной ноды уже нет в реестре, и без этого списка её нечем
# вернуть — она исчезает из «Нод кластера» вместе со строкой.
cluster_tomb_list() {
    [ -f "$CLUSTER_REMOVED_FILE" ] || return 0
    awk -F'|' 'NF>=2 && $1!="" {
        s = ($3 == "" ? 1 : $3 + 0)
        if (($2 + 0) > ts[$1]) { ts[$1] = $2 + 0; st[$1] = s }
        else if (($2 + 0) == ts[$1] && s == 1) { st[$1] = 1 }
    }
    END { for (h in ts) if (st[h] == 1) print h }' \
        "$CLUSTER_REMOVED_FILE" 2>/dev/null \
        | sort | tr -d '\000-\010\013\014\016-\037\177' | cut -c1-120
}
publish_cluster_removed() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"; touch "$CLUSTER_REMOVED_FILE"
    cp -f "$CLUSTER_REMOVED_FILE" "$WEBROOT/cluster/removed" 2>/dev/null \
        || : > "$WEBROOT/cluster/removed"
    chmod 640 "$WEBROOT/cluster/removed" 2>/dev/null || true
    secure_web_files
}

# Исключить ЭТУ ноду из кластера: стереть свой токен, реестр и кэш пиров,
# переписать Caddyfile с чужим секретом и пересобрать подписки без соседей.
# Вызывается, когда в чужом tombstone появляется наш host. Повторный вход —
# только новым join-токеном (cluster_join снимает маркер).
cluster_self_revoke() {   # [reason]
    local reason="${1:-нода исключена из кластера}"
    [ -s "$CLUSTER_KICK_FILE" ] && return 0
    mkdir -p "$DATA_DIR"
    printf '%s|%s\n' "$(node_host)" "$(date +%s)" > "$CLUSTER_KICK_FILE"
    chmod 600 "$CLUSTER_KICK_FILE" 2>/dev/null || true
    # Свой токен — в ноль. Ветка cluster_secret() выше уже не даст создать новый.
    : > "$CLUSTER_SECRET_FILE" 2>/dev/null || true
    chmod 600 "$CLUSTER_SECRET_FILE" 2>/dev/null || true
    : > "$CLUSTER_CONF" 2>/dev/null || true
    if [ -d "$PEERS_DIR" ]; then
        rm -f "$PEERS_DIR"/* 2>/dev/null || true
    fi
    # Caddy держал старый секрет открытым текстом в матчере. Переписываем его:
    # в setup_caddy пустой cluster_secret заменяется одноразовым случайным.
    setup_caddy "$(node_host)" >/dev/null 2>&1 || true
    publish_peers_list
    regen_subscriptions
    echo "⛔ $reason. Кластерный доступ этой ноды отозван: токен стёрт,"
    echo "   реестр и кэш соседей очищены, /cluster/* больше не принимает старый секрет."
    echo "   Вернуться в кластер можно только новым join-токеном."
}

# Имя пира, пригодное для подстановки в путь. Имя приходит ИЗВНЕ (gossip
# привозит чужой peers.list) и становится частью пути `$PEERS_DIR/<имя>.<раздел>`,
# поэтому опасен ровно один класс символов — РАЗДЕЛИТЕЛИ ПУТИ: с ними «../..»
# уводит запись в любое место файловой системы, причём от root. См. P-134.
#
# Всё остальное намеренно НЕ трогаем, хотя соблазн «оставить только [a-zA-Z0-9]»
# велик. Имена пиров задаёт человек, и они бывают с пробелами и кириллицей
# («Finnish Noda 2», «Герм-1»). Переименование сменило бы имя файла кэша, старый
# файл остался бы лежать — а читаются они глобом (`peers/*.stats`), то есть нода
# считалась бы ДВАЖДЫ: двойной трафик, двойной онлайн, сорванные квоты. Цена
# косметики здесь — испорченный учёт, поэтому чистим минимум.
# Без слэша «..» в имени файла каталог не меняет, отдельно вычищать её незачем.
_cluster_safe_name() { local n="${1//\//_}"; printf '%s\n' "${n//\\/_}"; }

# Безопасный для терминала вид строки, приехавшей из сети (имя пира, tombstone).
# Управляющие символы, включая ESC, вырезаем: иначе чужой peers.list или
# cluster.removed может перекрасить/переписать меню админа. UTF-8 (кириллица,
# эмодзи) не трогаем — это не управляющие байты. Длину режем, чтобы строка не
# разъехалась. Для путей и сравнений по-прежнему используется сырое значение.
_cluster_disp() {
    printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037\177' | cut -c1-120
}

# Добавляет пир в реестр (без дублей по host).
# ОБА поля чистятся ЗДЕСЬ, на входе в реестр: это единственная точка, через
# которую пир попадает в наш файл, и дальше его читают полтора десятка мест.
# Третий аргумент force — осознанное ручное добавление/join: только оно снимает
# tombstone. Gossip зовёт без force, поэтому удалённая нода не воскресает из
# чужого peers.list на следующей же синхронизации.
cluster_add_peer() {   # name host [force]
    local name="$1" host="$2" force="${3:-}"
    [ -n "$host" ] || return 1
    # Хост идёт в URL (`https://$host/cluster/...`) и должен выглядеть как имя
    # или адрес. Что-то другое — это не пир, а попытка подсунуть чужой запрос.
    [[ "$host" =~ ^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$ ]] || return 1
    if [ "$force" = "force" ]; then
        # Осознанный возврат: снимаем запрет записью state=0 и сразу объявляем
        # его всем, иначе соседи продолжат отдавать старый tombstone.
        cluster_tomb_del "$host"
        declare -F publish_cluster_removed >/dev/null 2>&1 && publish_cluster_removed
    fi
    # Убранную ноду не возвращаем даже случайным добавлением. Себя это не
    # касается: свой host в tombstone — это приговор нам (cluster_self_revoke),
    # а не запрет на собственную строку в реестре.
    if [ "$host" != "$(node_host)" ] && cluster_tomb_has "$host"; then
        return 0
    fi
    name=$(_cluster_safe_name "${name:-$host}")
    touch "$CLUSTER_CONF"
    grep -q "|${host}\$" "$CLUSTER_CONF" 2>/dev/null && return 0
    printf '%s|%s\n' "$name" "$host" >> "$CLUSTER_CONF"
}

# host'ы пиров, кроме самого себя.
cluster_peers() {
    local self; self=$(node_host)
    awk -F'|' -v s="$self" '$2!="" && $2!=s {print $2}' "$CLUSTER_CONF" 2>/dev/null | sort -u
}

# Убирает пир ТОЛЬКО из реестра этой ноды + чистит его кэш. Без tombstone:
# следующий gossip может вернуть живого пира из чужого peers.list — это штатно.
_cluster_drop_peer_local() {   # host
    local host="$1" name tmp
    [ -n "$host" ] || return 1
    # Имя — через cluster_peer_name, а не своим awk: оно идёт в `rm -f` по путям
    # кэша, и грязное имя из отравленного реестра означало бы удаление файлов
    # вне peers/ (P-134). Кэш чистим только у того, кто в реестре и был.
    name=""
    grep -q "|${host}\$" "$CLUSTER_CONF" 2>/dev/null && name=$(cluster_peer_name "$host")
    tmp=$(mktemp) || return 1
    awk -F'|' -v h="$host" '$2!=h' "$CLUSTER_CONF" > "$tmp" && cat "$tmp" > "$CLUSTER_CONF"
    rm -f "$tmp"
    if [ -n "$name" ]; then
        # По CLUSTER_SYNC_SECTIONS, а не поимённым списком: перечисление здесь
        # уже отставало от состава разделов (в нём не было ни state-подобных
        # новичков, ни rates), и новый раздел молча оставлял бы за собой мусор.
        # Тот же класс ошибки, что P-112: список, о котором надо помнить.
        local s
        for s in $CLUSTER_SYNC_SECTIONS rates stats online peers.list removed; do
            rm -f "$PEERS_DIR/${name}.${s}" 2>/dev/null
        done
    fi
}

# Локальное удаление: пир пропадает только у нас. Если он жив и есть в чужих
# реестрах, gossip вернёт его обратно — для «убрать совсем» есть
# cluster_remove_peer_global.
cluster_remove_peer() {   # host
    local host="$1"
    [ -n "$host" ] || return 1
    _cluster_drop_peer_local "$host"
    publish_peers_list
    regen_subscriptions
}

# Глобальное удаление: tombstone в файловом канале + немедленный крючок всем,
# включая саму убираемую ноду. Tombstone не даёт gossip вернуть её, а нода,
# увидев свой host, сама стирает токен и перестаёт быть частью кластера.
# Это и есть отзыв доступа: общий секрет знает каждая нода, поэтому одного
# «удалить из реестра» мало — убранная нода продолжила бы забирать манифесты.
cluster_remove_peer_global() {   # host [name]
    local host="$1" name="${2:-}" peers
    [ -n "$host" ] || return 1
    [ "$host" = "$(node_host)" ] && return 1     # себя так не убирают
    # Сначала объявление в файловом канале, потом крючки. Тогда нода, которую
    # будим, уже может забрать наш tombstone, а не прибежит впустую.
    peers=$(cluster_peers 2>/dev/null)
    cluster_tomb_add "$host" "$(date +%s)"
    publish_cluster_removed
    # Крючок убираемой ноде — до локального удаления: после него её уже нет в
    # cluster_peers, и попросить её синхронизироваться было бы некем.
    ( cluster_post "$host" "/v1/cluster/nudge" 5 >/dev/null 2>&1 & ) 2>/dev/null
    _cluster_drop_peer_local "$host"
    publish_peers_list
    if [ -n "$peers" ]; then
        local h
        while read -r h; do
            [ -n "$h" ] && [ "$h" != "$host" ] \
                && ( cluster_post "$h" "/v1/cluster/nudge" 5 >/dev/null 2>&1 & ) 2>/dev/null
        done <<< "$peers"
    fi
    regen_subscriptions
    return 0
}

# Осознанный возврат ранее исключённой ноды. Пишет state=0 (LWW) и добавляет
# пир в реестр с force. Одного этого мало, если нода успела самоотозваться: её
# маркер и пустой секрет снаружи не снять, поэтому на самой ноде нужен
# join-токен (Подписка → 3). Меню печатает его рядом с подтверждением.
cluster_revive_peer() {   # host [name]
    local host="$1" name="${2:-}"
    [ -n "$host" ] || return 1
    [ "$host" = "$(node_host)" ] && return 1     # себя так не возвращают
    # cluster_add_peer force сам пишет state=0 и публикует снятие запрета.
    cluster_add_peer "${name:-$host}" "$host" force || return 1
    publish_peers_list
    return 0
}

# Применить tombstone'ы, приехавшие файловым каналом. LWW по ts: более свежая
# запись побеждает, поэтому повторное «удалить» не отменяется старой копией.
# Свой host в tombstone = нас исключили: cluster_self_revoke.
# Аргумент noself — слить чужие записи, но не отзывать себя: так cluster_join
# сначала узнаёт самый свежий ts своего tombstone'а и пишет state=0 выше него.
cluster_apply_removed() {   # [noself]
    sub_enabled || return 0
    local merged host ts st self
    merged=$(
        { [ -f "$CLUSTER_REMOVED_FILE" ] && cat "$CLUSTER_REMOVED_FILE"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.removed 2>/dev/null; } \
        | awk -F'|' 'NF>=2 && $1!="" {
              s = ($3 == "" ? 1 : $3 + 0)
              if (($2 + 0) > ts[$1]) { ts[$1] = $2 + 0; st[$1] = s; }
              else if (($2 + 0) == ts[$1] && s == 1) { st[$1] = 1; }
          }
          END { for (h in ts) printf "%s|%.0f|%s\n", h, ts[h], st[h] }'
    )
    [ -n "$merged" ] || return 0
    printf '%s\n' "$merged" > "${CLUSTER_REMOVED_FILE}.new" 2>/dev/null || return 0
    mv "${CLUSTER_REMOVED_FILE}.new" "$CLUSTER_REMOVED_FILE" 2>/dev/null || return 0
    chmod 600 "$CLUSTER_REMOVED_FILE" 2>/dev/null || true
    # Слитые записи перепубликуем сразу: иначе tombstone, приехавший от соседа,
    # остаётся только у нас и исчезает вместе с нами — а он должен переживать
    # выпадение ноды, которая его создала.
    publish_cluster_removed
    self=$(node_host)
    if [ "${1:-}" != "noself" ] && [ -n "$self" ] && cluster_tomb_has "$self"; then
        cluster_self_revoke "эту ноду исключили из кластера"
        return 0
    fi
    # Живой пир, уже записанный в реестр, но получивший tombstone от другой
    # ноды, убираем локально. publish не нужен: наш реестр и так уедет gossip'ом.
    local changed=0
    while IFS='|' read -r host ts st; do
        [ -n "$host" ] || continue
        [ "$st" = 1 ] || continue                # state=0 — ноду вернули осознанно
        [ "$host" = "$self" ] && continue
        grep -q "|${host}\$" "$CLUSTER_CONF" 2>/dev/null || continue
        _cluster_drop_peer_local "$host"
        changed=1
    done <<< "$merged"
    [ "$changed" = 1 ] && publish_peers_list
    return 0
}

# Tombstone'ы отдельным проходом ДО общего gossip. Иначе peers.list соседа в
# том же прогоне успевает вернуть host, который приехал убранным (state=1), и
# выкидывает его только следующий прогон; а при возврате ноды (state=0) её
# пропускают ровно так же. Один маленький файл на пира раз в пять минут.
cluster_pull_removed() {
    sub_enabled || return 0
    mkdir -p "$PEERS_DIR"
    local host name
    # Параллельно, как rates: мёртвый пир иначе стоит полный таймаут, и
    # последовательный проход по трём нодам съедает полминуты до начала работы.
    while IFS= read -r host; do
        [ -n "$host" ] || continue
        name=$(cluster_peer_name "$host")
        peer_pull "$host" "$name" removed 6 &
    done < <(cluster_peers)
    wait
}

# Публикует реестр пиров статикой (для gossip между нодами).
publish_peers_list() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"
    cp -f "$CLUSTER_CONF" "$WEBROOT/cluster/peers.list" 2>/dev/null || true
    secure_web_files
}

# Имя пира по его хосту (реестр CLUSTER_CONF, строки «name|host»). Пира нет в
# реестре — безопасное имя из самого хоста. Без awk/tr: зовётся в цикле по пирам
# на каждой синхронизации.
#
# Санитайз обязателен и для значения ИЗ РЕЕСТРА, а не только для запасного из
# хоста. Через эту функцию проходят ВСЕ пять мест, где имя становится путём
# (`$PEERS_DIR/$name.$раздел`), плюс `rm -f` в cluster_remove_peer, — а в реестр
# имя попадает из чужого peers.list по gossip. Раньше чистился только запасной
# путь, и `../../..` в имени превращалось в запись файла от root в любом месте
# файловой системы: P-134. Чистка стоит и на входе (cluster_add_peer), эта —
# вторая линия, потому что реестр мог быть отравлен до обновления.
cluster_peer_name() {   # host -> name
    local n h
    if [ -f "$CLUSTER_CONF" ]; then
        while IFS='|' read -r n h || [ -n "$n" ]; do
            [ "$h" = "$1" ] && [ -n "$n" ] && { _cluster_safe_name "$n"; return 0; }
        done < "$CLUSTER_CONF"
    fi
    _cluster_safe_name "$1"
}

# Запрос к пиру с кластерной аутентификацией.
cluster_call() {   # host path [timeout] -> stdout
    local host="$1" path="$2" to="${3:-8}" secret
    secret=$(cluster_secret)
    [ -n "$secret" ] || return 1       # нода исключена — своего токена нет
    # Разделы с адресами клиентов проходят хэшер ДО записи в кэш: сосед на
    # старой версии ещё шлёт адреса открытыми, а у нас они так лежать не должны
    # (P-176). Хэш у соседа с той же солью проходит без изменений.
    case "$path" in
        /cluster/stats|/cluster/ips|/cluster/subips|/cluster/online)
            curl_sec X-Cluster-Auth "$secret" -fsS --max-time "$to" "https://${host}${path}" 2>/dev/null | ip_scrub ;;
        *)
            curl_sec X-Cluster-Auth "$secret" -fsS --max-time "$to" "https://${host}${path}" 2>/dev/null ;;
    esac
}

# POST к пиру тем же секретом. Отдельно от cluster_call: тот тянет данные
# (GET по статике Caddy), а этот дёргает ручку Web API пира.
cluster_post() {   # host path [timeout] -> stdout
    local host="$1" path="$2" to="${3:-5}" secret
    secret=$(cluster_secret)
    [ -n "$secret" ] || return 1
    curl_sec X-Cluster-Auth "$secret" -fsS -X POST --max-time "$to" \
        "https://${host}/api${path}" 2>/dev/null
}

# ---- Единственный вход данных пира в кэш --------------------------------
# Всё, что приезжает от соседа, ложится в `$PEERS_DIR/<имя>.<раздел>` ТОЛЬКО
# отсюда. Раньше таких мест было семь, каждое со своим `printf > файл`, и ни
# одно не смотрело, что именно пишет. Три вещи, ради которых вход один:
#   * форма. Имя профиля и токен из чужого раздела дальше становятся путём
#     файла, адресом `sed` и аргументом `rm` под root (P-138, P-139). Строка,
#     у которой ключевое поле не подошло под форму, в кэш не попадает;
#   * одно соединение. Разделы пира забираются одним curl по одному TLS-каналу,
#     а не по рукопожатию на раздел: полная синхронизация стоила 23 рукопожатия
#     на пира, теперь два (проба + забор);
#   * атомарность. Раздел пишется во временный файл и встаёт на место `mv` —
#     читатель (тик скорости, Web API) не видит полфайла.
# Адреса клиентов по дороге хэшируются (P-176) — как раньше в cluster_call.

# Отбросить строки, у которых ключевое поле не похоже на имя/токен.
_peer_section_filter() {   # раздел ; stdin -> stdout
    local fs='|' col=1 max=64 empty=0 hash=0
    case "$1" in
        state|erase|pwreset|ipforget|expiry|userlimits|abuse|freeplan|freeplanoff|ips|roster) ;;
        removed)
            # «host|ts». Host — то же, что проходит cluster_add_peer: имя или
            # адрес без разделителей пути. Иначе tombstone стал бы способом
            # подсунуть мусор в реестр/имена файлов кэша (P-134).
            awk -F'|' 'NF>=2 && $1 ~ /^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$/ \
                        && $2 ~ /^[0-9]+$/ && ($3 == "" || $3 ~ /^[01]$/)'
            return ;;
        rates)          hash=1 ;;             # строки «#ключ|значение» — шапка
        manifest|stats) fs='\t' ;;
        subips)         max=128 ;;            # ключ — токен подписки
        tgbind)         col=2; empty=1 ;;     # пустое имя = отвязка
        subtokens)
            awk -F: 'NF==2 && $1 ~ /^[A-Za-z0-9_-]+$/ && length($1) <= 64 \
                     && $2 ~ /^[A-Za-z0-9_-]+$/ && length($2) >= 16 && length($2) <= 128'
            return ;;
        sublinks)
            # user|token|devices|tg_id|kind|ts — token становится ключом
            # сравнения и не путём файла, но форму проверяем как у subtokens.
            awk -F'|' 'NF>=6 && $1 ~ /^[A-Za-z0-9_-]+$/ && length($1) <= 64 \
                       && $2 ~ /^[A-Za-z0-9_-]+$/ && length($2) >= 16 && length($2) <= 128 \
                       && $3 ~ /^[0-9]+$/ && ($3+0) <= 1000 \
                       && ($4 == "" || $4 ~ /^[0-9]+$/) \
                       && $5 ~ /^(owner|device|family|deleted)$/ \
                       && $6 ~ /^[0-9]+$/' 
            return ;;
        *) cat; return ;;                     # не про профили: разбирает читатель
    esac
    awk -F"$fs" -v c="$col" -v max="$max" -v e="$empty" -v h="$hash" '
        h && /^#/ { print; next }
        { k = $c }
        (k == "" && e) || (k ~ /^[A-Za-z0-9_-]+$/ && length(k) <= max)'
}

# Забрать разделы пира в кэш. Пустой или неудачный ответ прошлый кэш НЕ
# затирает — кроме разделов из пятого аргумента: там «не ответил» значит «ноль»
# (онлайн и скорость недоступного пира не должны залипать на старом значении).
# Имена реально обновлённых разделов — в PEER_PULL_GOT. Код 0 — пришло хоть что-то.
PEER_PULL_GOT=""
peer_pull() {   # host name "разделы" [timeout] ["разделы-обнуляемые"]
    local host="$1" name="$2" to="${4:-8}" zero=" ${5:-} " s dir args=()
    PEER_PULL_GOT=""
    [ -n "$(cluster_secret)" ] || return 1    # исключённая нода ничего не тянет
    mkdir -p "$PEERS_DIR"
    dir=$(mktemp -d "$PEERS_DIR/.pull.XXXXXX") || return 1
    for s in $3; do args+=(-o "$dir/$s" "https://${host}/cluster/$s"); done
    # --fail: на 404 (раздела у старой ноды нет) файл не создаётся вовсе.
    # --connect-timeout: мёртвый пир стоит 4 с на раздел, а не полный таймаут.
    curl_sec X-Cluster-Auth "$(cluster_secret)" -sS --fail \
        --connect-timeout 4 --max-time "$to" "${args[@]}" >/dev/null 2>&1
    for s in $3; do
        if [ -s "$dir/$s" ]; then
            case "$s" in
                stats|ips|subips|online) ip_scrub < "$dir/$s" ;;
                *) cat "$dir/$s" ;;
            esac | _peer_section_filter "$s" > "$dir/$s.ok" 2>/dev/null
            # Ответ был, а после фильтра пусто — раздел целиком негодный: это
            # то же, что «не ответил», прошлый кэш остаётся.
            if [ -s "$dir/$s.ok" ]; then
                mv -f "$dir/$s.ok" "$PEERS_DIR/${name}.${s}" && PEER_PULL_GOT="$PEER_PULL_GOT $s"
                continue
            fi
        fi
        case "$zero" in *" $s "*) : > "$PEERS_DIR/${name}.${s}" ;; esac
    done
    rm -rf "$dir"
    [ -n "$PEER_PULL_GOT" ]
}

# ---- Крючки «сделай сейчас» ---------------------------------------------
# Обмен в кластере построен на том, что каждая нода ЗАБИРАЕТ данные своим
# кроном (~5 мин). Для денег это слишком долго: человек оплатил и сразу открыл
# кабинет, а профиль на соседях ещё не заведён — он видит один сервер вместо
# всех и считает, что купил неработающее. Крючок ничего не передаёт, он лишь
# говорит соседу «синхронизируйся сейчас», и тот забирает всё сам — прежним
# путём, с прежними проверками.
#
# Best-effort ПО ЗАМЫСЛУ: нода старой версии ответит 404, лежачая — ничем, и
# оба случая штатны, потому что крон остаётся страховкой. Поэтому в фоне и
# молча: ставить оплату в зависимость от доступности соседа нельзя.
cluster_nudge_peers() {
    sub_enabled || return 0
    local host
    while read -r host; do
        [ -n "$host" ] || continue
        ( cluster_post "$host" "/v1/cluster/nudge" 5 >/dev/null 2>&1 & ) 2>/dev/null
    done < <(cluster_peers)
    return 0
}

# ---- «Обновите менеджер» по файловому каналу ----------------------------
# Раньше это был POST в Web API соседа. Так делать нельзя: Web API — отдельный
# компонент, который на ноде без кабинета незачем включать, и кластер оказался
# завязан на его наличие. Получался замкнутый круг — нода отстала, крючок в неё
# не доходит, нода отстаёт дальше (P-133). Файловый канал такой болезни не
# подвержен по построению: если он не работает, кластера нет вообще, и это
# видно сразу, а не только при обновлении.
#
# Механика — объявление, а не команда. Мы кладём в свой раздел `updatereq`
# строку «версия|ts», соседи забирают её обычной синхронизацией и решают САМИ.
# Ровно та же форма, что у `erase`/`pwreset`, с двумя обязательными оговорками:
#   * чужую просьбу мы НЕ перепубликовываем (в нашем файле только наша) —
#     иначе объявление станет бессмертным, правило 3 в CLUSTER-SCOPE.md;
#   * применённый ts запоминается, иначе просьба сработает на каждом sync и
#     превратится в переустановку менеджера раз в пять минут.

# Объявить просьбу. Версия — та, что сейчас в репозитории (до неё и подтянутся);
# не смогли узнать — своя, тогда отстающие всё равно догонят нас.
cluster_request_update() {
    sub_enabled || return 0
    # Просим догнать САМУЮ НОВУЮ из известных версий: репозитория или нашу.
    # Брать только репозиторий нельзя — `raw.githubusercontent.com` отдаёт из
    # CDN и первые минуты после пуша показывает предыдущую версию. Поймано на
    # живой ноде: просьба вышла на версию, которая у соседей уже стояла, то есть
    # в никуда. Обе функции через declare: cluster.sh грузится раньше update.sh,
    # и при частичной загрузке падать здесь незачем.
    local ver="" mine="${MANAGER_VERSION:-}"
    declare -F manager_remote_version >/dev/null 2>&1 \
        && ver=$(manager_remote_version force 2>/dev/null | tr -d '[:space:]')
    # Обе стороны — только если это ВЕРСИЯ. «unknown» (VERSION не прочиталась)
    # в sort -V оказывается выше любых цифр, и такая просьба гнала бы соседей в
    # бесконечные попытки догнать несуществующее.
    declare -F _ver_ok >/dev/null 2>&1 || _ver_ok() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)*$ ]]; }
    _ver_ok "$ver"  || ver=""
    _ver_ok "$mine" || mine=""
    if [ -z "$ver" ]; then
        ver="$mine"
    elif [ -n "$mine" ] && declare -F _ver_gt >/dev/null 2>&1 && _ver_gt "$mine" "$ver"; then
        ver="$mine"
    fi
    # Ни одной вменяемой версии — публиковать нечего. Пустая просьба лучше
    # вредной: пусть админ увидит, что не получилось, и повторит.
    [ -n "$ver" ] || { echo ""; return 1; }
    printf '%s|%s\n' "$ver" "$(date +%s)" > "$UPDATEREQ_FILE"
    chmod 600 "$UPDATEREQ_FILE" 2>/dev/null
    publish_cluster_updatereq
    printf '%s' "$ver"
}

# Публикация нашей просьбы (только нашей — чужие сюда не попадают никогда).
publish_cluster_updatereq() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"
    cp -f "$UPDATEREQ_FILE" "$WEBROOT/cluster/updatereq" 2>/dev/null || : > "$WEBROOT/cluster/updatereq"
    chmod 640 "$WEBROOT/cluster/updatereq" 2>/dev/null || true
}

# Применить самую свежую просьбу соседей. Зовётся из cluster_sync.
cluster_apply_updatereq() {
    [ -d "$PEERS_DIR" ] || return 0
    # Сравнение версий и сам апдейт живут в lib/update.sh. Нет их — молча ничего
    # не делаем: пропущенное обновление лечится повторной просьбой.
    declare -F _ver_gt >/dev/null 2>&1 && declare -F manager_local_version >/dev/null 2>&1 || return 0
    declare -F manager_update_silent >/dev/null 2>&1 || return 0
    local newest_ts=0 newest_ver="" f ver ts now last
    now=$(date +%s)
    for f in "$PEERS_DIR"/*.updatereq; do
        [ -f "$f" ] || continue
        IFS='|' read -r ver ts < "$f"
        [[ "$ts" =~ ^[0-9]+$ ]] || continue
        # Не версия — не просьба. Сосед мог отдать «unknown» (у него не
        # прочиталась VERSION) или мусор, а sort -V поставит такое выше любых
        # цифр и загонит нас в попытки догнать несуществующее.
        declare -F _ver_ok >/dev/null 2>&1 && { _ver_ok "$ver" || continue; }
        [ "$ts" -gt "$newest_ts" ] && { newest_ts=$ts; newest_ver=$ver; }
    done
    [ "$newest_ts" -gt 0 ] || return 0

    # СВЕРКА ПО ФАКТУ, а не дельта по ts. Триггер — «просят версию новее нашей»,
    # и он остаётся верным, пока дело не сделано. Одной метки «этот ts я видел»
    # тут категорически недостаточно: обновление может не доехать (сеть,
    # install.sh упал, а на живой проверке — GitHub raw отдал из CDN версию
    # старее объявленной), и повторить было бы уже нечем — новой метки времени
    # взяться неоткуда. Это ровно правило 7 из docs/guide/CLUSTER-SCOPE.md:
    # у дельты по ts обязан быть напарник, смотрящий на факт.
    _ver_gt "$newest_ver" "$(manager_local_version)" || return 0

    # Просьба протухла — перестаём по ней дёргаться. Иначе объявление с
    # недостижимой версией (опечатка, откат репозитория) осталось бы вечным
    # поводом переустанавливать менеджер по кругу.
    [ $(( now - newest_ts )) -lt "${UPDATEREQ_TTL_SEC:-86400}" ] || return 0

    # Пауза между попытками. Без неё сверка по факту превратилась бы в
    # переустановку на КАЖДОЙ синхронизации, пока версия не сойдётся.
    last=$(cat "$UPDATEREQ_SEEN_FILE" 2>/dev/null)
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    [ $(( now - last )) -ge "${UPDATEREQ_RETRY_SEC:-1800}" ] || return 0

    # Метку попытки ставим ДО запуска: install.sh подменяет файлы под работающим
    # процессом, и «запишу, когда закончится» здесь не выполнится.
    printf '%s\n' "$now" > "$UPDATEREQ_SEEN_FILE"
    chmod 600 "$UPDATEREQ_SEEN_FILE" 2>/dev/null
    manager_update_silent
}

# Что видит админ, нажавший «обновить соседей». Ответа с той стороны здесь нет
# и быть не может: мы не зовём соседа, а выкладываем объявление. Поэтому вместо
# ложного «💚 запущено» честно показываем, кто просьбу заберёт и когда.
cluster_update_peers() {
    sub_enabled || { echo "  ⚪ Подписка не настроена — публиковать просьбу некуда."; return 0; }
    local ver host n=0
    # Не смогли назвать версию (VERSION не читается и сеть молчит) — публиковать
    # нечего: просьба без версии либо не сработает, либо сработает не туда.
    if ! ver=$(cluster_request_update) || [ -z "$ver" ]; then
        echo "  ❌ Не удалось определить версию для просьбы."
        echo "     Проверьте файл VERSION менеджера и доступность GitHub, затем повторите."
        return 1
    fi
    while read -r host; do
        [ -n "$host" ] || continue
        n=$((n + 1))
        echo "  📨 $host — заберёт на своей синхронизации"
    done < <(cluster_peers)
    [ "$n" -gt 0 ] || { echo "  ⚪ Пиров нет."; return 0; }
    echo ""
    echo "  Просьба обновиться до ${ver} опубликована в разделе updatereq."
    echo "  Соседи заберут её своим кроном (до ~5 мин) и обновятся сами."
    echo "  Ход обновления — на самой ноде в update.log; версии — колонка версии пира."
    return 0
}

# ---- Здоровье пиров -----------------------------------------------------
# Кто отвечает на :443 по заголовку Server. Нужен только для текста диагноза:
# /cluster/* — статика Caddy, и если порт занял чужой веб-сервер (nginx и т.п.),
# он отдаёт свои 404, а данные ноды до соседей не доходят. Заголовок чужой:
# оставляем только безопасные символы и режем длину, чтобы он не стал разметкой
# в сообщении админу.
_peer_edge_name() {   # stdin: заголовки ответа -> «nginx/1.22.1» или пусто
    awk 'tolower($0) ~ /^server:/ {
             sub(/^[^:]*:[ \t]*/, "")
             gsub(/[^A-Za-z0-9._\/ -]/, "")
             sub(/[ \t\r]+$/, "")
             print substr($0, 1, 40)
             exit
         }'
}

# Диагноз по пиру. DNS проверяем ОТДЕЛЬНО от HTTPS: пропавшая A-запись (смена
# NS, домен за прокси-CDN) выглядит так же, как «пир выключен», но чинится
# совсем иначе — и клиенты при этом ловят ровно тот же обрыв, что и мы.
peer_probe() {   # host -> 0/1, печатает причину при отказе
    local host="$1"
    # Сначала реальный запрос: он единственный судья доступности. DNS проверяем
    # ТОЛЬКО чтобы объяснить уже случившийся отказ — иначе флапающий резолвер
    # (негативный кэш апстрима после смены NS отдаёт NXDOMAIN через раз)
    # хоронил бы живого пира, до которого curl достучался бы сам.
    cluster_call "$host" "/cluster/manifest" 8 >/dev/null 2>&1 && return 0
    local tls_ok=1
    echo | timeout 8 openssl s_client -connect "${host}:443" -servername "$host" \
        >/dev/null 2>&1 || tls_ok=0
    if ! getent hosts "$host" >/dev/null 2>&1; then
        echo "домен не резолвится (нет A-записи / DNS)"
    elif [ "$tls_ok" = 0 ]; then
        echo "не отвечает на :443 (нода лежит / файрвол)"
    elif ! echo | timeout 8 openssl s_client -connect "${host}:443" -servername "$host" \
              -verify_return_error >/dev/null 2>&1; then
        # Рукопожатие проходит, проверка цепочки — нет. Так выглядит нода,
        # которой Caddy не смог выписать Let's Encrypt и откатился на свой CA:
        # клиенты при этом не могут ни забрать подписку, ни поднять TLS-протокол.
        echo "сертификат невалиден (самоподписанный / не переоформлен)"
    else
        # Сертификат и TLS в порядке, а /cluster/manifest всё равно не отдался.
        # Две частые причины различимы по заголовку Server: либо на :443 стоит
        # не Caddy и просто не проксирует /cluster/*, либо Caddy на месте, но
        # секрет кластера разошёлся. Текст ведёт к разным действиям, поэтому
        # не сваливаем их в один «Caddy/секрет».
        local edge=""
        edge=$(curl -sS -o /dev/null -D - --max-time 8 "https://${host}/" 2>/dev/null \
               | _peer_edge_name)
        if [ -n "$edge" ] && [ "${edge%%/*}" != "Caddy" ]; then
            echo "на :443 отвечает ${edge}, а не Caddy — /cluster/* не проксируется"
        else
            echo "сертификат ок, но данные не отдаёт (секрет кластера / Caddy)"
        fi
    fi
    return 1
}

# Итог опроса пира на диск. Пишется и при молчаливом cron-прогоне — иначе
# недоступность видно только в verbose-логе ручной синхронизации.
peer_health_set() {   # host name ok reason
    mkdir -p "$PEERS_DIR" 2>/dev/null
    local tmp; tmp=$(mktemp) || return 0
    grep -v "^$1|" "$PEERS_HEALTH_FILE" 2>/dev/null > "$tmp"
    printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$(date +%s)" "$4" >> "$tmp"
    cat "$tmp" > "$PEERS_HEALTH_FILE"; rm -f "$tmp"
}

# Сводка для TUI/бота: пусто = всё в порядке. Иначе строки «name (host) — причина».
# Пир, по которому синхронизации не было дольше PEER_STALE_SEC, тоже проблема:
# cron мог не отработать вовсе, и тогда свежего вердикта просто нет.
PEER_STALE_SEC=900
# Все беды кластера строками «код<TAB>текст»: связь с пирами (.health), их и
# наши справки о себе (lib/health.sh), недостача профилей. Код стабилен между
# тактами — по нему дозор (watch_run) подтверждает беду вторым тактом.
_cluster_health_lines() {
    local now host name ok ts reason age
    now=$(date +%s)
    if [ -s "$PEERS_HEALTH_FILE" ]; then
        while IFS='|' read -r host name ok ts reason; do
            [ -n "$host" ] || continue
            [ "$host" = "$(node_host)" ] && continue          # мы сами
            # Пир удалён из реестра — старый вердикт не повод для тревоги.
            grep -q "|$host\$" "$CLUSTER_CONF" 2>/dev/null || continue
            [[ "$ts" =~ ^[0-9]+$ ]] || ts=0
            age=$(( now - ts ))
            if [ "$ok" != "1" ]; then
                printf '%s:down\t%s (%s) — %s\n' "$host" "${name:-$host}" "$host" "${reason:-недоступен}"
            elif [ "$age" -gt "$PEER_STALE_SEC" ]; then
                printf '%s:nosync\t%s (%s) — нет синхронизации %d мин\n' "$host" "${name:-$host}" "$host" "$((age / 60))"
            fi
        done < "$PEERS_HEALTH_FILE"
    fi
    declare -F health_lines >/dev/null 2>&1 && health_lines
    cluster_coverage_report | sed 's/^\([^ ]*\) /\1:cov\t&/'
}
cluster_health_report() { _cluster_health_lines | cut -f2-; }

# Кто из кластерных профилей не заведён у пира. Пир жив, синхронизация идёт, а
# профиля у него нет — снаружи это выглядит как «в подписке один сервер вместо
# всех», и заметить это раньше было нечем: расхождение молчит (P-130).
#
# Считаем по манифесту пира — он собирается из ЕГО users.db, то есть говорит о
# факте, а не о намерении (ростер говорит как раз о намерении и совпасть с
# фактом может не сразу). Свежесть манифеста уже проверена выше по .health,
# поэтому отставание в пару минут сюда не попадает.
cluster_coverage_report() {
    local want total f host miss
    want=$(cluster_users_all); [ -n "$want" ] || return 0
    total=$(printf '%s\n' "$want" | grep -c .)
    for f in "$PEERS_DIR"/*.manifest; do
        [ -f "$f" ] || continue
        host=$(basename "$f" .manifest)
        grep -q "|$host\$" "$CLUSTER_CONF" 2>/dev/null || continue
        # Пустой манифест — это «нода не отдала данные», а не «профилей нет»:
        # о недоступности уже сказал .health, второй раз шуметь не о чем.
        [ -s "$f" ] || continue
        miss=$(comm -23 <(printf '%s\n' "$want" | sort -u) \
                        <(cut -f1 "$f" | grep -v '^$' | sort -u) | grep -c .)
        [ "${miss:-0}" -gt 0 ] && printf '%s — нет %d из %d профилей\n' "$host" "$miss" "$total"
    done
    return 0
}

# Одна строка для шапки главного меню. Пусто = проблем нет.
cluster_health_banner() {
    local bad; bad=$(cluster_health_report | grep -c .) || true
    [ "${bad:-0}" -gt 0 ] || return 0
    printf '%s' "🔴 Неполадок в кластере: $bad — часть ключей может не работать у клиентов"
}

# Живой опрос статистики пиров — для интерактивных экранов, где видно онлайн/
# скорость/трафик по кластеру. Троттлинг: не чаще раза в LIVE_THROTTLE сек, чтобы
# не дёргать пиров на каждый перерисов. Тайм-аут короткий (живые пиры отвечают
# быстро; недоступные не вешают интерфейс надолго).
LIVE_THROTTLE=4
cluster_stats_live() {
    sub_enabled || return 0
    local now last fp="$PEERS_DIR/.live_ts"
    now=$(date +%s); last=$(cat "$fp" 2>/dev/null); [[ "$last" =~ ^[0-9]+$ ]] || last=0
    [ $((now - last)) -lt "${LIVE_THROTTLE:-4}" ] && return 0
    mkdir -p "$PEERS_DIR"; echo "$now" > "$fp"
    # Свою статистику здесь НЕ публикуем (P-46). Интерактивной сессии нужны ЧУЖИЕ
    # данные, а свои она писала за компанию — и в этом была беда: bash разбирает
    # lib/*.sh один раз при старте, поэтому открытое меню продолжает писать файл
    # кодом на момент запуска и раз в пару секунд затирает то, что публикуют
    # свежие кроны. После обновления это выглядит как «правка не работает».
    # Публикация и так идёт раз в минуту из cluster_online_sync.
    local host name data
    while IFS= read -r host; do
        [ -n "$host" ] || continue
        name=$(cluster_peer_name "$host")
        peer_pull "$host" "$name" stats 3
    done < <(cluster_peers)
}

# Токен для подключения ноды к этому кластеру. Одна и та же пара host|secret
# годится и для первой ноды, и для возврата исключённой: секрет общий, а host
# нужен только как seed-адрес.
cluster_join_token() {
    local secret; secret=$(cluster_secret)
    [ -n "$secret" ] || return 1
    printf '%s|%s' "$(node_host)" "$secret" | base64 -w0
}

# Инициализация кластера на первой ноде. Печатает join-токен для остальных.
cluster_init() {
    sub_enabled || { echo "Сначала настройте домен ноды."; return 1; }
    rm -f "$CLUSTER_KICK_FILE" 2>/dev/null || true
    cluster_secret >/dev/null
    cluster_add_peer "$(node_name)" "$(node_host)" force
    publish_peers_list
    publish_manifest
    cluster_join_token
    echo
}

# Подключение к существующему кластеру по join-токену.
cluster_join() {   # token
    local token="$1" decoded host secret
    decoded=$(printf '%s' "$token" | base64 -d 2>/dev/null) || { echo "❌ Битый токен"; return 1; }
    host="${decoded%%|*}"; secret="${decoded#*|}"
    if [ -z "$host" ] || [ -z "$secret" ] || [ "$host" = "$secret" ]; then
        echo "❌ Битый токен"; return 1
    fi
    sub_enabled || { echo "Сначала настройте домен ноды."; return 1; }
    # Новый join — это и есть выход из «исключённой»: маркер снимаем, свой host
    # возвращаем записью state=0 (общий список НЕ стираем: в нём могут быть
    # другие убранные ноды, и их gossip не должен воскресить), токен пишем
    # заново. cluster_add_peer ниже сам снимет запрет и опубликует его.
    rm -f "$CLUSTER_KICK_FILE" 2>/dev/null || true
    printf '%s' "$secret" > "$CLUSTER_SECRET_FILE"; chmod 600 "$CLUSTER_SECRET_FILE"
    setup_caddy "$(node_host)"          # перенастроить Caddy с новым секретом
    # Забрать tombstone'ы seed'а ДО записи своего state=0. Иначе его state=1
    # может оказаться свежее нашего (часы, позднее удаление), и join тут же
    # самоотзовётся. noself — слить чужие записи, но не отзывать себя раньше
    # времени; state=0 ниже пишется заведомо выше самого свежего ts.
    mkdir -p "$PEERS_DIR"
    peer_pull "$host" "$(cluster_peer_name "$host")" removed 6
    cluster_apply_removed noself
    cluster_add_peer "$(node_name)" "$(node_host)" force
    cluster_add_peer "seed" "$host" force
    publish_peers_list
    publish_manifest
    cluster_sync
    echo "✅ Подключено к $host."
    echo "   На seed-ноде один раз добавьте этот сервер: Подписка → Добавить пир → $(node_host)"
}

# Метки разделов данных для подробного лога синхронизации. Порядок = порядок опроса.
CLUSTER_SYNC_SECTIONS="manifest subtokens sublinks roster state erase pwreset ipforget nodeinfo freeplan freeplanoff ips expiry settings userlimits serveraccess netaccess netprofile netslots netproxy netproxydirect netorder subips abuse tgbind version protocols updatereq demos netday health"
_section_label() {
    case "$1" in
        manifest)   echo "ключи" ;;
        subtokens)  echo "токены подписки" ;;
        sublinks)   echo "параметры ссылок (устройства/Telegram)" ;;
        roster)     echo "реестр юзеров" ;;
        state)      echo "состояния (вкл/выкл/удал.)" ;;
        erase)      echo "забвение (стёртые)" ;;
        pwreset)    echo "сбросы ключей" ;;
        ipforget)   echo "просьбы забыть адреса" ;;
        nodeinfo)   echo "метка узла" ;;
        netday)     echo "сеть за сутки" ;;
        freeplan)   echo "бесплатный тариф (квоты)" ;;
        freeplanoff) echo "бесплатный тариф (выключен)" ;;
        serveraccess) echo "доступность серверов" ;;
        netaccess)  echo "сетевой профиль (разрешения)" ;;
        netprofile) echo "сетевой профиль (выбор)" ;;
        netslots)   echo "слоты серверов" ;;
        netproxy)   echo "свои прокси пользователей" ;;
        netproxydirect) echo "прямые прокси пользователей" ;;
        netorder)   echo "порядок серверов в профиле" ;;
        ips)        echo "IP-адреса" ;;
        expiry)     echo "сроки действия" ;;
        settings)   echo "настройки/лимиты" ;;
        userlimits) echo "устройства/жёсткая проверка" ;;
        subips)     echo "IP по ссылкам" ;;
        abuse)      echo "анти-абуз (балл/окно)" ;;
        tgbind)     echo "привязки Telegram" ;;
        version)    echo "версия менеджера" ;;
        protocols)  echo "состояние протоколов" ;;
        updatereq)  echo "просьба обновить менеджер" ;;
        demos)      echo "состояние демо-профилей" ;;
        *)          echo "$1" ;;
    esac
}

# Периодическая синхронизация: стянуть реестр (gossip) и манифесты пиров, затем
# пересобрать подписки. Недоступный пир пропускаем (отдаём остальные ключи).
# Первый аргумент «verbose» — подробный лог по каждой ноде и каждому действию,
# плюс жёсткая проверка: реальная доступность каждого пира и нашего HTTPS.
# Возвращает 0, если все пиры на связи (или их нет), иначе 1.
cluster_sync() {
    local V=""; [ "$1" = "verbose" ] && V=1
    CLUSTER_NET_CHANGED=0
    _vp() { [ -n "$V" ] && printf '%s\n' "$*"; }
    sub_enabled || { _vp "  ⚪ Подписка/кластер не настроены — синхронизировать нечего."; return 0; }
    if cluster_is_revoked; then
        _vp "  ⛔ Нода исключена из кластера: кластерный токен отозван."
        _vp "     Синхронизация не выполняется. Вернуться — только новым join-токеном."
        return 0
    fi
    mkdir -p "$PEERS_DIR"

    # Блокировка РФ — не про юзеров, и sub_refresh её сам не применит: после
    # обновления кода или смены RU_BLOCK конфиги движков догоняем здесь.
    rublock_sync

    _vp "  ── Синхронизация кластера ──────────────────────────────"
    _vp "  📤 Публикую наши данные (ключи, токены, лимиты, состояния, IP)..."
    publish_peers_list
    publish_manifest
    publish_subtokens
    publish_roster
    publish_cluster_state
    publish_cluster_erase
    publish_cluster_pwreset
    publish_cluster_ipforget
    publish_cluster_nodeinfo
    declare -F publish_cluster_freeplan >/dev/null 2>&1 && publish_cluster_freeplan
    publish_cluster_expiry
    publish_cluster_settings
    publish_cluster_userlimits
    publish_cluster_abuse
    # Состояние демо — здесь же, раз в минуту: TTL демо меряется минутами, и
    # шкала расхода у гостя не должна отставать на пятиминутную cluster_sync.
    # После publish_stats — в нём считается онлайн, который туда попадает.
    declare -F publish_cluster_demos >/dev/null 2>&1 && publish_cluster_demos
    publish_ips
    publish_subips
    publish_cluster_tgbind
    publish_cluster_version
    publish_cluster_protocols
    publish_cluster_serveraccess
    publish_cluster_netaccess
    publish_cluster_netprofile
    publish_cluster_netslots
    publish_cluster_netproxy
    publish_cluster_netproxydirect
    publish_cluster_netorder
    publish_cluster_updatereq
    publish_cluster_removed

    # Сначала tombstone'ы (и наш, и чужие), потом gossip. Порядок важен:
    # cluster_add_peer ниже не должен успеть вернуть host, который в этом же
    # прогоне приехал убранным, а вернувшаяся нода — не должна ждать ещё цикл.
    cluster_pull_removed
    cluster_apply_removed
    if cluster_is_revoked; then
        _vp "  ⛔ Эту ноду исключили из кластера — обмен остановлен, токен отозван."
        return 0
    fi

    # Жёсткая проверка НАШЕГО эндпоинта: без валидного HTTPS пиры физически не
    # смогут забрать наши данные — синхронизация будет односторонней.
    if [ -n "$V" ]; then
        printf '     Проверяю наш HTTPS-эндпоинт (%s)... ' "$(node_host)"
        if cluster_call "$(node_host)" "/cluster/userlimits" 6 >/dev/null 2>&1 || cert_ready "$(node_host)"; then
            echo "✅ данные доступны для пиров"
        else
            echo "❌ НЕ отдаётся!"
            _vp "     Пиры не смогут забрать наши изменения. Почините HTTPS (Диагностика → 8),"
            _vp "     иначе наши правки к ним не попадут."
        fi
    fi

    local host name got pn ph total=0 okp=0 badp=0 s reason
    while IFS= read -r host; do
        [ -n "$host" ] || continue
        total=$((total + 1))
        name=$(cluster_peer_name "$host")

        _vp ""
        _vp "  🔗 Нода «$name» ($host)"
        if [ -n "$V" ]; then printf '     Подключение... '; fi
        # Жёсткая проверка связи с пиром (DNS, затем TLS + секрет кластера).
        # Вердикт кладём на диск ВСЕГДА, не только в verbose: cron-прогон молчит,
        # и без этого недоступный пир ничем себя не выдавал.
        if ! reason=$(peer_probe "$host"); then
            [ -n "$V" ] && echo "❌ $reason"
            peer_health_set "$host" "$name" 0 "$reason"
            badp=$((badp + 1))
            continue
        fi
        peer_health_set "$host" "$name" 1 ""
        [ -n "$V" ] && echo "✅ подключено"

        # Реестр пиров (gossip), tombstone'ы нод и все разделы данных — одним
        # заходом, см. peer_pull.
        peer_pull "$host" "$name" "peers.list removed $CLUSTER_SYNC_SECTIONS"
        got=" $PEER_PULL_GOT "
        case "$got" in *" peers.list "*)
            while IFS='|' read -r pn ph; do
                [ -n "$ph" ] && cluster_add_peer "$pn" "$ph"
            done < "$PEERS_DIR/${name}.peers.list" ;;
        esac
        if [ -n "$V" ]; then
            for s in $CLUSTER_SYNC_SECTIONS; do
                case "$got" in
                    *" $s "*) printf '     ⬇ %s... получено (%s зап.)\n' "$(_section_label "$s")" "$(grep -c . "$PEERS_DIR/${name}.${s}")" ;;
                    *)        printf '     ⬇ %s... нет данных\n' "$(_section_label "$s")" ;;
                esac
            done
        fi
        [ -n "$V" ] && echo "     ✅ данные ноды «$name» получены"
        okp=$((okp + 1))
    done < <(cluster_peers)

    # Tombstone'ы — раньше всех слияний: убранная нода не должна успеть
    # подмешать свои ключи/лимиты в этот же прогон. Если нас исключили,
    # cluster_self_revoke уже стёр токен и реестр — дальше идти незачем.
    cluster_apply_removed
    if cluster_is_revoked; then
        _vp "  ⛔ Эту ноду исключили из кластера — обмен остановлен, токен отозван."
        return 0
    fi

    _vp ""
    _vp "  🔧 Применяю изменения локально..."
    # Забвение — первым: всё остальное ниже сливает данные с пиров, и стёртого
    # человека нельзя ни воскресить (roster/freeplan), ни привезти обратно.
    cluster_apply_erase      # стереть следы тех, кого забыли на другой ноде
    cluster_scrub_erased     # выкинуть их строки из зеркал до слияния
    cluster_apply_state      # точка правды: вкл/выкл/удаление с других нод
    cluster_apply_pwreset    # сброс ключей, начатый на другой ноде
    cluster_apply_ipforget   # просьба забыть адреса, поданная на другой ноде
    declare -F cluster_apply_freeplan >/dev/null 2>&1 && cluster_apply_freeplan   # окна/расход бесплатного тарифа
    cluster_apply_roster     # завести у себя кластерных юзеров, которых нет
    cluster_apply_expiry     # подтянуть единый срок действия по кластеру
    cluster_apply_settings   # подтянуть общее оформление подписки
    cluster_apply_userlimits # подтянуть персональные лимиты устройств
    cluster_apply_sublinks   # параметры ссылок: devices/tg_id/kind
    cluster_apply_netaccess  # разрешения админа по серверам/протоколам
    cluster_apply_netprofile # выбор клиента
    cluster_apply_netslots   # число слотов серверов
    cluster_apply_netproxy   # свои прокси пользователей
    cluster_apply_netproxydirect # прямые прокси
    cluster_apply_netorder   # порядок серверов
    net_enforce_all_slots    # уложить выбор в доступные слоты
    [ "${CLUSTER_NET_CHANGED:-0}" = 1 ] && { declare -F proto_sync_users >/dev/null && proto_sync_users >/dev/null 2>&1 || true; }
    abuse_apply              # подтянуть состояние анти-абуза (балл/окно авто-HC)
    cluster_apply_tgbind     # слить привязки Telegram↔пользователь (LWW по tg_id)
    regen_subscriptions
    cluster_online_sync      # заодно обновим онлайн и применим лимит устройств
    write_authlimits         # обновить снимок для жёсткой проверки
    # ПОСЛЕДНИМ: обновление подменяет файлы менеджера под уже работающим
    # процессом. Всё, что должно примениться на текущем коде, к этому моменту
    # применено; запуск асинхронный, синхронизацию он не ждёт.
    cluster_apply_updatereq  # просьба соседей обновить менеджер
    _vp "  ✅ Локально применено."

    if [ -n "$V" ]; then
        _vp ""
        if [ "$total" -eq 0 ]; then
            _vp "  ── Итог: пиров нет (одиночная нода). ──"
        else
            _vp "  ── Итог: пиров на связи $okp из $total$([ "$badp" -gt 0 ] && echo ", недоступны: $badp") ──"
            _vp "  ℹ️  Мы забрали данные с доступных пиров. НАШИ изменения появятся на"
            _vp "     каждом пире, когда он выполнит свою синхронизацию (авто ~1 мин по"
            _vp "     online-sync, полная ~5 мин, или по кнопке «Синхронизировать» у него)."
        fi
    fi
    [ "$badp" -gt 0 ] && return 1 || return 0
}

# ---- Кластерные пользователи (живут на ВСЕХ нодах) ----
# Подход pull: нода-владелец помечает юзера в roster и публикует его; остальные
# ноды на своём cluster_sync видят это и заводят юзера ЛОКАЛЬНО (свой пароль).
# Авто-заведённые в свой roster НЕ добавляются — источник истины один (владелец),
# чтобы удаление у владельца не приводило к бесконечному пересозданию.
roster_add()    { mkdir -p "$DATA_DIR"; touch "$CLUSTER_USERS_FILE"; grep -qxF "$1" "$CLUSTER_USERS_FILE" 2>/dev/null || echo "$1" >> "$CLUSTER_USERS_FILE"; }
roster_has()    { grep -qxF "$1" "$CLUSTER_USERS_FILE" 2>/dev/null; }
roster_remove() {
    [ -f "$CLUSTER_USERS_FILE" ] || return 0
    grep -vxF "$1" "$CLUSTER_USERS_FILE" > "${CLUSTER_USERS_FILE}.t" 2>/dev/null || true
    mv "${CLUSTER_USERS_FILE}.t" "$CLUSTER_USERS_FILE" 2>/dev/null || true
}

# ---- ТОЧКА ПРАВДЫ: жизненный цикл кластерного юзера (active/disabled/deleted) ----
# Нода, на которой произошло действие, бампает ts=now и публикует. Остальные на
# своём sync применяют у себя запись с наибольшим ts (last-write-wins). Так
# отключение/удаление/включение распространяются по кластеру, а deleted-tombstone
# не даёт манифесту/roster пира воскресить юзера обратно.
cstate_get()    { awk -F'|' -v u="$1" '($1 "")==(u ""){print $2; exit}' "$CLUSTER_STATE_FILE" 2>/dev/null; }
cstate_get_ts() { local t; t=$(awk -F'|' -v u="$1" '($1 "")==(u ""){print $3; exit}' "$CLUSTER_STATE_FILE" 2>/dev/null); [[ "$t" =~ ^[0-9]+$ ]] && echo "$t" || echo 0; }
cstate_set() {   # user state [ts]
    local u="$1" s="$2" ts="${3:-$(date +%s)}"
    mkdir -p "$DATA_DIR"; touch "$CLUSTER_STATE_FILE"
    sed -i "/^${u}|/d" "$CLUSTER_STATE_FILE" 2>/dev/null
    printf '%s|%s|%s\n' "$u" "$s" "$ts" >> "$CLUSTER_STATE_FILE"
}

# Зафиксировать новое состояние юзера ЛОКАЛЬНЫМ действием и тут же опубликовать.
# Только для кластерных юзеров — локальные (одна нода) не распространяем.
# Для delete вызывать ДО снятия метки (membership проверяется по roster).
cstate_mark() {   # user state
    sub_enabled || return 0
    is_cluster_user "$1" || return 0
    cstate_set "$1" "$2"
    publish_cluster_state
}

publish_cluster_state() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"; touch "$CLUSTER_STATE_FILE"
    cp -f "$CLUSTER_STATE_FILE" "$WEBROOT/cluster/state" 2>/dev/null || : > "$WEBROOT/cluster/state"
    chmod 640 "$WEBROOT/cluster/state" 2>/dev/null || true
    secure_web_files
}

# ---- СБРОС КЛЮЧЕЙ ПО КЛАСТЕРУ (ротация пароля на ВСЕХ нодах) ----
# Пароль одного и того же юзера на каждой ноде СВОЙ (см. cluster_apply_state:
# нода заводит юзера локально со своим pwgen), а подписка склеивает ключи всех
# нод. Значит локальный change_user_password гасит только «свою треть» утёкшего.
# Поэтому нода, где нажали «Сбросить ссылку», пишет «user|ts» и публикует, а
# остальные на своём sync видят ts новее применённого и крутят пароль у себя.
# LWW, как и cstate: применённый ts запоминаем — обратной волны не будет.
pwreset_get_ts() { local t; t=$(awk -F'|' -v u="$1" '($1 "")==(u ""){print $2; exit}' "$PWRESET_FILE" 2>/dev/null); [[ "$t" =~ ^[0-9]+$ ]] && echo "$t" || echo 0; }
pwreset_set() {   # user ts
    mkdir -p "$DATA_DIR"; touch "$PWRESET_FILE"
    sed -i "/^${1}|/d" "$PWRESET_FILE" 2>/dev/null
    printf '%s|%s\n' "$1" "$2" >> "$PWRESET_FILE"
}

# Объявить сброс: у нас пароль уже прокручен (reset_subscription), пиры узнают на sync.
pwreset_mark() {   # user
    sub_enabled || return 0
    pwreset_set "$1" "$(date +%s)"
    publish_cluster_pwreset
}

publish_cluster_pwreset() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"; touch "$PWRESET_FILE"
    cp -f "$PWRESET_FILE" "$WEBROOT/cluster/pwreset" 2>/dev/null || : > "$WEBROOT/cluster/pwreset"
    chmod 640 "$WEBROOT/cluster/pwreset" 2>/dev/null || true
    secure_web_files
}

cluster_apply_pwreset() {
    sub_enabled || return 0
    local merged u t changed=0
    merged=$(
        { [ -f "$PWRESET_FILE" ] && cat "$PWRESET_FILE"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.pwreset 2>/dev/null; } \
        | awk -F'|' 'NF>=2 && $1!="" { if (($2+0) > (ts[$1]+0)) ts[$1]=$2 }
                     END { for (u in ts) printf "%s|%s\n", u, ts[u] }'
    )
    [ -n "$merged" ] || return 0
    while IFS='|' read -r u t; do
        [[ "$u" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
        [ "${t:-0}" -gt "$(pwreset_get_ts "$u")" ] 2>/dev/null || continue
        # Юзера у нас нет (ещё не завели/уже удалён) — только запоминаем ts,
        # иначе после появления юзера сброс сработал бы задним числом.
        if db_user_exists "$u" || is_user_disabled "$u"; then
            change_user_password "$u" >/dev/null 2>&1   # каскад по протоколам + кик + sub_refresh
            changed=1
        fi
        pwreset_set "$u" "$t"
    done <<< "$merged"
    [ "$changed" = 1 ] && publish_cluster_pwreset
    return 0
}

# ---- «ЗАБЫТЬ АДРЕСА» ПО КЛАСТЕРУ ----
# Кнопка «забыть адреса» в кабинете чистила только ту ноду, что ответила на
# запрос. Копии у соседей (peers/*.ips) жили свой срок и возвращались обратно
# ближайшей синхронизацией — человек нажимал «удалить», получал «удалено N» и
# данные оставались. Обещание экрана «Мои данные» не выполнялось.
#
# Поэтому нода, где нажали, пишет «user|ts» и публикует; остальные на своём sync
# видят ts новее применённого и зовут ips_forget у себя. LWW и порядок — ровно
# как у pwreset и забвения. Границу «что можно удалять» каждая нода применяет
# свою (ips_forget режет только старше суток) — решение о лимитах остаётся у
# той ноды, на которой лимит и считается.
ipforget_get_ts() { local t; t=$(awk -F'|' -v u="$1" '($1 "")==(u ""){print $2; exit}' "$IPFORGET_FILE" 2>/dev/null); [[ "$t" =~ ^[0-9]+$ ]] && echo "$t" || echo 0; }
ipforget_set() {   # user ts
    mkdir -p "$DATA_DIR"; touch "$IPFORGET_FILE"
    sed -i "/^${1}|/d" "$IPFORGET_FILE" 2>/dev/null
    printf '%s|%s\n' "$1" "$2" >> "$IPFORGET_FILE"
}

# Объявить просьбу: у нас адреса уже вычищены (ips_forget), пиры узнают на sync.
ipforget_mark() {   # user
    sub_enabled || return 0
    ipforget_set "$1" "$(date +%s)"
    publish_cluster_ipforget
}

publish_cluster_ipforget() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"; touch "$IPFORGET_FILE"
    cp -f "$IPFORGET_FILE" "$WEBROOT/cluster/ipforget" 2>/dev/null || : > "$WEBROOT/cluster/ipforget"
    secure_web_files
}

cluster_apply_ipforget() {
    sub_enabled || return 0
    declare -F ips_forget >/dev/null 2>&1 || return 0
    local merged u t changed=0
    merged=$(
        { [ -f "$IPFORGET_FILE" ] && cat "$IPFORGET_FILE"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.ipforget 2>/dev/null; } \
        | awk -F'|' 'NF>=2 && $1!="" { if (($2+0) > (ts[$1]+0)) ts[$1]=$2 }
                     END { for (u in ts) printf "%s|%s\n", u, ts[u] }'
    )
    [ -n "$merged" ] || return 0
    while IFS='|' read -r u t; do
        [[ "$u" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
        [ "${t:-0}" -gt "$(ipforget_get_ts "$u")" ] 2>/dev/null || continue
        # Юзера у нас нет — только запоминаем ts: иначе просьба сработала бы
        # задним числом, когда профиль появится (как у pwreset).
        if db_user_exists "$u" || is_user_disabled "$u"; then
            ips_forget "$u" >/dev/null 2>&1
            declare -F apps_forget >/dev/null 2>&1 && apps_forget "$u" >/dev/null 2>&1
            publish_ips >/dev/null 2>&1 || true
            publish_subips >/dev/null 2>&1 || true
            changed=1
        fi
        ipforget_set "$u" "$t"
    done <<< "$merged"
    [ "$changed" = 1 ] && publish_cluster_ipforget
    return 0
}

# ---- МЕТКА УЗЛА ДЛЯ СОСЕДЕЙ ----
# NODE_LABEL намеренно НЕ входит в SETTING_KEYS: настройки там общекластерные с
# last-write-wins, и метка «🇫🇮 Фин-2» уехала бы на все ноды сразу. Но соседям
# её знать надо — иначе человек в кабинете видит вместо узлов доменные имена
# (часть P-06: паспорта ноды у нас нет). Публикуем отдельной строкой: каждая
# нода объявляет СВОЮ метку, слияния и конфликтов тут нет по устройству.
# Факты ноды о себе, `КЛЮЧ=значение`. Single-writer: каждая нода утверждает
# только про себя, LWW-слияния здесь нет (в отличие от settings) — поэтому сюда
# и можно класть свойства, которые сосед перезаписывать не должен.
#
# WEBAPI — включён ли на нас Web API. Нужен не нам, а тем, кто собирается нас о
# чём-то ПОПРОСИТЬ: единственная оставшаяся межнодовая ручка (выдача демо на
# нашей ноде) без демона не сработает, и знать это заранее дешевле, чем узнать
# по таймауту в горячем пути, где ждёт гость. См. demo_pick_node и P-133.
publish_cluster_nodeinfo() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"
    local api=0
    declare -F webapi_enabled >/dev/null 2>&1 && webapi_enabled && api=1
    # IPSALT — месяц соли наших хэшей адресов: по нему сосед решает, сравнимы
    # ли наши адреса с его (_peer_ips_trusted, P-176).
    { printf 'LABEL=%s\n' "$(node_label)"
      printf 'WEBAPI=%s\n' "$api"
      [ -s "$IP_SALT_FILE" ] && printf 'IPSALT=%s\n' "$(awk '{print $1; exit}' "$IP_SALT_FILE")"
    } > "$WEBROOT/cluster/nodeinfo" 2>/dev/null || true
    secure_web_files
}

# Факт о пире из его же nodeinfo. Ключа нет (старая нода или раздел не доехал) —
# печатаем пустую строку, а не «0»: «не знаю» и «выключено» решаются по-разному.
cluster_peer_nodeinfo() {   # host ключ -> значение
    local name; name=$(cluster_peer_name "$1")
    awk -F'=' -v k="$2" '$1==k{sub(/^[^=]*=/,""); print; exit}' \
        "$PEERS_DIR/${name}.nodeinfo" 2>/dev/null
}

# ---- ПРАВО НА ЗАБВЕНИЕ ПО КЛАСТЕРУ ----
# erase_user стирает следы только у себя: файлы данных у каждой ноды свои, а
# активного CRUD между нодами в кластере нет. Раньше это значило «выполните ту
# же команду руками на каждой ноде», и до конца её не доводил никто: профиль
# исчезал, а freeplan/expiry/ips оставались жить у соседей — и возвращались
# обратно первой же синхронизацией (P-109).
# Поэтому нода, где человек попросил его забыть, пишет «user|ts» и публикует;
# остальные на своём sync видят ts новее применённого и стирают следы у себя.
# LWW и порядок ровно как у pwreset.
erase_get_ts() { local t; t=$(awk -F'|' -v u="$1" '($1 "")==(u ""){print $2; exit}' "$ERASE_FILE" 2>/dev/null); [[ "$t" =~ ^[0-9]+$ ]] && echo "$t" || echo 0; }
erase_set() {   # user ts
    mkdir -p "$DATA_DIR"; touch "$ERASE_FILE"
    sed -i "/^${1}|/d" "$ERASE_FILE" 2>/dev/null
    printf '%s|%s\n' "$1" "$2" >> "$ERASE_FILE"
}

# Объявить забвение: у нас следы уже стёрты (erase_user), пиры узнают на sync.
erase_mark() {   # user
    sub_enabled || return 0
    erase_set "$1" "$(date +%s)"
    publish_cluster_erase
}

publish_cluster_erase() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"; touch "$ERASE_FILE"
    cp -f "$ERASE_FILE" "$WEBROOT/cluster/erase" 2>/dev/null || : > "$WEBROOT/cluster/erase"
    chmod 640 "$WEBROOT/cluster/erase" 2>/dev/null || true
    secure_web_files
}

cluster_apply_erase() {
    sub_enabled || return 0
    declare -F erase_user >/dev/null || return 0
    local merged u t changed=0
    merged=$(
        { [ -f "$ERASE_FILE" ] && cat "$ERASE_FILE"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.erase 2>/dev/null; } \
        | awk -F'|' 'NF>=2 && $1!="" { if (($2+0) > (ts[$1]+0)) ts[$1]=$2 }
                     END { for (u in ts) printf "%s|%s\n", u, ts[u] }'
    )
    [ -n "$merged" ] || return 0
    while IFS='|' read -r u t; do
        [[ "$u" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
        [ "${t:-0}" -gt "$(erase_get_ts "$u")" ] 2>/dev/null || continue
        # nomark: пришедший ts запоминаем как есть. Свежий ts здесь означал бы
        # обратную волну — сосед принял бы наше «забвение» за новое событие.
        erase_user "$u" nomark >/dev/null 2>&1
        erase_set "$u" "$t"
        changed=1
    done <<< "$merged"
    [ "$changed" = 1 ] && publish_cluster_erase
    return 0
}

# Вычистить из зеркал пиров строки про уже стёртых людей — ДО того, как их
# сольют apply-функции. Одного разового erase_user мало: пир, ещё не применивший
# забвение, продолжает публиковать свои строки, а cluster_apply_freeplan и
# соседи сливают LWW, не спрашивая, жив ли человек. Без этого фильтра стёртый
# freeplan возвращается на каждой синхронизации — и так до бесконечности, потому
# что мы публикуем его обратно.
# Файлы .state и .tgbind не трогаем: там метки удаления и свои tombstone'ы,
# без них профиль и привязка воскреснут (см. erase_user).
cluster_scrub_erased() {
    [ -d "$PEERS_DIR" ] && [ -s "$ERASE_FILE" ] || return 0
    declare -F erase_from_file >/dev/null || return 0
    local -a users=()
    local u t f
    while IFS='|' read -r u t; do
        [[ "$u" =~ ^[a-zA-Z0-9_-]+$ ]] && users+=("$u")
    done < "$ERASE_FILE"
    [ ${#users[@]} -gt 0 ] || return 0
    for f in "$PEERS_DIR"/*; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in *.state | *.tgbind | *.erase) continue ;; esac
        erase_from_file "$f" "${users[@]}" >/dev/null
    done
}

# --- Обмен версиями между нодами ---
# Каждая нода публикует свою версию менеджера; пиры тянут её в кэш (см.
# CLUSTER_SYNC_SECTIONS). Так на любой ноде видно, какая версия где стоит, и
# сразу понятно, кого пора обновлять. Формат — «ver|ts» (одна строка).
publish_cluster_version() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"
    printf '%s|%s\n' "${MANAGER_VERSION:-unknown}" "$(date +%s)" > "$WEBROOT/cluster/version" 2>/dev/null
    chmod 640 "$WEBROOT/cluster/version" 2>/dev/null || true
    secure_web_files
}

# Версия менеджера конкретного пира из кэша (пусто, если ещё не синкались).
peer_version() {   # peer-name
    [ -n "$1" ] || return 1
    cut -d'|' -f1 "$PEERS_DIR/${1}.version" 2>/dev/null | head -1
}

# --- Обмен СОСТОЯНИЕМ ПРОТОКОЛОВ между нодами ---
# Нода публикует снимок своих протоколов (proto_state_lines: «proto|enabled|up|
# port|l4»), пиры тянут его в кэш вместе с остальными разделами. Так с любой
# ноды видно, что где включено и что реально слушает — не заходя на каждый VPS.
# Свежесть берём из mtime кэша: отдельный ts не нужен, файл переписывается на
# каждом sync, а протухший mtime сам по себе значит «пир давно не отвечает».
publish_cluster_protocols() {
    sub_enabled || return 0
    declare -F proto_state_lines >/dev/null 2>&1 || return 0
    mkdir -p "$WEBROOT/cluster"
    local tmp="$WEBROOT/cluster/protocols.tmp.$BASHPID"
    proto_state_lines > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
    mv "$tmp" "$WEBROOT/cluster/protocols"
    chmod 640 "$WEBROOT/cluster/protocols" 2>/dev/null || true
    secure_web_files
}

# Строки состояния протоколов конкретного пира из кэша (пусто — ещё не синкались
# или у пира старая версия менеджера без этого раздела).
peer_protocols() {   # peer-name
    [ -n "$1" ] || return 1
    cat "$PEERS_DIR/${1}.protocols" 2>/dev/null
}

# Сводка по всему кластеру: «нода|proto|enabled|up|port|l4|возраст_данных_сек».
# Для своей ноды возраст 0 (данные снимаются прямо сейчас). Пир без кэша
# пропускается — про него сказать нечего.
cluster_protocols() {
    local self name host line age now f
    self=$(node_host); now=$(date +%s)
    if declare -F proto_state_lines >/dev/null 2>&1; then
        while IFS= read -r line; do
            [ -n "$line" ] && printf '%s|%s|0\n' "$(node_name)" "$line"
        done < <(proto_state_lines)
    fi
    while IFS='|' read -r name host; do
        [ -n "$host" ] && [ "$host" != "$self" ] || continue
        [ -z "$name" ] && name="$host"
        f="$PEERS_DIR/${name}.protocols"
        [ -f "$f" ] || continue
        age=$(( now - $(stat -c %Y "$f" 2>/dev/null || echo "$now") ))
        while IFS= read -r line; do
            [ -n "$line" ] && printf '%s|%s|%s\n' "$name" "$line" "$age"
        done < "$f"
    done < "$CLUSTER_CONF" 2>/dev/null
}

# Состояние ОДНОГО протокола на ОДНОЙ ноде: «enabled|up|port|l4|возраст».
# Пусто — про эту пару данных нет (пир не синкался или протокола он не знает).
cluster_proto_state() {   # node-name proto
    cluster_protocols | awk -F'|' -v n="$1" -v p="$2" \
        '$1==n && $2==p { printf "%s|%s|%s|%s|%s\n", $3, $4, $5, $6, $7; exit }'
}

# Тихое локальное удаление (без печати/сообщений) — для применения tombstone.
cluster_delete_local() {   # user
    local user="$1" _t
    valid_name "$user" || return 0   # имя идёт в адрес sed по боевым базам (P-139)
    if [ -f "$SUBTOKENS_DB" ]; then
        _t=$(awk -F: -v u="$user" '($1 "")==(u ""){print $2; exit}' "$SUBTOKENS_DB" 2>/dev/null)
        [ -n "$_t" ] && rm -f "$WEBROOT/sub/$_t" 2>/dev/null
        sub_token_remove "$user"
    fi
    db_remove_user "$user"
    sed -i "/^${user}|/d" "$DISABLED_FILE" "$STATS_FILE" "$IPS_FILE" "$EXPIRY_FILE" "$SPEED_FILE" "$USERLIMITS_FILE" "$USERLIMITS_TS_FILE" 2>/dev/null
    roster_remove "$user"
    declare -F remove_user_abuse >/dev/null && remove_user_abuse "$user"
    hy_kick_user "$user" &>/dev/null
}

# Применяет состояния с других нод: для каждого юзера берём запись с наибольшим
# ts; если она новее локальной — применяем у себя (создать/включить, отключить,
# удалить) и фиксируем тот же ts (чтобы не зациклить). Лёгкие raw-операции (без
# per-user sub_refresh) — финальная пересборка делается один раз в конце.
cluster_apply_state() {
    sub_enabled || return 0
    local merged
    merged=$(
        { [ -f "$CLUSTER_STATE_FILE" ] && cat "$CLUSTER_STATE_FILE"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.state 2>/dev/null; } \
        | awk -F'|' 'NF>=3 && $1!="" { if (($3+0) > (ts[$1]+0)) { ts[$1]=$3; s[$1]=$2 } }
                     END { for (u in ts) printf "%s|%s|%s\n", u, s[u], ts[u] }'
    )
    [ -n "$merged" ] || return 0
    local u s t localts pw changed=0
    while IFS='|' read -r u s t; do
        [ -n "$u" ] || continue
        [[ "$u" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
        localts=$(cstate_get_ts "$u")
        [ "${t:-0}" -gt "${localts:-0}" ] 2>/dev/null || continue
        case "$s" in
            active)
                if is_user_disabled "$u"; then
                    # Пароль пустой — заводим новый, но НЕ вычёркиваем из
                    # отключённых вслепую: раньше sed срабатывал и тогда, когда
                    # db_add_user был пропущен, и юзер исчезал разом из базы и
                    # из disabled.dat (P-130).
                    pw=$(get_disabled_password "$u"); [ -n "$pw" ] || pw=$(pwgen -s 64 1)
                    db_add_user "$u" "$pw"
                    db_user_exists "$u" && sed -i "/^${u}|/d" "$DISABLED_FILE" 2>/dev/null
                elif ! db_user_exists "$u"; then
                    db_add_user "$u" "$(pwgen -s 64 1)"
                fi
                roster_add "$u"          # это объявленный кластерный юзер
                ;;
            disabled)
                if db_user_exists "$u"; then
                    pw=$(get_user_password "$u")
                    grep -q "^${u}|" "$DISABLED_FILE" 2>/dev/null || echo "${u}|${pw}" >> "$DISABLED_FILE"
                    db_remove_user "$u"
                    hy_kick_user "$u" &>/dev/null
                fi
                ;;
            deleted)
                cluster_delete_local "$u"
                ;;
        esac
        cstate_set "$u" "$s" "$t"
        changed=1
    done <<< "$merged"
    if [ "$changed" = 1 ]; then
        secure_auth_files
        sub_refresh
        publish_cluster_state
    fi
}

publish_roster() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"; touch "$CLUSTER_USERS_FILE"
    cp -f "$CLUSTER_USERS_FILE" "$WEBROOT/cluster/roster" 2>/dev/null || : > "$WEBROOT/cluster/roster"
    secure_web_files
}

# Заводит локально кластерных юзеров, объявленных пирами, которых тут ещё нет.
cluster_apply_roster() {
    sub_enabled || return 0
    local want u f pw created=0
    want=$(for f in "$PEERS_DIR"/*.roster; do [ -f "$f" ] && cat "$f"; done 2>/dev/null)
    want=$(printf '%s\n' "$want" | grep -v '^$' | sort -u)
    [ -n "$want" ] || return 0
    while IFS= read -r u; do
        [ -n "$u" ] || continue
        [[ "$u" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
        # Точка правды важнее roster: удалённого/отключённого по кластеру НЕ
        # пересоздаём, даже если он ещё «висит» в roster-кэше пира.
        case "$(cstate_get "$u")" in deleted|disabled) continue ;; esac
        db_user_exists "$u" && continue
        # Кластер считает юзера активным, а у нас он в отключённых — это не
        # состояние, а РАССОГЛАСОВАНИЕ, и само оно не рассасывается: раньше тут
        # стояло «is_user_disabled && continue», а cluster_apply_state работает
        # только на НОВОМ ts, которого больше не будет. Профиль оставался живым
        # на одной ноде, и клиент видел в подписке один сервер вместо всех
        # (P-130). Типовой путь сюда — истёк срок (сосед отключил у себя, это
        # локальное решение), потом человек купил тариф на другой ноде.
        if is_user_disabled "$u"; then
            [ "$(cstate_get "$u")" = active ] || continue
            # Срок спрашиваем ТЕМИ ЖЕ функциями и в том же порядке, что
            # check_expired_users (lib/expiry.sh): вторая копия политики срока
            # разъедется с первой, и мы получим качели «эта ветка включает —
            # sweep отключает» на каждой синхронизации.
            if ! { declare -F freeplan_has >/dev/null && freeplan_has "$u"; }; then
                expiry_is_over "$(get_user_expiry "$u")" && continue
            fi
            pw=$(get_disabled_password "$u"); [ -n "$pw" ] || pw=$(pwgen -s 64 1)
            db_add_user "$u" "$pw"
            # Из отключённых вычёркиваем только по факту записи в базу: иначе
            # юзер пропадает разом и оттуда, и отсюда.
            db_user_exists "$u" || continue
            sed -i "/^${u}|/d" "$DISABLED_FILE" 2>/dev/null
            created=1
            continue
        fi
        db_add_user "$u" "$(pwgen -s 64 1)"
        created=1
    done <<< "$want"
    [ "$created" = 1 ] && sub_refresh
}

# Пометить юзера кластерным и разослать (peers заведут у себя на своём sync).
# nosync — не ходить по пирам ЗА данными: публикация локальная и мгновенная, а
# полный обход занимает секунды, которых нет в ответе клиенту (провижининг из
# API/бота). Но соседей мы всё равно будим крючком: без него они узнают о
# покупке только на своём кроне, и человек до пяти минут видит в подписке одну
# ноду вместо всех. Крючок ничего не ждёт и ничего не гарантирует — данные
# сосед забирает сам, крон остаётся страховкой.
cluster_share_user() {   # user [nosync]
    sub_enabled || return 0
    roster_add "$1"
    cstate_set "$1" active            # точка правды: юзер активен по кластеру
    publish_roster
    publish_cluster_state
    [ "${2:-}" = nosync ] && { cluster_nudge_peers; return 0; }
    cluster_sync
}

# ЕДИНАЯ точка синхронизации для всего менеджера. Любая кнопка «Получить
# синхронизацию (локально)» и любой авто-сайенк после правок идут ЧЕРЕЗ неё.
# Публикует наши данные, тянет данные со всех пиров, применяет локально — с
# подробным логом по каждой ноде (см. cluster_sync verbose). Возвращает код
# cluster_sync (0 — все пиры на связи/пиров нет, 1 — есть недоступные).
cluster_sync_now() {
    echo ""
    if ! sub_enabled; then
        echo "  ⚪ Подписка / Кластер не настроены (Настройки → 5 → пункт 1)."
        return 0
    fi
    cluster_sync verbose
}

# Предложить синхронизацию после изменения. Режим (node.conf SYNC_MODE):
#   ask  — спрашивать каждый раз (по умолчанию)
#   auto — синхронизировать сразу, без вопроса
#   cron — ничего не делать (разнесётся по расписанию)
# Во всех режимах, когда синхронизируем, зовём ЕДИНУЮ cluster_sync_now.
offer_sync() {
    sub_enabled || return 0
    [ -n "$(cluster_peers 2>/dev/null)" ] || return 0   # одиночная нода — нечего синхронизировать
    local mode; mode=$(node_get SYNC_MODE); [ -z "$mode" ] && mode=ask
    case "$mode" in
        auto)
            cluster_sync_now ;;
        cron) : ;;   # тихо, разнесётся по расписанию (каждые 5 мин)
        *)
            local a; ask a "  🌐 Синхронизировать со всеми нодами сейчас? (y)es/(N)o, default — by schedule: "
            if is_yes "$a"; then
                cluster_sync_now
            fi ;;
    esac
}

# ---- Синхронизация ОФОРМЛЕНИЯ подписки (общее для кластера) ----
# Название профиля, шаблон подписи, интервал обновления — одинаковые на всех
# нодах. Значения в base64 (могут содержать пробелы/спецсимволы), last-write-wins.

# Стягивает ТОЛЬКО раздел общих настроек с каждого пира в кэш (лёгкий аналог
# полной синхронизации). Нужен ПЕРЕД ручной правкой общей настройки: тогда
# _setting_max_seen_ts видит актуальный максимум ts по всему кластеру, и ts
# правки (max+1) гарантированно его превысит — LWW не откатит её устаревшим,
# но большим по ts значением пира (частая причина «шаблон не сохраняется» при
# расхождении часов между нодами).
cluster_pull_settings() {
    sub_enabled || return 0
    mkdir -p "$PEERS_DIR"
    local host name data
    while IFS= read -r host; do
        [ -n "$host" ] || continue
        name=$(cluster_peer_name "$host")
        peer_pull "$host" "$name" settings 5
    done < <(cluster_peers)
}

publish_cluster_settings() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"
    local tmp="$WEBROOT/cluster/settings.tmp.$BASHPID" k v ts
    : > "$tmp"
    for k in $SETTING_KEYS; do
        v=$(node_get "$k"); ts=$(setting_ts "$k")
        printf '%s|%s|%s\n' "$k" "$(printf '%s' "$v" | base64 -w0)" "$ts" >> "$tmp"
    done
    mv "$tmp" "$WEBROOT/cluster/settings"
    secure_web_files
}

cluster_apply_settings() {
    sub_enabled || return 0
    local merged
    merged=$(
        { [ -f "$WEBROOT/cluster/settings" ] && cat "$WEBROOT/cluster/settings"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.settings 2>/dev/null; } \
        | awk -F'|' 'NF>=3 && $1!="" { if (($3+0) > (ts[$1]+0)) { ts[$1]=$3; v[$1]=$2 } }
                     END { for (k in ts) printf "%s|%s|%s\n", k, v[k], ts[k] }'
    )
    [ -n "$merged" ] || return 0
    local k b t localts changed=0
    while IFS='|' read -r k b t; do
        [ -n "$k" ] || continue
        localts=$(setting_ts "$k")
        [ "${t:-0}" -gt "${localts:-0}" ] 2>/dev/null || continue
        setting_set "$k" "$(printf '%s' "$b" | base64 -d 2>/dev/null)" "$t"
        changed=1
    done <<< "$merged"
    if [ "$changed" = 1 ]; then
        setup_caddy >/dev/null 2>&1   # обновить заголовки (title/interval)
        sub_refresh                   # обновить подписи ключей (template)
        publish_cluster_settings
    fi
}

# ---- Синхронизация СРОКА ДЕЙСТВИЯ кластерных юзеров ----
# Все «кластерные» юзеры (объявлены в roster локально или у пиров).
cluster_users_all() {
    { [ -f "$CLUSTER_USERS_FILE" ] && cat "$CLUSTER_USERS_FILE"
      [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.roster 2>/dev/null; } \
      | grep -v '^$' | sort -u
}
is_cluster_user() { cluster_users_all | grep -qxF "$1" 2>/dev/null; }

# Публикует сроки кластерных юзеров: «user|date|ts». Разделитель «|» (не пробел),
# иначе пустая дата (срок снят) схлопывалась бы при разборе через IFS-таб.
publish_cluster_expiry() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"
    local tmp="$WEBROOT/cluster/expiry.tmp.$BASHPID" u d t
    : > "$tmp"
    while IFS= read -r u; do
        [ -n "$u" ] || continue
        d=$(get_user_expiry "$u"); t=$(expiry_get_ts "$u")
        printf '%s|%s|%s\n' "$u" "$d" "$t" >> "$tmp"
    done < <(cluster_users_all)
    mv "$tmp" "$WEBROOT/cluster/expiry"
    secure_web_files
}

# Применяет сроки с других нод: для каждого юзера берём запись с наибольшим ts;
# если она новее локальной — применяем (с тем же ts, чтобы не зациклить).
# Так изменение срока на любой ноде влияет на всю подписку (последнее изменение
# выигрывает).
cluster_apply_expiry() {
    sub_enabled || return 0
    local merged
    merged=$(
        { [ -f "$WEBROOT/cluster/expiry" ] && cat "$WEBROOT/cluster/expiry"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.expiry 2>/dev/null; } \
        | awk -F'|' 'NF>=3 && $1!="" { if (($3+0) >= (ts[$1]+0)) { ts[$1]=$3; d[$1]=$2 } }
                      END { for (u in ts) printf "%s|%s|%s\n", u, d[u], ts[u] }'
    )
    [ -n "$merged" ] || return 0
    local u d t localts changed=0
    while IFS='|' read -r u d t; do
        [ -n "$u" ] || continue
        localts=$(expiry_get_ts "$u")
        [ "${t:-0}" -gt "${localts:-0}" ] 2>/dev/null || continue
        if [ -n "$d" ]; then set_user_expiry "$u" "$d" "$t"; else remove_user_expiry "$u" "$t"; fi
        changed=1
    done <<< "$merged"
    if [ "$changed" = 1 ]; then
        check_expired_users >/dev/null 2>&1
        publish_cluster_expiry
    fi
}

# ---- Синхронизация ПЕРСОНАЛЬНЫХ ЛИМИТОВ (устройства, жёсткая проверка, тариф) ----
# Публикует «user|devices|hardcheck|ts|rate» ТОЛЬКО для КЛАСТЕРНЫХ юзеров (roster
# наш или пира). Лимиты локального профиля — дело только этой ноды: раньше
# публиковались все локальные (get_all_users), и правка скорости локального юзера
# уезжала на весь кластер, хотя кластерным его никто не делал.
# Публикуем ТОЛЬКО юзеров с явно заданной записью лимита (есть в USERLIMITS_FILE),
# чтобы дефолтная «1» с нулевым ts не затирала осмысленные значения на пирах.
publish_cluster_userlimits() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"
    local tmp="$WEBROOT/cluster/userlimits.tmp.$BASHPID" u d h t r p
    : > "$tmp"
    while IFS= read -r u; do
        [ -n "$u" ] || continue
        t=$(userlimits_get_ts "$u")
        [ "${t:-0}" -gt 0 ] 2>/dev/null || continue   # нет явной записи — не публикуем
        d=$(get_user_devices "$u"); h=$(get_user_hardcheck "$u"); r=$(get_user_rate "$u")
        p=$(get_user_prefer "$u")
        # rate — поле 5, prefer — поле 6 (ts остаётся полем 4 ради обратной
        # совместимости старых нод: они читают первые четыре и лишние игнорируют).
        printf '%s|%s|%s|%s|%s|%s\n' "$u" "$d" "$h" "$t" "$r" "$p" >> "$tmp"
    done < <(cluster_users_all)
    mv "$tmp" "$WEBROOT/cluster/userlimits"
    chmod 640 "$WEBROOT/cluster/userlimits" 2>/dev/null || true
    secure_web_files
}

# ---- Сетевой профиль: публикация и слияние ----
# Политика сервера — факт о САМОЙ ноде (как nodeinfo), поэтому не сливается.
publish_cluster_serveraccess() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"
    local p ts
    p=$(cut -d'|' -f1 "$SERVER_ACCESS_FILE" 2>/dev/null)
    # Пустого файла нет у ноды, которая ещё не выбирала политику. Публикуем
    # ДЕЙСТВУЮЩУЮ (по умолчанию limited), а не all: иначе сосед видел бы
    # «без лимита» там, где у нас считаются слоты.
    [ -n "$p" ] || p=$(net_server_policy 2>/dev/null)
    case "$p" in all|limited|none) ;; *) p=limited ;; esac
    ts=$(cut -d'|' -f2 "$SERVER_ACCESS_FILE" 2>/dev/null)
    [[ "$ts" =~ ^[0-9]+$ ]] || ts=$(date +%s)
    printf '%s|%s|%s\n' "$(node_host)" "$p" "$ts" > "$WEBROOT/cluster/serveraccess.tmp.$BASHPID"
    mv "$WEBROOT/cluster/serveraccess.tmp.$BASHPID" "$WEBROOT/cluster/serveraccess"
    chmod 640 "$WEBROOT/cluster/serveraccess" 2>/dev/null || true
    secure_web_files
}

_cluster_publish_netfile() {   # локальный файл -> раздел
    local src="$1" sec="$2"
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"; touch "$src"
    cp -f "$src" "$WEBROOT/cluster/$sec" 2>/dev/null || : > "$WEBROOT/cluster/$sec"
    chmod 640 "$WEBROOT/cluster/$sec" 2>/dev/null || true
    secure_web_files
}
publish_cluster_netaccess()  { _cluster_publish_netfile "$NETACCESS_FILE" netaccess; }
publish_cluster_netprofile() { _cluster_publish_netfile "$NETPROFILE_FILE" netprofile; }
publish_cluster_netslots()   { _cluster_publish_netfile "$NETSLOTS_FILE" netslots; }
publish_cluster_netproxy()   { _cluster_publish_netfile "$NETPROXY_FILE" netproxy; }
publish_cluster_netproxydirect() { _cluster_publish_netfile "$NETPROXY_DIRECT_FILE" netproxydirect; }
publish_cluster_netorder()   { _cluster_publish_netfile "$NETORDER_FILE" netorder; }

# LWW по пользователю+серверу. Возвращает 0, если что-то изменилось.
_cluster_apply_netrows() {   # файл раздел awk-скрипт -> 0/1
    local file="$1" sec="$2" script="$3" merged old
    old=$(cat "$file" 2>/dev/null | md5sum | cut -d' ' -f1)
    merged=$(
        { [ -f "$WEBROOT/cluster/$sec" ] && cat "$WEBROOT/cluster/$sec"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*."$sec" 2>/dev/null; } \
        | awk -F'|' "$script"
    )
    [ -n "$merged" ] || merged=""
    # $$, а не BASHPID: красный путь уходит в подстановку процесса, и файл
    # получал PID подоболочки, а mv искал PID родителя — в DATA_DIR копились
    # пустые .tmp (на боевой ноде их набралось три десятка).
    local _tmp="${file}.tmp.$$"
    printf '%s\n' "$merged" | grep -v '^$' > "$_tmp" 2>/dev/null || : > "$_tmp"
    mv -f "$_tmp" "$file"
    chmod 600 "$file" 2>/dev/null
    declare -F secure_auth_files >/dev/null && secure_auth_files
    [ "$(md5sum < "$file" | cut -d' ' -f1)" != "$old" ]
}

CLUSTER_NET_CHANGED=0
cluster_apply_netaccess() {
    sub_enabled || return 0
    if _cluster_apply_netrows "$NETACCESS_FILE" netaccess '
        NF>=5 && $1 ~ /^[A-Za-z0-9_-]+$/ && $2 ~ /^[A-Za-z0-9._-]+$/ \
        && ($3=="allow"||$3=="block"||$3=="grant") && $5 ~ /^[0-9]+$/ {
            k=$1"|"$2
            if (($5+0) > (ts[k]+0)) { ts[k]=$5+0; row[k]=$1"|"$2"|"$3"|"$4"|"$5 }
        }
        END { for (k in row) print row[k] }'
    then CLUSTER_NET_CHANGED=1; fi
}

cluster_apply_netprofile() {
    sub_enabled || return 0
    if _cluster_apply_netrows "$NETPROFILE_FILE" netprofile '
        NF>=5 && $1 ~ /^[A-Za-z0-9_-]+$/ && $2 ~ /^[A-Za-z0-9._-]+$/ \
        && ($3=="0"||$3=="1") && $5 ~ /^[0-9]+$/ {
            k=$1"|"$2
            if (($5+0) > (ts[k]+0)) { ts[k]=$5+0; row[k]=$1"|"$2"|"$3"|"$4"|"$5 }
        }
        END { for (k in row) print row[k] }'
    then CLUSTER_NET_CHANGED=1; fi
}

cluster_apply_netslots() {
    sub_enabled || return 0
    if _cluster_apply_netrows "$NETSLOTS_FILE" netslots '
        NF>=3 && $1 ~ /^[A-Za-z0-9_-]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
            if (($3+0) > (ts[$1]+0)) { ts[$1]=$3+0; row[$1]=$1"|"$2"|"$3 }
        }
        END { for (u in row) print row[u] }'
    then CLUSTER_NET_CHANGED=1; fi
}

cluster_apply_netproxy() {
    sub_enabled || return 0
    # LWW по пользователю+серверу+протоколу: под VLESS и Trojan могут быть
    # разные прокси, и они не должны затирать друг друга. Старые строки без
    # протокола считаем vless — как и чтение (net_proxy_rows).
    if _cluster_apply_netrows "$NETPROXY_FILE" netproxy '
        NF>=10 && $1 ~ /^[A-Za-z0-9_-]+$/ && $2 ~ /^[A-Za-z0-9._-]+$/ \
        && ($3=="via"||$3=="direct") && ($4=="socks5"||$4=="http") \
        && ($9=="0"||$9=="1") && $10 ~ /^[0-9]+$/ {
            p = (NF>=11 && $11 != "") ? $11 : "vless"
            k=$1"|"$2"|"p
            if (($10+0) > (ts[k]+0)) {
                ts[k]=$10+0
                row[k]=(NF>=11 ? $0 : $0"|"p)
            }
        }
        END { for (k in row) print row[k] }'
    then CLUSTER_NET_CHANGED=1; fi
}

cluster_apply_netproxydirect() {
    sub_enabled || return 0
    if _cluster_apply_netrows "$NETPROXY_DIRECT_FILE" netproxydirect '
        NF>=10 && $1 ~ /^[A-Za-z0-9_-]+$/ && $2 ~ /^[A-Za-z0-9_-]+$/ \
        && ($3=="socks5"||$3=="http") && ($8=="0"||$8=="1") \
        && $9 ~ /^[0-9]+$/ && $10 ~ /^[0-9]+$/ {
            k=$1"|"$2
            if (($10+0) > (ts[k]+0)) { ts[k]=$10+0; row[k]=$0 }
        }
        END { for (k in row) print row[k] }'
    then CLUSTER_NET_CHANGED=1; fi
}

cluster_apply_netorder() {
    sub_enabled || return 0
    if _cluster_apply_netrows "$NETORDER_FILE" netorder '
        NF>=4 && $1 ~ /^[A-Za-z0-9_-]+$/ && $2 ~ /^[A-Za-z0-9._-]+$/ \
        && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {
            k=$1"|"$2
            if (($4+0) > (ts[k]+0)) { ts[k]=$4+0; row[k]=$0 }
        }
        END { for (k in row) print row[k] }'
    then CLUSTER_NET_CHANGED=1; fi
}

# После смены числа слотов или политики сервера профиль может оказаться сверх
# лимита. Гасим лишние limited-серверы явной записью (их видно в кабинете).
net_enforce_all_slots() {
    sub_enabled || return 0
    local u
    while IFS= read -r u; do
        [ -n "$u" ] || continue
        net_enforce_slots "$u"
    done < <(cluster_users_all)
}

# Применяет лимиты с других нод: для каждого юзера берём запись с наибольшим ts;
# если новее локальной — применяем у себя (с тем же ts, чтобы не зациклить).
# Изменение лимита на любой ноде влияет на всю подписку (последнее выигрывает).
# Записи о юзере, которого у нас НЕТ, пропускаем: иначе в userlimits.dat оседали
# призраки (юзера нет, лимит есть), мы их публиковали дальше — и запись
# становилась бессмертной: remove_user_limits обнуляет локальный ts, а копия с
# пира (ts>0) возвращала её на следующем sync, в т.ч. на новый одноимённый профиль.
cluster_apply_userlimits() {
    sub_enabled || return 0
    local merged
    merged=$(
        { [ -f "$WEBROOT/cluster/userlimits" ] && cat "$WEBROOT/cluster/userlimits"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.userlimits 2>/dev/null; } \
        | awk -F'|' 'NF>=4 && $1!="" { if (($4+0) > (ts[$1]+0)) { ts[$1]=$4; d[$1]=$2; h[$1]=$3; r[$1]=($5==""?0:$5); p[$1]=$6 } }
                     END { for (u in ts) printf "%s|%s|%s|%s|%s|%s\n", u, d[u], h[u], ts[u], r[u], p[u] }'
    )
    [ -n "$merged" ] || return 0
    local u d h t r p localts changed=0
    while IFS='|' read -r u d h t r p; do
        [ -n "$u" ] || continue
        [[ "$u" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
        db_user_exists "$u" || is_user_disabled "$u" || continue   # юзера тут нет — не наше дело
        localts=$(userlimits_get_ts "$u")
        [ "${t:-0}" -gt "${localts:-0}" ] 2>/dev/null || continue
        set_user_limits "$u" "$d" "$h" "$t" "$r" "$p"
        changed=1
    done <<< "$merged"
    if [ "$changed" = 1 ]; then
        write_authlimits
        publish_cluster_userlimits
        # Тариф из подписки мог принести новую скорость — пересобрать kernel-лимит,
        # чтобы под неё существовал HTB-класс, а klimit_reconcile разложил пер-IP
        # правила (без этого пришедший тариф игнорируется на ноде-приёмнике).
        declare -F klimit_apply >/dev/null 2>&1 && klimit_apply "$(klimit_down)" "$(klimit_up)" >/dev/null 2>&1 || true
    fi
}

# Параметры ссылок (devices/tg_id/kind) — LWW по (user,token). Нода, где
# ссылку выдали или изменили, публикует строку; остальные применяют. Без этого
# сосед не знает, сколько устройств закреплено за ссылкой, и его auth-скрипт
# считал бы все ссылки односессионными.
cluster_apply_sublinks() {
    sub_enabled || return 0
    local merged cur new
    merged=$(
        { [ -f "$SUBLINKS_FILE" ] && cat "$SUBLINKS_FILE"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.sublinks 2>/dev/null; } \
        | awk -F'|' 'NF>=6 && $1!="" && $2!="" {
                k=$1"|"$2
                if (($6+0) > (ts[k]+0)) { ts[k]=$6; line[k]=$0 }
            }
            END { for (k in line) print line[k] }'
    )
    [ -n "$merged" ] || return 0
    cur=$( [ -f "$SUBLINKS_FILE" ] && sort "$SUBLINKS_FILE" 2>/dev/null )
    new=$(printf '%s\n' "$merged" | sort)
    [ "$cur" = "$new" ] && return 0
    mkdir -p "$DATA_DIR" 2>/dev/null
    printf '%s\n' "$merged" > "${SUBLINKS_FILE}.tmp.$BASHPID" \
        && mv "${SUBLINKS_FILE}.tmp.$BASHPID" "$SUBLINKS_FILE" 2>/dev/null || return 0
    chmod 600 "$SUBLINKS_FILE" 2>/dev/null || true
    write_slotpass_db
    declare -F sub_titles_refresh >/dev/null 2>&1 && sub_titles_refresh
    publish_sublinks >/dev/null 2>&1 || true
    return 0
}

# ---- Синхронизация ПРИВЯЗОК Telegram ↔ пользователь ----
# Строка «tg_id|username|ts» (tombstone отвязки — «tg_id||ts», см. tg_unbind).
# Ключ слияния — tg_id: один Telegram-аккаунт привязан ровно к одному юзеру,
# и правки на разных нодах разрешаются last-write-wins по ts. Так админ может
# привязать/перепривязать/отвязать аккаунт на ЛЮБОЙ ноде, а веб-апп на любой
# ноде отдаст профиль по by-telegram (файл tgusers.dat ведёт lib/tgbot.sh).
publish_cluster_tgbind() {
    sub_enabled || return 0
    [ -n "$TGUSERS_FILE" ] || return 0
    mkdir -p "$WEBROOT/cluster"
    cp -f "$TGUSERS_FILE" "$WEBROOT/cluster/tgbind" 2>/dev/null || : > "$WEBROOT/cluster/tgbind"
    chmod 640 "$WEBROOT/cluster/tgbind" 2>/dev/null || true
    secure_web_files
}

# Сливает привязки со всех нод: по каждому tg_id берём запись с наибольшим ts
# (при равном ts — детерминированно бо́льшую строку username, чтобы ноды не
# «моргали»). Результат = полный авторитетный набор для tgusers.dat, включая
# tombstone'ы. Переписываем файл только при реальном изменении (иначе — лишний
# republish в цикле). Записи привязки к несуществующему у нас юзеру безвредны:
# они лишь дают by-telegram → username, а сам профиль всё равно берётся из БД.
cluster_apply_tgbind() {
    sub_enabled || return 0
    [ -n "$TGUSERS_FILE" ] || return 0
    local merged
    merged=$(
        { [ -f "$TGUSERS_FILE" ] && cat "$TGUSERS_FILE"
          [ -d "$PEERS_DIR" ] && cat "$PEERS_DIR"/*.tgbind 2>/dev/null; } \
        | awk -F'|' 'NF>=3 && $1!="" {
                if (($3+0) > (ts[$1]+0) || (($3+0)==(ts[$1]+0) && $2 > u[$1])) { ts[$1]=$3; u[$1]=$2 }
            }
            END { for (id in ts) printf "%s|%s|%s\n", id, u[id], ts[id] }'
    )
    [ -n "$merged" ] || return 0
    # Сравниваем отсортированные версии — порядок строк не важен, важен состав.
    local cur new
    cur=$( [ -f "$TGUSERS_FILE" ] && sort "$TGUSERS_FILE" 2>/dev/null )
    new=$( printf '%s\n' "$merged" | sort )
    if [ "$cur" != "$new" ]; then
        touch "$TGUSERS_FILE"; chmod 600 "$TGUSERS_FILE" 2>/dev/null
        printf '%s\n' "$merged" > "$TGUSERS_FILE"
        publish_cluster_tgbind
    fi
}

# Обмен ТОЛЬКО скоростью (спидометр мини-аппа): публикуем свою и стягиваем
# чужую. Отдельно от cluster_online_sync, потому что каденс чаще (~15 с: тик 5 с,
# но вызывается каждый RATES_SYNC_EVERY-й — см. --rates-tick), а тянуть ради
# спидометра остальные шесть файлов пира незачем.
# Пиры опрашиваются параллельно: две последовательные HTTPS-ходки съели бы
# заметную часть 15-секундного окна. Недоступный пир -> пустой файл (= 0), а не
# залипшая старая скорость.
cluster_rates_sync() {
    sub_enabled || return 0
    mkdir -p "$PEERS_DIR"
    publish_rates
    local host name
    while IFS= read -r host; do
        [ -n "$host" ] || continue
        name=$(cluster_peer_name "$host")
        peer_pull "$host" "$name" rates 5 rates &
    done < <(cluster_peers)
    wait
    cluster_scrub_erased   # спидометр тоже носит имена: стёртого не показываем
}

# Частая синхронизация СТАТИСТИКИ (онлайн/трафик/скорость по кластеру + лимит
# устройств). Публикует свою статистику, стягивает статистику пиров, применяет
# лимит. Лёгкая — гоняется по cron чаще (раз в минуту), чем полная cluster_sync.
cluster_online_sync() {
    sub_enabled || return 0
    CLUSTER_NET_CHANGED=0
    mkdir -p "$PEERS_DIR"
    collect_activity        # свежий active/active_since (трафик за последнюю минуту)
    publish_stats
    # Публикуем лимиты и состояние анти-абуза и здесь (раз в минуту), чтобы жёсткая
    # проверка, кол-во устройств и окно авто-жёсткой проверки разъезжались по
    # кластеру быстро, а не только по 5-минутной cluster_sync.
    publish_cluster_userlimits
    publish_cluster_abuse
    declare -F publish_cluster_health >/dev/null 2>&1 && publish_cluster_health   # справка о себе + подъём упавших юнитов

    # Если в подписи используется {online} — стягиваем и манифесты пиров (раз в
    # минуту), чтобы онлайн ЧУЖИХ нод в нашей подписке был свежим, а не раз в
    # 5 минут (как в полной cluster_sync). Каждый пир печёт свой онлайн в свой
    # манифест, мы лишь подставляем их ключи в общую подписку.
    local need_online=""; _tag_needs_online && need_online=1

    # Пиры опрашиваются ПАРАЛЛЕЛЬНО (как в cluster_rates_sync). Последовательно
    # это до 4 × 8 с таймаута НА КАЖДОГО пира: один затупивший пир съедал минуту
    # и тик не успевал закончиться до следующего. Теперь худший случай — один
    # таймаут на всех.
    local host name
    while IFS= read -r host; do
        [ -n "$host" ] || continue
        name=$(cluster_peer_name "$host")
        # Одним заходом (peer_pull): статистика — недоступен значит ноль, на
        # старом не залипаем; лимиты, анти-абуз и демо пустой ответ НЕ затирает
        # (устаревшая шкала лучше пропавшей); манифест — только ради {online}.
        peer_pull "$host" "$name" "stats userlimits netaccess netprofile netslots netproxy netproxydirect netorder serveraccess abuse demos health removed${need_online:+ manifest}" 8 stats &
    done < <(cluster_peers)
    wait

    # Исключённые ноды убираем и здесь (раз в минуту, а не только на полном
    # синке): иначе их ключи жили бы в подписке до пяти минут после удаления.
    cluster_apply_removed
    cluster_is_revoked && return 0

    cluster_scrub_erased       # стёртых — вон из зеркал, пока их не слили ниже
    cluster_apply_userlimits   # применить лимиты, пришедшие с пиров
    cluster_apply_netaccess
    cluster_apply_netprofile
    cluster_apply_netslots
    cluster_apply_netproxy
    cluster_apply_netproxydirect
    cluster_apply_netorder
    net_enforce_all_slots
    if [ "${CLUSTER_NET_CHANGED:-0}" = 1 ]; then
        CLUSTER_NET_CHANGED=0
        # Профиль/прокси могли приехать с соседа: конфиги Xray и sing-box
        # узнают об этом только из proto_sync_users, одна подписка не поможет.
        declare -F proto_sync_users >/dev/null && proto_sync_users >/dev/null 2>&1 || true
        publish_manifest
        regen_subscriptions
    fi
    abuse_apply                # слить состояние анти-абуза с пирами (окно авто-HC)
    enforce_device_limits      # внутри: refresh_online + traffic-based жёсткая проверка
    abuse_observe              # наблюдение минуты: одновременная активность по нодам
    # Если в подписи используется {online} — держим счётчик свежим (раз в минуту):
    # перегенерируем свой манифест (для пиров) и локальные файлы подписки (в них
    # попадут свежие манифесты пиров, стянутые выше).
    # Только если входы реально изменились: {online} в подписи ключа — это
    # единственное, что меняется от минуты к минуте, а перевыпуск манифеста и
    # всех файлов подписки стоит около 13 с на одном ядре. Безусловный
    # перевыпуск остаётся в cluster_sync (раз в 5 минут).
    if [ -n "$need_online" ] && _subs_inputs_changed; then
        publish_manifest
        regen_subscriptions
    fi
}
