#!/bin/bash
# ================================================
# Сетевой профиль пользователя: какие серверы и протоколы ему доступны и какие
# он выбрал сам.
#
# Зачем отдельный слой. Менеджер решает, ЧТО доступно человеку; кабинет даёт
# выбрать из доступного. Раньше подписка собиралась «всё, что нашлось в
# манифестах», и убрать лишний сервер или протокол было нечем — ни админу, ни
# клиенту. Теперь есть два независимых слоя, и оба кластерные (LWW по ts):
#
#   netaccess.dat  «user|host|mode|protocols|ts»  — РАЗРЕШЕНИЯ АДМИНА
#       mode = block  — сервер убран у этого человека совсем;
#       mode = grant  — сервер выдан сверх правил (даже если политика none);
#       mode = allow  — сервер разрешён, protocols сужает набор протоколов.
#       Пусто = «как решает политика сервера».
#   netprofile.dat «user|host|enabled|protocols|ts» — ВЫБОР КЛИЕНТА
#       enabled = 1/0, protocols = «*» или список ключей через запятую.
#       Пусто = выбор по умолчанию: all и limited включены (limited — пока
#       хватает слотов), none выключен.
#
# Политика САМОГО сервера — server_access.dat (на каждой ноде своя):
#   all      — доступен всем без ограничений (не занимает слот);
#   limited  — доступен в пределах слотов (по умолчанию 3, докупаются);
#   none     — не доступен никому по умолчанию; только админ через grant.
#   Нет файла — limited: три базовых слота по умолчанию покрывают три ноды.
#
# Слоты: netslots.dat «user|slots|ts». Считаются только ВЫБРАННЫЕ серверы с
# политикой limited, кроме выданных админом (grant). Слоты — атрибут подписки,
# поэтому синхронизируются кластером так же, как лимит устройств.
#
# Прокси: netproxy.dat
#   «user|host|mode|type|phost|pport|login|pass|enabled|ts»
#   mode = via    — трафик Xray этого человека на этом сервере идёт через его
#                   прокси (наш сервер — посредник);
#   mode = direct — прокси добавляется в подписку отдельным ключом, наш сервер
#                   в этом маршруте не участвует.
#   type = socks5|http. Hysteria2 и TUIC исходящий прокси не умеют — это
#   ограничение движков, оно честно написано в кабинете.
#
# Файлы читаются на каждом подключении auth-скриптом Hysteria и при сборке
# подписки, поэтому все проверки — обычный awk, без сетевых вызовов.
# ================================================

NET_SLOTS_DEFAULT="${NET_SLOTS_DEFAULT:-3}"
NET_SLOTS_MAX="${NET_SLOTS_MAX:-20}"
NET_PROTO_KEYS="hy2 vless vlessx ss trojan tuic proxy"
NET_PROTO_SERVER_KEYS="hy2 vless vlessx ss trojan tuic"
NET_PROXY_DIRECT_MAX="${NET_PROXY_DIRECT_MAX:-100}"

# Ключ протокола из share-ссылки. Нужен и подписке, и профилю: одна функция,
# чтобы фильтр не разошёлся с тем, что реально собирает нода.
net_link_proto() {   # uri -> hy2|vless|vlessx|ss|trojan|tuic|proxy|""
    case "$1" in
        hysteria2://*) echo hy2 ;;
        vless://*)     case "$1" in *type=xhttp*) echo vlessx ;; *) echo vless ;; esac ;;
        ss://*)        echo ss ;;
        trojan://*)    echo trojan ;;
        tuic://*)      echo tuic ;;
        socks://*|socks5://*|http://*) echo proxy ;;
        *)             echo "" ;;
    esac
}

net_proto_name() {   # key -> человекочитаемое имя
    case "$1" in
        hy2)     echo "Hysteria2" ;;
        vless)   echo "VLESS" ;;
        vlessx)  echo "VLESS-XHTTP" ;;
        ss)      echo "Shadowsocks 2022" ;;
        trojan)  echo "Trojan" ;;
        tuic)    echo "TUIC v5" ;;
        proxy)   echo "Свой прокси" ;;
        *)       echo "$1" ;;
    esac
}

net_valid_host() { local h="$1"; [[ "$h" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]{0,251}[A-Za-z0-9])?$ ]]; }
net_valid_user() { [[ "$1" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; }
net_valid_proto() {
    case "$1" in hy2|vless|vlessx|ss|trojan|tuic|proxy) return 0 ;; *) return 1 ;; esac
}

# Список протоколов «a,b,c» → нормализованный, без дублей и мусора. Пусто — *.
net_norm_protos() {   # csv -> csv
    local csv="$1" out="" p
    [ "$csv" = "*" ] || [ "$csv" = "-" ] || [ -z "$csv" ] && { echo "$csv"; return 0; }
    for p in ${csv//,/ }; do
        net_valid_proto "$p" || continue
        case ",$out," in *",$p,"*) ;; *) out="${out:+$out,}$p" ;; esac
    done
    printf '%s' "$out"
}

net_proto_in_list() {   # proto csv
    [ "$2" = "-" ] && return 1
    [ "$2" = "*" ] || [ -z "$2" ] && return 0
    case ",$2," in *",$1,"*) return 0 ;; *) return 1 ;; esac
}

# ---------- политика сервера ----------
net_server_policy() {   # [host] -> all|limited|none
    local host="${1:-$(node_host)}" p
    if [ "$host" = "$(node_host)" ]; then
        p=$(cut -d'|' -f1 "$SERVER_ACCESS_FILE" 2>/dev/null)
    else
        p=$(cat "$PEERS_DIR"/*.serveraccess 2>/dev/null \
            | awk -F'|' -v h="$host" '($1 "")==(h "") && $2 ~ /^(all|limited|none)$/ {print $2; exit}')
    fi
    case "$p" in all|limited|none) printf '%s' "$p" ;; *) printf 'limited' ;; esac
}

net_server_policy_line() {
    case "$1" in
        all)     echo "доступен всем" ;;
        limited) echo "в пределах слотов" ;;
        none)    echo "не доступен никому" ;;
        *)       echo "$1" ;;
    esac
}

net_server_access_set() {   # all|limited|none
    local v="$1"
    case "$v" in all|limited|none) ;; *) return 1 ;; esac
    mkdir -p "$DATA_DIR"
    printf '%s|%s\n' "$v" "$(date +%s)" > "$SERVER_ACCESS_FILE"
    chmod 600 "$SERVER_ACCESS_FILE" 2>/dev/null
    declare -F secure_auth_files >/dev/null && secure_auth_files
    declare -F publish_cluster_serveraccess >/dev/null && publish_cluster_serveraccess
    return 0
}

# Строка администраторского разрешения: mode|protocols (пусто — нет строки).
net_admin_row() {   # user host
    awk -F'|' -v u="$1" -v h="$2" '($1 "")==(u "") && ($2 "")==(h "") {print $3"|"$4; exit}' \
        "$NETACCESS_FILE" 2>/dev/null
}
net_admin_mode() { local r; r=$(net_admin_row "$1" "$2"); printf '%s' "${r%%|*}"; }
net_admin_protos() { local r; r=$(net_admin_row "$1" "$2"); [ -z "$r" ] && { echo "*"; return; }; printf '%s' "${r#*|}"; }

net_admin_set() {   # user host mode [protocols]
    local user="$1" host="$2" mode="$3" protos
    protos=$(net_norm_protos "${4:-*}")
    net_valid_user "$user" || return 1
    net_valid_host "$host" || return 1
    case "$mode" in allow|block|grant) ;; *) return 1 ;; esac
    [ -n "$protos" ] || protos="*"
    mkdir -p "$DATA_DIR"; touch "$NETACCESS_FILE"
    sed -i "/^${user}|${host}|/d" "$NETACCESS_FILE" 2>/dev/null
    printf '%s|%s|%s|%s|%s\n' "$user" "$host" "$mode" "$protos" "$(date +%s)" >> "$NETACCESS_FILE"
    chmod 600 "$NETACCESS_FILE" 2>/dev/null
    declare -F secure_auth_files >/dev/null && secure_auth_files
    declare -F publish_cluster_netaccess >/dev/null && publish_cluster_netaccess
}

net_admin_clear() {   # user host — не удаление строки, а явное «по правилу»
    # Строку не удаляем: удаление воскресло бы из кэша соседа (LWW без
    # tombstone). Явная allow-запись с новым ts — то же самое, но переживает
    # слияние и не даёт старому block/grant вернуться.
    net_admin_set "$1" "$2" allow "*"
}

# ---------- выбор клиента ----------
net_client_row() {   # user host
    awk -F'|' -v u="$1" -v h="$2" '($1 "")==(u "") && ($2 "")==(h "") {print $3"|"$4; exit}' \
        "$NETPROFILE_FILE" 2>/dev/null
}
net_client_mode() { local r; r=$(net_client_row "$1" "$2"); printf '%s' "${r%%|*}"; }
net_client_protos() {
    local r; r=$(net_client_row "$1" "$2")
    [ -z "$r" ] && { echo "*"; return; }
    local p="${r#*|}"; printf '%s' "${p:-*}"
}

net_client_set() {   # user host enabled protocols
    local user="$1" host="$2" enabled="$3" protos
    protos=$(net_norm_protos "$4")
    net_valid_user "$user" || return 1
    net_valid_host "$host" || return 1
    [ "$enabled" = 1 ] || enabled=0
    [ -n "$protos" ] || protos="*"
    mkdir -p "$DATA_DIR"; touch "$NETPROFILE_FILE"
    sed -i "/^${user}|${host}|/d" "$NETPROFILE_FILE" 2>/dev/null
    printf '%s|%s|%s|%s|%s\n' "$user" "$host" "$enabled" "$protos" "$(date +%s)" >> "$NETPROFILE_FILE"
    chmod 600 "$NETPROFILE_FILE" 2>/dev/null
    declare -F secure_auth_files >/dev/null && secure_auth_files
    declare -F publish_cluster_netprofile >/dev/null && publish_cluster_netprofile
}

net_client_clear() {   # user host
    [ -f "$NETPROFILE_FILE" ] || return 0
    sed -i "/^${1}|${2}|/d" "$NETPROFILE_FILE" 2>/dev/null
    declare -F publish_cluster_netprofile >/dev/null && publish_cluster_netprofile
}

# ---------- слоты ----------
net_slots_get() {   # user -> total
    local v max; v=$(awk -F'|' -v u="$1" '($1 "")==(u ""){print $2; exit}' "$NETSLOTS_FILE" 2>/dev/null)
    max=$(( NET_SLOTS_DEFAULT + NET_SLOTS_MAX ))
    if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 1 ]; then
        [ "$v" -gt "$max" ] && v="$max"
        echo "$v"
    else
        echo "$NET_SLOTS_DEFAULT"
    fi
}
net_slots_extra() { # user -> total - default (не меньше 0)
    local t d; t=$(net_slots_get "$1"); d=$NET_SLOTS_DEFAULT
    [ "$t" -gt "$d" ] && echo $((t - d)) || echo 0
}
net_slots_set() {   # user N [ts]
    local user="$1" n="$2" ts="${3:-}" max
    net_valid_user "$user" || return 1
    [[ "$n" =~ ^[0-9]+$ ]] || return 1
    [ "$n" -ge 1 ] || return 1
    max=$(( NET_SLOTS_DEFAULT + NET_SLOTS_MAX ))
    [ "$n" -gt "$max" ] && n=$max
    mkdir -p "$DATA_DIR"; touch "$NETSLOTS_FILE"
    sed -i "/^${user}|/d" "$NETSLOTS_FILE" 2>/dev/null
    printf '%s|%s|%s\n' "$user" "$n" "${ts:-$(date +%s)}" >> "$NETSLOTS_FILE"
    chmod 600 "$NETSLOTS_FILE" 2>/dev/null
    [ -z "$ts" ] && declare -F publish_cluster_netslots >/dev/null && publish_cluster_netslots
    return 0
}

# Человеческое имя сервера для кабинета: метка ноды (флаг) важнее реестра.
# Раньше имя брали из cluster.conf, и у соседей без имени в кабинете торчал
# домен. Метка уже приезжает в peers/<нода>.nodeinfo (LABEL=…).
net_server_label() {   # host
    local host="$1" name=""
    if [ "$host" = "$(node_host)" ]; then
        declare -F node_label >/dev/null 2>&1 && name=$(node_label)
    elif declare -F cluster_peer_nodeinfo >/dev/null 2>&1; then
        name=$(cluster_peer_nodeinfo "$host" LABEL)
    fi
    if [ -z "$name" ] && [ -f "$CLUSTER_CONF" ]; then
        name=$(awk -F'|' -v h="$host" '($2 "")==(h ""){print $1; exit}' "$CLUSTER_CONF" 2>/dev/null)
    fi
    [ -n "$name" ] || name="$host"
    printf '%s' "$name"
}

# Сырой список серверов в порядке кластера: свой первым, затем cluster.conf.
# Последнее поле — номер по умолчанию, по нему сортирует net_servers.
_net_servers_raw() {
    local user="${1:-}" self host name mode i=0
    self=$(node_host)
    [ -n "$self" ] || self=$(node_name)
    i=$((i + 1))
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$self" "$(net_server_label "$self")" "$(net_server_policy "$self")" 0 "$(net_admin_mode "$user" "$self")" "$i"
    [ -f "$CLUSTER_CONF" ] || return 0
    while IFS='|' read -r name host; do
        [ -n "$host" ] || continue
        [ "$host" = "$self" ] && continue
        mode=""
        [ -n "$user" ] && mode=$(net_admin_mode "$user" "$host")
        i=$((i + 1))
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$host" "$(net_server_label "$host")" "$(net_server_policy "$host")" 0 "$mode" "$i"
    done < "$CLUSTER_CONF"
}

# Все серверы кластера. С пользователем — в ЕГО порядке (netorder.dat), без —
# в порядке кластера. Формат: host<TAB>name<TAB>policy<TAB>granted<TAB>admin_mode.
net_servers() {
    local user="${1:-}" pref="" prefhost=""
    if [ -n "$user" ] && declare -F get_user_prefer >/dev/null 2>&1; then
        pref=$(get_user_prefer "$user")
        [ -n "$pref" ] && prefhost="${pref%%/*}"
    fi
    if [ -n "$user" ]; then
        _net_servers_raw "$user" | awk -F'\t' -v u="$user" -v f="$NETORDER_FILE" -v ph="$prefhost" '
            BEGIN {
                while ((getline line < f) > 0) {
                    split(line, a, "|")
                    if (a[1] == u && a[3] ~ /^[0-9]+$/) pos[a[2]] = a[3] + 0
                }
                close(f)
            }
            {
                n++
                row[n] = $0
                idx[n] = n
                rank[n] = (($1 in pos) ? pos[$1] : ((ph != "" && $1 == ph) ? 0 : 100000 + $6))
            }
            END {
                # Серверов единицы: сортировка вставками дешевле внешнего sort.
                for (i = 2; i <= n; i++) {
                    tr = rank[i]; trow = row[i]; ti = idx[i]; j = i - 1
                    while (j >= 1 && (rank[j] > tr || (rank[j] == tr && idx[j] > ti))) {
                        rank[j+1] = rank[j]; row[j+1] = row[j]; idx[j+1] = idx[j]; j--
                    }
                    rank[j+1] = tr; row[j+1] = trow; idx[j+1] = ti
                }
                for (i = 1; i <= n; i++) print row[i]
            }' | cut -f1-5
    else
        _net_servers_raw "$user" | cut -f1-5
    fi
}

# Записать порядок серверов. hosts — в желаемом порядке; чужие/мусор
# отбрасываем, дубли схлопываем.
net_order_set() {   # user host...
    local user="$1"; shift
    net_valid_user "$user" || return 1
    mkdir -p "$DATA_DIR"; touch "$NETORDER_FILE"
    sed -i "/^${user}|/d" "$NETORDER_FILE" 2>/dev/null
    local h seen=" " pos=0 ts; ts=$(date +%s)
    for h in "$@"; do
        net_valid_host "$h" || continue
        case "$seen" in *" $h "*) continue ;; esac
        seen="$seen$h "
        pos=$((pos + 1))
        printf '%s|%s|%s|%s\n' "$user" "$h" "$pos" "$ts" >> "$NETORDER_FILE"
    done
    chmod 600 "$NETORDER_FILE" 2>/dev/null
    declare -F publish_cluster_netorder >/dev/null && publish_cluster_netorder
    # Порядок — это и есть «сервер по умолчанию»; старую настройку prefer
    # держим в согласии, чтобы клиенты, которые читают только её, не спорили
    # с новым порядком.
    declare -F set_user_prefer >/dev/null 2>&1 && net_order_prefer_sync "$user"
    return 0
}

# Первый включённый сервер в порядке профиля → первый его протокол. Это же
# значение уходит в старый prefer (совместимость с уже вышедшими клиентами).
net_order_prefer_sync() {   # user
    declare -F set_user_prefer >/dev/null 2>&1 || return 0
    local user="$1" host _name _policy _granted _amode proto csv
    while IFS=$'\t' read -r host _name _policy _granted _amode; do
        [ -n "$host" ] || continue
        net_server_selected "$user" "$host" || continue
        csv=$(net_client_protos "$user" "$host")
        [ "$csv" = "*" ] && csv=$(net_proto_order_csv "$user" "$host")
        for proto in ${csv//,/ }; do
            net_proto_in_list "$proto" "$(net_server_protocols "$host")" || continue
            [ "$proto" = proxy ] && continue
            set_user_prefer "$user" "$host/$proto"
            return 0
        done
    done < <(net_servers "$user")
    set_user_prefer "$user" ""
}

# Порядок протоколов сервера для подписки и кабинета. Сначала выбранные
# клиентом (в его порядке), затем остальные доступные. Выбранный «по
# умолчанию» протокол — первым.
net_proto_order_csv() {   # user host
    local user="$1" host="$2" prov csv pref prefproto out="" p
    prov=$(net_server_protocols "$host")
    [ -n "$prov" ] || return 0
    [ "$prov" = "*" ] && prov="$NET_PROTO_SERVER_KEYS"
    # Что админ вообще разрешил этому человеку. Кабинет не должен показывать
    # протокол, который всё равно не попадёт в подписку.
    local ap; ap=$(net_admin_protos "$user" "$host")
    [ "$ap" = "-" ] && return 0
    if [ "$ap" != "*" ]; then
        local filtered="" _p
        for _p in ${prov//,/ }; do
            case ",$ap," in *",$_p,"*) filtered="${filtered:+$filtered,}$_p" ;; esac
        done
        prov="$filtered"
    fi
    [ -n "$prov" ] || return 0
    csv=$(net_client_protos "$user" "$host")
    [ -z "$csv" ] || [ "$csv" = "*" ] && csv="$prov"
    pref=""
    declare -F get_user_prefer >/dev/null 2>&1 && pref=$(get_user_prefer "$user")
    prefproto=""
    [ "${pref%%/*}" = "$host" ] && prefproto="${pref#*/}"
    if [ -n "$prefproto" ]; then
        net_proto_in_list "$prefproto" "$prov" && out="$prefproto"
    fi
    for p in ${csv//,/ }; do
        net_proto_in_list "$p" "$prov" || continue
        case ",$out," in *",$p,"*) ;; *) out="${out:+$out,}$p" ;; esac
    done
    for p in ${prov//,/ }; do
        case ",$out," in *",$p,"*) continue ;; esac
        out="${out:+$out,}$p"
    done
    printf '%s' "$out"
}

# Протоколы сервера: ключи через запятую; * — данных нет (старая нода).
net_server_protocols() {   # host
    local host="$1" name out
    if [ "$host" = "$(node_host)" ]; then
        out=$(proto_state_lines 2>/dev/null | awk -F'|' '$2==1 {print $1}')
    else
        name="$host"
        declare -F cluster_peer_name >/dev/null 2>&1 && name=$(cluster_peer_name "$host")
        out=$(awk -F'|' '$2==1 {print $1}' "$PEERS_DIR/${name}.protocols" 2>/dev/null)
        [ -n "$out" ] || { echo "*"; return 0; }
    fi
    [ -n "$out" ] || { echo ""; return 0; }
    printf '%s' "$out" | awk '!seen[$0]++' | paste -sd, -
}

net_server_has_proto() {   # host proto
    local list; list=$(net_server_protocols "$1")
    [ "$list" = "*" ] && return 0
    net_proto_in_list "$2" "$list"
}

# Занимает ли сервер слот у этого человека. Слот считают только limited, и
# только если админ не выдал сервер отдельно (grant).
net_server_counts_slot() {   # user host
    local user="$1" host="$2"
    [ "$(net_server_policy "$host")" = limited ] || return 1
    [ "$(net_admin_mode "$user" "$host")" = grant ] && return 1
    return 0
}

# Эффективный выбор: политика + админ + клиент. Второй аргумент — хост.
net_server_selected() {   # user host
    local user="$1" host="$2" policy amode cmode protos
    policy=$(net_server_policy "$host")
    amode=$(net_admin_mode "$user" "$host")
    [ "$amode" = block ] && return 1
    if [ "$amode" != grant ] && [ "$policy" = none ]; then return 1; fi

    cmode=$(net_client_mode "$user" "$host")
    if [ -n "$cmode" ]; then
        [ "$cmode" = 1 ] || return 1
    else
        # default: all и limited — включены, none — выключен. grant включает.
        # Ограничение по слотам ниже само отсечёт лишние limited-серверы.
        if [ "$amode" = grant ] || [ "$policy" = all ] || [ "$policy" = limited ]; then :; else return 1; fi
    fi

    # Слоты: если limited и не grant, сервер должен попасть в первые N.
    if net_server_counts_slot "$user" "$host"; then
        local slots used=0 h
        slots=$(net_slots_get "$user")
        while IFS=$'\t' read -r h _; do
            [ "$h" = "$host" ] && break
            if net_server_counts_slot "$user" "$h" && net_server_selected_raw "$user" "$h"; then
                used=$((used + 1))
            fi
        done < <(net_servers "$user")
        [ "$used" -lt "$slots" ] || return 1
    fi
    return 0
}

# Выбор без учёта слотов — чтобы не было рекурсии в net_server_selected.
net_server_selected_raw() {   # user host
    local policy amode cmode
    policy=$(net_server_policy "$2")
    amode=$(net_admin_mode "$1" "$2")
    [ "$amode" = block ] && return 1
    if [ "$amode" != grant ] && [ "$policy" = none ]; then return 1; fi
    cmode=$(net_client_mode "$1" "$2")
    if [ -n "$cmode" ]; then [ "$cmode" = 1 ] && return 0 || return 1; fi
    [ "$amode" = grant ] && return 0
    [ "$policy" = all ] && return 0
    [ "$policy" = limited ] && return 0
    return 1
}

# Какие серверы реально попали в профиль — для сравнения «до/после» порядка.
net_selected_hosts() {   # user
    local user="$1" host _name _policy _granted _amode
    while IFS=$'\t' read -r host _name _policy _granted _amode; do
        [ -n "$host" ] || continue
        net_server_selected "$user" "$host" && printf '%s\n' "$host"
    done < <(net_servers "$user")
}

net_slots_used() {   # user — занято эффективно (не больше числа слотов)
    local user="$1" host _ used=0
    while IFS=$'\t' read -r host _; do
        [ -n "$host" ] || continue
        net_server_counts_slot "$user" "$host" || continue
        net_server_selected "$user" "$host" && used=$((used + 1))
    done < <(net_servers "$user")
    echo "$used"
}

# Привести профиль в согласие с числом слотов: лишние limited-серверы
# выключаются явной записью клиента (чтобы это было видно кабинету), а не
# молча фильтруются.
net_enforce_slots() {   # user
    local user="$1" host _ slots used=0 changed=0
    slots=$(net_slots_get "$user")
    while IFS=$'\t' read -r host _; do
        [ -n "$host" ] || continue
        net_server_counts_slot "$user" "$host" || continue
        net_server_selected_raw "$user" "$host" || continue
        used=$((used + 1))
        if [ "$used" -gt "$slots" ]; then
            net_client_set "$user" "$host" 0 "$(net_client_protos "$user" "$host")"
            changed=1
        fi
    done < <(net_servers "$user")
    [ "$changed" = 1 ] && declare -F sub_refresh >/dev/null && sub_refresh "$user" >/dev/null 2>&1
    return 0
}

# Доступен ли протокол на сервере для человека: сервер выбран, протокол есть на
# сервере, разрешён админом и выбран клиентом.
net_proto_allowed() {   # user host proto
    local user="$1" host="$2" proto="$3"
    net_server_selected "$user" "$host" || return 1
    net_server_has_proto "$host" "$proto" || return 1
    net_proto_in_list "$proto" "$(net_admin_protos "$user" "$host")" || return 1
    net_proto_in_list "$proto" "$(net_client_protos "$user" "$host")" || return 1
    return 0
}

# Разрешена ли конкретная ссылка из подписки. host — какой ноде принадлежит
# ключ, uri — сама ссылка. Ссылки без протокола (мусор) пропускаем: их всё
# равно отбросит разбор клиента.
net_link_allowed() {   # user host uri
    local proto; proto=$(net_link_proto "$3")
    [ -n "$proto" ] || return 0
    # Прямой прокси — самостоятельный ключ подписки, сервера у него нет.
    [ "$proto" = proxy ] && return 0
    net_proto_allowed "$1" "$2" "$proto"
}

# ---------- прокси ----------
# Свой прокси «через сервер» привязан к конкретному Xray-протоколу. Ключ строки —
# пользователь+сервер+протокол: под VLESS и под Trojan могут быть разные прокси,
# и добавление второго не должно затирать первый. Прямые прокси — отдельные ключи
# подписки, к серверу не привязаны: их можно добавить много (до
# NET_PROXY_DIRECT_MAX), наш узел в маршруте не участвует.

# Имя служебного клиента Xray для прокси-ключа. Отдельное от человека: маршрут
# в прокси включается только для этого email, а обычный ключ остаётся прямым.
# `~` недопустим в именах пользователей (net_valid_user), поэтому коллизий нет.
net_proxy_client_name() { printf '%s~proxy' "$1"; }

# Строки via-прокси с нормализованным протоколом. Старые 10-польные строки
# дополняем протоколом по умолчанию для этого сервера.
net_proxy_rows() {   # user host
    local user="$1" host="$2" def
    [ -s "$NETPROXY_FILE" ] || return 0
    def=$(_net_proxy_default_proto "$host" 2>/dev/null || echo vless)
    awk -F'|' -v u="$user" -v h="$host" -v def="$def" '
        ($1 "")==(u "") && ($2 "")==(h "") && NF>=10 {
            if (NF < 11 || $11 == "") { $0 = $0 "|" def }
            print
        }' "$NETPROXY_FILE" 2>/dev/null
}

# Одна строка по пользователю+серверу+протоколу.
net_proxy_row_for() {   # user host proto
    net_proxy_rows "$1" "$2" | awk -F'|' -v p="$3" '($11 "")==(p ""){print; exit}'
}

# Первая строка по пользователю+серверу — совместимость со старым кодом.
net_proxy_row() {   # user host
    net_proxy_rows "$1" "$2" | awk 'NR==1{print; exit}'
}

net_proxy_proto() {   # user host
    local row; row=$(net_proxy_row "$1" "$2")
    [ -n "$row" ] || return 0
    printf '%s' "$(printf '%s' "$row" | cut -d'|' -f11)"
}

net_proxy_private_host() {   # host -> 0 если приватный/локальный
    case "$1" in
        localhost|localhost.localdomain|*.local|*.internal) return 0 ;;
        *[!0-9.]*) # не литеральный IPv4 — имя; разрешаем только публичные имена
            local ips; ips=$(getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | sort -u)
            [ -n "$ips" ] || return 0   # имя не резолвится — не пускаем
            local ip; while read -r ip; do
                [ -n "$ip" ] || continue
                is_ipv4 "$ip" || continue
                case "$ip" in 10.*|127.*|169.254.*|192.168.*) return 0 ;; esac
                if [[ "$ip" =~ ^172\.([0-9]+)\. ]]; then
                    [ "${BASH_REMATCH[1]}" -ge 16 ] 2>/dev/null && [ "${BASH_REMATCH[1]}" -le 31 ] 2>/dev/null && return 0
                fi
                case "$ip" in 0.*|100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*) return 0 ;; esac
            done <<< "$ips"
            return 1 ;;
        *)
            is_ipv4 "$1" || return 1
            case "$1" in 10.*|127.*|169.254.*|192.168.*|0.*) return 0 ;; esac
            if [[ "$1" =~ ^172\.([0-9]+)\. ]]; then
                [ "${BASH_REMATCH[1]}" -ge 16 ] 2>/dev/null && [ "${BASH_REMATCH[1]}" -le 31 ] 2>/dev/null && return 0
            fi
            case "$1" in 100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*) return 0 ;; esac
            return 1 ;;
    esac
}

# Сохранить/обновить via-прокси. Пароль: пусто — оставить прежний, «-» — стереть.
# proto — протокол Xray, под которым висит маршрут (vless/vlessx/ss/trojan).
net_proxy_set() {   # user host mode type phost pport login [enabled] [proto]
    local user="$1" host="$2" mode="$3" type="$4" phost="$5" pport="$6" login="$7" enabled="${8:-1}" proto="${9:-}"
    local pass="${HY2M_PROXY_PASS:-}" old oldpass
    net_valid_user "$user" || return 1
    net_valid_host "$host" || return 1
    [ "$mode" = via ] || [ "$mode" = direct ] || return 1
    [ "$type" = socks5 ] || [ "$type" = http ] || return 1
    net_valid_host "$phost" || return 1
    [[ "$pport" =~ ^[0-9]+$ ]] && [ "$pport" -ge 1 ] && [ "$pport" -le 65535 ] || return 1
    [ "$enabled" = 1 ] || enabled=0
    [ ${#login} -le 128 ] && [ ${#pass} -le 128 ] || return 1
    case "$login$pass" in *'|'*|*$'\n'*) return 1 ;; esac
    printf '%s%s' "$login" "$pass" | grep -q '[[:cntrl:]]' && return 1
    if net_proxy_private_host "$phost"; then return 2; fi   # приватный адрес — запрещён
    if [ "$mode" = via ]; then
        case "$proto" in vless|vlessx|ss|trojan) ;; *) proto=$(_net_proxy_default_proto "$host") ;; esac
        case "$proto" in vless|vlessx|ss|trojan) ;; *) return 3 ;; esac
        net_server_has_proto "$host" "$proto" || return 3
        net_proto_in_list "$proto" "$(net_admin_protos "$user" "$host")" || return 3
    else
        proto=""
    fi

    old=$(net_proxy_row_for "$user" "$host" "$proto")
    oldpass=$(printf '%s' "$old" | cut -d'|' -f8)
    case "$pass" in
        "") pass="$oldpass" ;;
        "-") pass="" ;;
    esac
    mkdir -p "$DATA_DIR"; touch "$NETPROXY_FILE"
    # Переписываем только строку этого протокола; прокси под другими
    # протоколами того же сервера остаются как были.
    local tmp="${NETPROXY_FILE}.tmp.$$" _u _h _mode _type _phost _pport _login _pass _en _ts _proto replaced=0
    : > "$tmp"
    while IFS='|' read -r _u _h _mode _type _phost _pport _login _pass _en _ts _proto; do
        [ -n "$_proto" ] || _proto=$(_net_proxy_default_proto "$_h" 2>/dev/null || echo vless)
        if [ "$_u" = "$user" ] && [ "$_h" = "$host" ] && [ "$_proto" = "$proto" ] && [ "$replaced" = 0 ]; then
            replaced=1
            continue
        fi
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$_u" "$_h" "$_mode" "$_type" "$_phost" "$_pport" "$_login" "$_pass" "$_en" "$_ts" "$_proto" >> "$tmp"
    done < "$NETPROXY_FILE"
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$user" "$host" "$mode" "$type" "$phost" "$pport" "$login" "$pass" "$enabled" "$(date +%s)" "$proto" >> "$tmp"
    mv -f "$tmp" "$NETPROXY_FILE"
    chmod 600 "$NETPROXY_FILE" 2>/dev/null
    declare -F publish_cluster_netproxy >/dev/null && publish_cluster_netproxy
    declare -F net_proxy_apply_local >/dev/null && net_proxy_apply_local
    return 0
}

net_proxy_del() {   # user host [proto]
    net_valid_user "$1" || return 1
    net_valid_host "$2" || return 1
    local user="$1" host="$2" only="${3:-}" proto
    mkdir -p "$DATA_DIR"; touch "$NETPROXY_FILE"
    local tmp="${NETPROXY_FILE}.tmp.$$" _u _h _mode _type _phost _pport _login _pass _en _ts _proto removed=""
    : > "$tmp"
    while IFS='|' read -r _u _h _mode _type _phost _pport _login _pass _en _ts _proto; do
        [ -n "$_proto" ] || _proto=$(_net_proxy_default_proto "$_h" 2>/dev/null || echo vless)
        if [ "$_u" = "$user" ] && [ "$_h" = "$host" ] && { [ -z "$only" ] || [ "$_proto" = "$only" ]; }; then
            removed="${removed:+$removed,}$_proto"
            continue
        fi
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$_u" "$_h" "$_mode" "$_type" "$_phost" "$_pport" "$_login" "$_pass" "$_en" "$_ts" "$_proto" >> "$tmp"
    done < "$NETPROXY_FILE"
    mv -f "$tmp" "$NETPROXY_FILE"
    chmod 600 "$NETPROXY_FILE" 2>/dev/null
    # Надгробие на каждый снятый протокол: без ts сосед вернул бы строку из кэша.
    [ -n "$removed" ] || removed="${only:-vless}"
    local p
    for p in ${removed//,/ }; do
        [ -n "$p" ] || continue
        printf '%s|%s|via|socks5|||||0|%s|%s\n' "$user" "$host" "$(date +%s)" "$p" >> "$NETPROXY_FILE"
    done
    chmod 600 "$NETPROXY_FILE" 2>/dev/null
    declare -F publish_cluster_netproxy >/dev/null && publish_cluster_netproxy
    declare -F net_proxy_apply_local >/dev/null && net_proxy_apply_local
    return 0
}

# ---------- прямые прокси (без сервера) ----------
net_proxy_direct_rows() {   # [user]
    local user="${1:-}"
    [ -s "$NETPROXY_DIRECT_FILE" ] || return 0
    awk -F'|' -v u="$user" 'NF>=10 && (u=="" || ($1 "")==(u "")) {print}' "$NETPROXY_DIRECT_FILE" 2>/dev/null
}
net_proxy_direct_row() {   # user id
    net_proxy_direct_rows "$1" | awk -F'|' -v i="$2" '($2 "")==(i ""){print; exit}'
}
net_proxy_direct_count() {   # user -> сколько живых прямых прокси
    net_proxy_direct_rows "$1" | awk -F'|' '$4!="" {c++} END{print c+0}'
}
net_proxy_direct_id() {   # user host port -> новый id
    printf 'pd%s' "$(printf '%s' "$1|$2|$3|$RANDOM|$(date +%s%N)" | md5sum | cut -c1-10)"
}

# Сохранить/обновить прямой прокси. Пустой id — создать новый. Пароль: пусто —
# оставить прежний при редактировании, «-» — стереть.
net_proxy_direct_set() {   # user id type phost pport login enabled [pos]
    local user="$1" id="$2" type="$3" phost="$4" pport="$5" login="$6" enabled="${7:-1}" pos="${8:-0}"
    local pass="${HY2M_PROXY_PASS:-}" old oldpass count
    net_valid_user "$user" || return 1
    [ "$type" = socks5 ] || [ "$type" = http ] || return 1
    net_valid_host "$phost" || return 1
    [[ "$pport" =~ ^[0-9]+$ ]] && [ "$pport" -ge 1 ] && [ "$pport" -le 65535 ] || return 1
    [ "$enabled" = 1 ] || enabled=0
    [ ${#login} -le 128 ] && [ ${#pass} -le 128 ] || return 1
    case "$login$pass" in *'|'*|*$'\n'*) return 1 ;; esac
    printf '%s%s' "$login" "$pass" | grep -q '[[:cntrl:]]' && return 1
    if net_proxy_private_host "$phost"; then return 2; fi

    if [ -n "$id" ]; then
        net_valid_user "$id" || return 1
        old=$(net_proxy_direct_row "$user" "$id")
        # id от клиента делает повтор идемпотентным, но новый прокси всё равно
        # упирается в общий потолок: id не должен обходить лимит.
        if [ -z "$old" ]; then
            count=$(net_proxy_direct_count "$user")
            [ "$count" -lt "$NET_PROXY_DIRECT_MAX" ] || return 4
        fi
    else
        count=$(net_proxy_direct_count "$user")
        [ "$count" -lt "$NET_PROXY_DIRECT_MAX" ] || return 4
        id=$(net_proxy_direct_id "$user" "$phost" "$pport")
        old=""
    fi
    oldpass=$(printf '%s' "$old" | cut -d'|' -f7)
    case "$pass" in
        "") pass="$oldpass" ;;
        "-") pass="" ;;
    esac
    [[ "$pos" =~ ^[0-9]+$ ]] || pos=0
    mkdir -p "$DATA_DIR"; touch "$NETPROXY_DIRECT_FILE"
    sed -i "/^${user}|${id}|/d" "$NETPROXY_DIRECT_FILE" 2>/dev/null
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$user" "$id" "$type" "$phost" "$pport" "$login" "$pass" "$enabled" "$pos" "$(date +%s)" >> "$NETPROXY_DIRECT_FILE"
    chmod 600 "$NETPROXY_DIRECT_FILE" 2>/dev/null
    declare -F publish_cluster_netproxydirect >/dev/null && publish_cluster_netproxydirect
    printf '%s\n' "$id"
    return 0
}

# Порядок прямых прокси в подписке. ids — в желаемом порядке; остальные
# остаются после них, сохраняя свои позиции.
net_proxy_direct_order() {   # user id...
    local user="$1"; shift
    net_valid_user "$user" || return 1
    [ -s "$NETPROXY_DIRECT_FILE" ] || return 1
    local -A want=()
    local i=0 id
    for id in "$@"; do
        net_valid_user "$id" || continue
        i=$((i + 1)); want[$id]=$i
    done
    [ "$i" -gt 0 ] || return 1
    local tmp="${NETPROXY_DIRECT_FILE}.tmp.$$"
    local _u rid type phost pport login pass en pos _ts ts
    ts=$(date +%s)
    : > "$tmp"
    while IFS='|' read -r _u rid type phost pport login pass en pos _ts; do
        if [ "$_u" = "$user" ] && [ -n "${want[$rid]:-}" ]; then
            printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$_u" "$rid" "$type" "$phost" "$pport" "$login" "$pass" "$en" "${want[$rid]}" "$ts" >> "$tmp"
        else
            printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$_u" "$rid" "$type" "$phost" "$pport" "$login" "$pass" "$en" "$pos" "$_ts" >> "$tmp"
        fi
    done < "$NETPROXY_DIRECT_FILE"
    mv -f "$tmp" "$NETPROXY_DIRECT_FILE"
    chmod 600 "$NETPROXY_DIRECT_FILE" 2>/dev/null
    declare -F publish_cluster_netproxydirect >/dev/null && publish_cluster_netproxydirect
    return 0
}

net_proxy_direct_del() {   # user id
    net_valid_user "$1" || return 1
    net_valid_user "$2" || return 1
    mkdir -p "$DATA_DIR"; touch "$NETPROXY_DIRECT_FILE"
    sed -i "/^${1}|${2}|/d" "$NETPROXY_DIRECT_FILE" 2>/dev/null
    printf '%s|%s|socks5|||||0|0|%s\n' "$1" "$2" "$(date +%s)" >> "$NETPROXY_DIRECT_FILE"
    chmod 600 "$NETPROXY_DIRECT_FILE" 2>/dev/null
    declare -F publish_cluster_netproxydirect >/dev/null && publish_cluster_netproxydirect
    return 0
}

# Прокси, которые применяются НА ЭТОЙ ноде (mode=via, enabled). Печатает все
# строки — по одной на протокол; без аргумента — по всем пользователям.
net_proxy_local_rows() {   # [user]
    local user="${1:-}" self _u srv mode type phost pport login pass en _ts proto
    local -A def=()
    self=$(node_host)
    [ -s "$NETPROXY_FILE" ] || return 0
    while IFS='|' read -r _u srv mode type phost pport login pass en _ts proto; do
        [ -n "$user" ] && [ "$_u" != "$user" ] && continue
        [ "$srv" = "$self" ] || continue
        [ "$mode" = via ] && [ "$en" = 1 ] || continue
        [ -n "$phost" ] && [ -n "$pport" ] || continue
        if [ -z "$proto" ]; then
            [ -n "${def[$srv]:-}" ] || def[$srv]=$(_net_proxy_default_proto "$srv" 2>/dev/null || echo vless)
            proto="${def[$srv]}"
        fi
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$_u" "$srv" "$mode" "$type" "$phost" "$pport" "$login" "$pass" "$en" "$_ts" "$proto"
    done < "$NETPROXY_FILE"
}

# Есть ли у человека включённый via-прокси под этим протоколом (на этой ноде).
net_proxy_enabled_for() {   # user proto
    net_proxy_local_rows "$1" | awk -F'|' -v p="$2" '($11 "")==(p ""){f=1} END{exit !f}'
}

# Есть ли у человека хоть один включённый via-прокси на этой ноде.
net_proxy_enabled_any() {   # user
    net_proxy_local_rows "$1" | grep -q .
}

# Пересобрать конфиг Xray после смены прокси. Без протоколов Xray — no-op.
net_proxy_apply_local() {
    declare -F proto_write_xray_config >/dev/null 2>&1 || return 0
    declare -F proto_xray_needed >/dev/null 2>&1 && proto_xray_needed || return 0
    proto_write_xray_config >/dev/null 2>&1 && {
        if declare -F _proto_xray_hot_apply >/dev/null 2>&1; then
            _proto_xray_hot_apply >/dev/null 2>&1 || true
        fi
    } 2>/dev/null || true
}

# Подпись прямого прокси в подписке. Человек видит её в клиенте, поэтому это
# не «PROXY», а понятное имя с адресом.
_net_proxy_tag() {   # type host port
    local kind="SOCKS5"
    [ "$1" = http ] && kind="HTTP"
    printf '%s-прокси · %s:%s' "$kind" "$2" "$3"
}

# Прямые ключи прокси для подписки. Печатает «-<TAB>uri»: сервера у них нет,
# это самостоятельные строки подписки.
net_proxy_direct_keys() {   # user
    [ -s "$NETPROXY_DIRECT_FILE" ] || return 0
    local user="$1" _u id type phost pport login pass en pos _ts tag userinfo
    net_proxy_direct_rows "$user" | sort -t'|' -k9,9n | while IFS='|' read -r _u id type phost pport login pass en pos _ts; do
        [ "$en" = 1 ] || continue
        [ -n "$phost" ] && [ -n "$pport" ] || continue
        tag=$(_net_url_esc "$(_net_proxy_tag "$type" "$phost" "$pport")")
        if [ "$type" = http ]; then
            if [ -n "$login" ]; then
                printf '%s\t%s\n' "-" "http://$(_net_url_esc "$login"):$(_net_url_esc "$pass")@${phost}:${pport}#${tag}"
            else
                printf '%s\t%s\n' "-" "http://${phost}:${pport}#${tag}"
            fi
        else
            if [ -n "$login" ]; then
                userinfo=$(printf '%s:%s' "$login" "$pass" | base64 -w0 | tr '+/' '-_' | tr -d '=')
                printf '%s\t%s\n' "-" "socks://${userinfo}@${phost}:${pport}#${tag}"
            else
                printf '%s\t%s\n' "-" "socks://${phost}:${pport}#${tag}"
            fi
        fi
    done
}

# Строки для Web API: server|host|name|policy|available|selected|granted|reason|
# protos_available|protos_selected. available — можно ли включить (none без grant
# нельзя), reason — машинный код для кабинета.
net_state_lines() {   # user
    local user="$1" host name policy amode cmode av sel granted reason prov psel slots used
    slots=$(net_slots_get "$user"); used=$(net_slots_used "$user")
    printf 'row=slots|%s|%s|%s|%s\n' "$used" "$slots" "$NET_SLOTS_DEFAULT" "$(net_slots_extra "$user")"
    while IFS=$'\t' read -r host name policy _granted amode; do
        [ -n "$host" ] || continue
        prov=$(net_proto_order_csv "$user" "$host")
        psel=$(net_client_protos "$user" "$host")
        [ -z "$psel" ] && psel="*"
        granted=0; [ "$amode" = grant ] && granted=1
        av=1; reason=""
        if [ "$amode" = block ]; then av=0; reason="blocked"; fi
        if [ "$amode" != grant ] && [ "$policy" = none ]; then av=0; reason="not_available"; fi
        if [ "$av" = 1 ]; then
            if net_server_selected "$user" "$host"; then sel=1; else sel=0; fi
            if [ "$sel" = 0 ] && net_server_counts_slot "$user" "$host"; then
                # Сервер выбран по умолчанию, но мест нет — это ошибка при
                # попытке включить (и повод докупить слоты).
                [ "$used" -ge "$slots" ] && reason="slot_limit"
            fi
        else
            sel=0
        fi
        printf 'row=server|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$host" "$name" "$policy" "$av" "$sel" "$granted" "$reason" "$prov" "$psel"
    done < <(net_servers "$user")

    # via-прокси: row=proxy|v|host|proto|type|phost|pport|login|haspass|enabled|0
    local _u srv mode type phost pport login pass en _ts proto hp
    if [ -f "$NETPROXY_FILE" ]; then
        while IFS='|' read -r _u srv mode type phost pport login pass en _ts proto; do
            [ "$_u" = "$user" ] || continue
            [ "$mode" = via ] || continue
            [ -n "$phost" ] || continue
            [ -n "$proto" ] || proto=$(_net_proxy_default_proto "$srv" 2>/dev/null)
            hp=0; [ -n "$pass" ] && hp=1
            printf 'row=proxy|v|%s|%s|%s|%s|%s|%s|%s|%s|0\n' \
                "$srv" "$proto" "$type" "$phost" "$pport" "$login" "$hp" "$en"
        done < "$NETPROXY_FILE"
    fi

    # Прямые: row=proxy|d|id||type|phost|pport|login|haspass|enabled|pos
    if [ -s "$NETPROXY_DIRECT_FILE" ]; then
        net_proxy_direct_rows "$user" | sort -t'|' -k9,9n | while IFS='|' read -r _u srv type phost pport login pass en pos _ts; do
            [ -n "$phost" ] || continue
            hp=0; [ -n "$pass" ] && hp=1
            printf 'row=proxy|d|%s||%s|%s|%s|%s|%s|%s|%s\n' \
                "$srv" "$type" "$phost" "$pport" "$login" "$hp" "$en" "$pos"
        done
    fi
}

# ---------- применение к подписке ----------
# stdin: «server<TAB>uri» → stdout «uri», только разрешённые этому человеку,
# В ПОРЯДКЕ ПРОФИЛЯ. Порядок считается здесь, а не отдельной сортировкой по
# URI: у ссылки в подписке хост может быть IP или домен релея, и восстановить
# по нему ноду-владельца нельзя. Провенанс (server) есть только в этом потоке.
net_filter_links() {   # user
    local user="$1" srv uri proto host _name _policy _granted _amode
    local -a servers=() direct=()
    local -A srv_rank=() allowed=() proto_order=() entries=() count=() printed=()
    local i=0 j p csv ap cp n=0 key entry h
    while IFS=$'\t' read -r host _name _policy _granted _amode; do
        [ -n "$host" ] || continue
        net_server_selected "$user" "$host" || continue
        i=$((i + 1)); servers+=("$host"); srv_rank["$host"]=$i
        csv=$(net_proto_order_csv "$user" "$host")
        proto_order["$host"]="$csv"
        ap=$(net_admin_protos "$user" "$host")
        cp=$(net_client_protos "$user" "$host")
        j=0
        for p in ${csv//,/ }; do
            j=$((j + 1))
            net_proto_in_list "$p" "$ap" || continue
            net_proto_in_list "$p" "$cp" || continue
            allowed["$host|$p"]=1
            # rank уже задан порядком csv; хранить его отдельно не нужно
        done
    done < <(net_servers "$user")

    while IFS=$'\t' read -r srv uri; do
        [ -n "$uri" ] || continue
        proto=$(net_link_proto "$uri")
        [ -n "$proto" ] || continue
        if [ "$proto" = proxy ]; then
            n=$((n + 1)); direct[$n]="$uri"; continue
        fi
        [ "${allowed["$srv|$proto"]:-}" = 1 ] || continue
        key="$srv|$proto"
        count["$key"]=$(( ${count["$key"]:-0} + 1 ))
        entries["$key|${count["$key"]}"]="$uri"
    done

    i=0
    for h in "${servers[@]}"; do
        csv="${proto_order["$h"]}"
        for p in ${csv//,/ }; do
            key="$h|$p"
            [ "${allowed["$key"]:-}" = 1 ] || continue
            j=1
            while [ "$j" -le "${count["$key"]:-0}" ]; do
                printf '%s\n' "${entries["$key|$j"]}"
                printed["$key|$j"]=1
                j=$((j + 1))
            done
        done
        i=$((i + 1))
    done

    # Ключи, которых нет в порядке (гонка с манифестом, новый протокол на
    # старой ноде): не теряем, печатаем после известных в исходном порядке.
    for key in "${!count[@]}"; do
        j=1
        while [ "$j" -le "${count["$key"]}" ]; do
            [ "${printed["$key|$j"]:-}" = 1 ] && { j=$((j + 1)); continue; }
            printf '%s\n' "${entries["$key|$j"]}"
            j=$((j + 1))
        done
    done

    # Прямые прокси стоят вне серверов — после всех серверных ключей.
    for entry in "${direct[@]}"; do
        [ -n "$entry" ] && printf '%s\n' "$entry"
    done
}

# Включён ли протокол на сервере (для карточки). Пустой список протоколов —
# сервер не раздаёт ничего, включать нечего.
net_server_can_share() {   # host
    local p; p=$(net_server_protocols "$1")
    [ -n "$p" ]
}

# JSON/URL-экранирование прокси: логин и пароль вводит человек, кавычка или
# обратная косая черта в них ломала бы конфиг Xray (и роняла бы движок).
_net_json_esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
_net_url_esc() {
    if declare -F _proto_urlenc >/dev/null 2>&1; then _proto_urlenc "$1"
    else printf '%s' "$1" | jq -sRr @uri 2>/dev/null || printf '%s' "$1"; fi
}

# ---- применение «своего прокси» в конфиге Xray ----
# Outbound на каждую пару пользователь+протокол: под VLESS и Trojan могут быть
# разные прокси. Тег детерминированный: пересборка не плодит новые outbounds.
net_proxy_tag() {   # user [proto] -> uproxy-xxxxxxxx
    printf 'uproxy-%s' "$(printf '%s|%s' "$1" "${2:-}" | md5sum | cut -c1-8)"
}

# Печатает «,{outbound},…» или пусто. Только mode=via на этой ноде.
net_proxy_xray_outbounds() {
    [ -s "$NETPROXY_FILE" ] || return 0
    local _u srv mode type phost pport login pass en _ts proto tag out=""
    while IFS='|' read -r _u srv mode type phost pport login pass en _ts proto; do
        [ "$mode" = via ] && [ "$en" = 1 ] || continue
        [ -n "$phost" ] && [ -n "$pport" ] || continue
        tag=$(net_proxy_tag "$_u" "$proto")
        if [ "$type" = http ]; then
            if [ -n "$login" ]; then
                out+=$(printf ',{"protocol":"http","tag":"%s","settings":{"servers":[{"address":"%s","port":%s,"users":[{"user":"%s","pass":"%s"}]}]}}' \
                    "$tag" "$phost" "$pport" "$(_net_json_esc "$login")" "$(_net_json_esc "$pass")")
            else
                out+=$(printf ',{"protocol":"http","tag":"%s","settings":{"servers":[{"address":"%s","port":%s}]}}' \
                    "$tag" "$phost" "$pport")
            fi
        else
            if [ -n "$login" ]; then
                out+=$(printf ',{"protocol":"socks","tag":"%s","settings":{"servers":[{"address":"%s","port":%s,"users":[{"user":"%s","pass":"%s"}]}]}}' \
                    "$tag" "$phost" "$pport" "$(_net_json_esc "$login")" "$(_net_json_esc "$pass")")
            else
                out+=$(printf ',{"protocol":"socks","tag":"%s","settings":{"servers":[{"address":"%s","port":%s}]}}' \
                    "$tag" "$phost" "$pport")
            fi
        fi
    done < <(net_proxy_local_rows)
    printf '%s' "$out"
}

# Тег inbound'а Xray по ключу протокола. Пусто — правило для всех Xray-протоколов.
net_proxy_inbound() {   # proto
    case "$1" in
        vless)  echo "vless-in" ;;
        vlessx) echo "vless-xhttp-in" ;;
        ss)     echo "ss-in" ;;
        trojan) echo "trojan-in" ;;
        *)      echo "" ;;
    esac
}

# Правила маршрутизации: трафик служебного email и протокола — в его outbound.
# Идут ПОСЛЕ РФ-правил и ДО глобального прокси, иначе глобальное правило
# перехватило бы. inboundTag сужает маршрут до выбранного протокола.
net_proxy_xray_rules() {
    [ -s "$NETPROXY_FILE" ] || return 0
    local _u srv mode type phost pport _login _pass en _ts proto inbound out=""
    while IFS='|' read -r _u srv mode type phost pport _login _pass en _ts proto; do
        [ "$mode" = via ] && [ "$en" = 1 ] || continue
        [ -n "$phost" ] && [ -n "$pport" ] || continue
        case "$_u" in *[!A-Za-z0-9_-]*) continue ;; esac
        inbound=$(net_proxy_inbound "$proto")
        [ -n "$inbound" ] || continue
        out+=$(printf ',{"type":"field","user":["%s"],"inboundTag":["%s"],"outboundTag":"%s"}' \
            "$(net_proxy_client_name "$_u")" "$inbound" "$(net_proxy_tag "$_u" "$proto")")
    done < <(net_proxy_local_rows)
    printf '%s' "$out"
}

# Разрешён ли протокол на этой ноде (для генераторов конфигов). Нет модуля —
# разрешаем: старые тесты и частичная загрузка не должны ломать сборку.
net_local_proto_ok() {   # user proto
    declare -F net_proto_allowed >/dev/null 2>&1 || return 0
    net_proto_allowed "$1" "$(node_host)" "$2"
}

# Дополнительные ключи подписки для via-прокси: по одному на протокол. Ключ
# ведёт на тот же сервер, но клиент Xray получает служебный email и маршрут
# через прокси; обычный ключ этого протокола остаётся прямым.
net_proxy_tag_text() {   # tag -> tag с «> proxy» после имени сервера
    case "$1" in
        *' | '*) printf '%s > proxy | %s' "${1%% | *}" "${1#* | }" ;;
        *) printf '%s > proxy' "$1" ;;
    esac
}

net_proxy_sub_links() {   # user pass ip tag
    local user="$1" pass="$2" ip="$3" tag="$4" _u _srv _mode _type _phost _pport _login _pass _en _ts proto proxy_user proxy_tag
    declare -F proto_build_vless >/dev/null 2>&1 || return 0
    [ -s "$NETPROXY_FILE" ] || return 0
    while IFS='|' read -r _u _srv _mode _type _phost _pport _login _pass _en _ts proto; do
        [ "$_u" = "$user" ] || continue
        [ "$_en" = 1 ] || continue
        [ -n "$proto" ] || continue
        net_proto_allowed "$user" "$(node_host)" "$proto" || continue
        proxy_user=$(net_proxy_client_name "$user")
        proxy_tag=$(net_proxy_tag_text "$tag")
        case "$proto" in
            vless)  proto_build_vless  "$proxy_user" "$pass" "$ip" "$proxy_tag" ;;
            vlessx) proto_build_vlessx "$proxy_user" "$pass" "$ip" "$proxy_tag" ;;
            ss)     proto_build_ss     "$proxy_user" "$pass" "$ip" "$proxy_tag" ;;
            trojan) proto_build_trojan "$proxy_user" "$pass" "$ip" "$proxy_tag" ;;
            *) continue ;;
        esac
        echo
    done < <(net_proxy_local_rows "$user")
}

