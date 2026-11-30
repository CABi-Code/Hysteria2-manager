#!/bin/bash
# ================================================
# TUI сетевого профиля: что доступно человеку и что он выбрал.
# Часть UI (примитивы ask/pause/clear — lib/ui.sh). Логика — lib/netprofile.sh.
# ================================================

_net_proto_csv_for() {   # host -> CSV доступных протоколов (без *, только реальные)
    local list; list=$(net_server_protocols "$1")
    [ "$list" = "*" ] && list="$NET_PROTO_KEYS"
    printf '%s' "${list//,/,}"
}

_net_profile_refresh() {   # user
    proto_sync_users >/dev/null 2>&1 || true
    regen_user_subscription "$1" >/dev/null 2>&1 || true
    declare -F offer_sync >/dev/null && offer_sync
}

# Подменю протоколов одного сервера. admin=1 — правим РАЗРЕШЕНИЕ админа,
# иначе выбор клиента.
_net_protocols_menu() {   # user host [admin]
    local user="$1" host="$2" admin="${3:-}" list keys=() i=0 k cur allowed out
    list=$(_net_proto_csv_for "$host")
    [ -n "$list" ] || { echo "  У сервера нет включённых протоколов."; pause; return; }
    IFS=',' read -r -a keys <<< "$list"
    if [ "$admin" = 1 ]; then
        allowed=$(net_admin_protos "$user" "$host")
        cur="$allowed"
    else
        allowed=$(net_admin_protos "$user" "$host")
        cur=$(net_client_protos "$user" "$host")
        # Клиенту показываем только разрешённые админом протоколы: иначе он
        # включал бы то, что всё равно не попадёт в подписку.
        if [ "$allowed" != "*" ]; then
            local -a _k=()
            for k in "${keys[@]}"; do
                case ",$allowed," in *",$k,"*) _k+=("$k") ;; esac
            done
            keys=("${_k[@]}")
            [ ${#keys[@]} -gt 0 ] || { echo "  Админ не разрешил ни одного протокола."; pause; return; }
        fi
    fi
    # «*» разворачиваем в список, иначе непонятно, что снимать.
    case "$cur" in ""|"*") cur=$(IFS=,; echo "${keys[*]}") ;; esac

    while true; do
        clear
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  🧩 Протоколы: $host"
        echo "  $([ "$admin" = 1 ] && echo 'Разрешение админа (что вообще можно)' || echo 'Выбор клиента (что видно в подписке)')"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        i=0
        for k in "${keys[@]}"; do
            i=$((i + 1))
            local mark="⚪"
            case ",${cur}," in *",$k,"*) mark="✅" ;; esac
            # Если админ уже сузил набор, показываем это в строке клиента.
            local note=""
            if [ "$admin" != 1 ] && [ "$allowed" != "*" ]; then
                case ",$allowed," in *",$k,"*) ;; *) note=" (запрещён админом)" ;; esac
            fi
            printf '  %2d. %s %-14s%s\n' "$i" "$mark" "$(net_proto_name "$k")" "$note"
        done
        echo ""
        echo "  номера через пробел — включить/выключить (например: 1 3)"
        echo "  a — все, n — ничего, 0 — назад"
        local ans; ask ans "  Выберите: "
        case "$ans" in
            ""|0) return ;;
            a|A) cur=$(IFS=,; echo "${keys[*]}") ;;
            n|N) [ "$admin" = 1 ] && cur="-" || cur="" ;;
            *)
                for i in $ans; do
                    [[ "$i" =~ ^[0-9]+$ ]] && [ "$i" -ge 1 ] && [ "$i" -le "${#keys[@]}" ] || continue
                    k="${keys[$((i - 1))]}"
                    case ",${cur}," in
                        *",$k,"*) cur=$(printf '%s' "$cur" | tr ',' '\n' | grep -vxF "$k" | paste -sd, -) ;;
                        *) cur="${cur:+$cur,}$k" ;;
                    esac
                done
                ;;
        esac
        if [ "$admin" = 1 ]; then
            net_admin_set "$user" "$host" allow "${cur:-*}"
        else
            if [ -z "$cur" ]; then
                net_client_set "$user" "$host" 0 "*"
            else
                net_client_set "$user" "$host" 1 "$cur"
            fi
            net_order_prefer_sync "$user"
        fi
        _net_profile_refresh "$user"
    done
}

_net_proxy_menu() {   # user host
    local user="$1" host="$2" row mode type phost pport login pass en _ts proto
    row=$(net_proxy_row "$user" "$host")
    while true; do
        clear
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  🌍 Свой прокси: $(net_server_label "$host")"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Трафик выбранного протокола Xray пойдёт через ваш HTTP/SOCKS5-прокси."
        echo "  Hysteria2 и TUIC так не умеют."
        echo ""
        if [ -z "$row" ] || [ -z "$(printf '%s' "$row" | cut -d'|' -f5)" ]; then
            echo "  Прокси не задан."
        else
            IFS='|' read -r _ _ mode type phost pport login pass en _ts proto <<< "$row"
            echo "  Протокол: ${proto:-—}"
            echo "  Тип     : $type"
            echo "  Адрес   : $phost:$pport"
            echo "  Логин   : ${login:-—}"
            echo "  Пароль  : $([ -n "$pass" ] && echo 'задан' || echo 'нет')"
            echo "  Статус  : $([ "$en" = 1 ] && echo '💚 включён' || echo '⚪ выключен')"
        fi
        echo ""
        echo "  1. ✏️  Задать / изменить"
        echo "  2. 🔌 Включить / выключить"
        echo "  3. 🗑  Удалить"
        echo "  0. ↩  Назад"
        echo ""
        local c; ask c "  Выберите: "
        case "$c" in
            1)
                echo ""
                echo "  Протокол маршрута: vless / vlessx / ss / trojan"
                local np; ask np "  Протокол [${proto:-vless}]: "; np="${np:-${proto:-vless}}"
                echo "  Тип: 1 — SOCKS5, 2 — HTTP"
                local t; ask t "  Тип [${type:-socks5}]: "
                local ntype="${type:-socks5}"
                [ "$t" = 1 ] && ntype=socks5
                [ "$t" = 2 ] && ntype=http
                local nh npp nl npw
                ask nh "  Хост прокси: "; nh="${nh:-$phost}"
                ask npp "  Порт прокси: "; npp="${npp:-$pport}"
                ask nl "  Логин (Enter — без логина): "; nl="${nl:-$login}"
                ask npw "  Пароль (Enter — оставить прежний, '-' — стереть): "
                if [ -z "$nh" ] || [ -z "$npp" ]; then
                    echo "  ❌ Хост и порт обязательны."
                else
                    # Пароль — через окружение, а не аргументом (P-196).
                    HY2M_PROXY_PASS="$npw" net_proxy_set "$user" "$host" via "$ntype" "$nh" "$npp" "$nl" 1 "$np"
                    case $? in
                        0) echo "  ✅ Прокси сохранён." ; _net_profile_refresh "$user" ;;
                        2) echo "  ❌ Приватный/локальный адрес прокси запрещён." ;;
                        3) echo "  ❌ У сервера нет такого Xray-протокола." ;;
                        *) echo "  ❌ Не удалось сохранить (проверьте адрес и порт)." ;;
                    esac
                fi
                pause ;;
            2)
                if [ -z "$row" ] || [ -z "$(printf '%s' "$row" | cut -d'|' -f5)" ]; then
                    echo "  Сначала задайте прокси."
                else
                    en=$(printf '%s' "$row" | cut -d'|' -f9)
                    if [ "$en" = 1 ]; then en=0; else en=1; fi
                    HY2M_PROXY_PASS="" net_proxy_set "$user" "$host" via "$type" "$phost" "$pport" "$login" "$en" "$proto"
                    echo "  $([ "$en" = 1 ] && echo '💚 Включён' || echo '⚪ Выключен')."
                    _net_profile_refresh "$user"
                fi
                pause ;;
            3)
                local y; ask y "  Удалить прокси? (y)es/(N)o: "
                if is_yes "$y"; then
                    net_proxy_del "$user" "$host"
                    echo "  ✅ Удалён."
                    _net_profile_refresh "$user"
                fi
                pause ;;
            ""|0) return ;;
        esac
    done
}

_net_direct_proxy_menu() {   # user
    local user="$1" _u id type phost pport login pass en pos _ts c y
    while true; do
        clear
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  🌐 Прямые прокси (без сервера)"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Такой прокси — отдельный ключ подписки. Наш сервер в маршруте не участвует."
        echo "  Разумный максимум: $NET_PROXY_DIRECT_MAX."
        echo ""
        local n=0
        while IFS='|' read -r _u id type phost pport login pass en pos _ts; do
            [ "$_u" = "$user" ] || continue
            [ -n "$phost" ] || continue
            n=$((n + 1))
            printf '  %2d. %-5s %s:%s  %s\n' "$n" "$type" "$phost" "$pport" "$([ "$en" = 1 ] && echo '💚' || echo '⚪')"
        done < <(net_proxy_direct_rows "$user")
        [ "$n" -eq 0 ] && echo "  Пока пусто."
        echo ""
        echo "  1. ➕ Добавить"
        echo "  2. 🔌 Включить / выключить"
        echo "  3. 🗑  Удалить"
        echo "  0. ↩  Назад"
        echo ""
        ask c "  Выберите: "
        case "$c" in
            1)
                local t nh npp nl npw; echo "  Тип: 1 — SOCKS5, 2 — HTTP"
                ask t "  Тип [socks5]: "; local ntype=socks5; [ "$t" = 2 ] && ntype=http
                ask nh "  Хост: "; ask npp "  Порт: "
                ask nl "  Логин (Enter — без логина): "
                ask npw "  Пароль (Enter — без пароля): "
                if [ -z "$nh" ] || [ -z "$npp" ]; then
                    echo "  ❌ Хост и порт обязательны."
                else
                    HY2M_PROXY_PASS="$npw" net_proxy_direct_set "$user" "" "$ntype" "$nh" "$npp" "$nl" 1 0 >/dev/null
                    case $? in
                        0) echo "  ✅ Добавлен." ; _net_profile_refresh "$user" ;;
                        2) echo "  ❌ Приватный адрес запрещён." ;;
                        4) echo "  ❌ Достигнут максимум ($NET_PROXY_DIRECT_MAX)." ;;
                        *) echo "  ❌ Не удалось сохранить." ;;
                    esac
                fi
                pause ;;
            2)
                local num=0; ask num "  Номер: "
                local rows; rows=$(net_proxy_direct_rows "$user" | awk -F'|' '$4!=""')
                local pick; pick=$(printf '%s\n' "$rows" | sed -n "${num}p")
                if [ -n "$pick" ]; then
                    IFS='|' read -r _u id type phost pport login pass en pos _ts <<< "$pick"
                    [ "$en" = 1 ] && en=0 || en=1
                    HY2M_PROXY_PASS="" net_proxy_direct_set "$user" "$id" "$type" "$phost" "$pport" "$login" "$en" "$pos" >/dev/null
                    _net_profile_refresh "$user"
                fi
                pause ;;
            3)
                local num=0; ask num "  Номер: "
                local rows; rows=$(net_proxy_direct_rows "$user" | awk -F'|' '$4!=""')
                local pick; pick=$(printf '%s\n' "$rows" | sed -n "${num}p")
                if [ -n "$pick" ]; then
                    id=$(printf '%s' "$pick" | cut -d'|' -f2)
                    ask y "  Удалить? (y)es/(N)o: "
                    is_yes "$y" && { net_proxy_direct_del "$user" "$id"; _net_profile_refresh "$user"; }
                fi
                pause ;;
            ""|0) return ;;
        esac
    done
}

net_profile_menu() {   # user
    local user="$1"
    while true; do
        clear
        local -a hosts names policies amodes
        hosts=(); names=(); policies=(); amodes=()
        local host name policy granted amode i=0 sel scount
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  🌐 Сетевой профиль: $user"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Здесь менеджер решает, что ДОСТУПНО, а человек в кабинете выбирает,"
        echo "  что ему нужно. Выключенное здесь не попадает в его подписку."
        echo ""
        while IFS=$'\t' read -r host name policy granted amode; do
            [ -n "$host" ] || continue
            i=$((i + 1)); hosts+=("$host"); names+=("$name"); policies+=("$policy"); amodes+=("$amode")
            if [ "$amode" = block ]; then
                sel="🚫 заблокирован"
            elif net_server_selected "$user" "$host"; then
                sel="💚 включён"
            else
                sel="⚪ выключен"
            fi
            local pn; pn=$(net_client_protos "$user" "$host")
            [ "$pn" = "*" ] && pn="все"
            printf '  %2d. %-24s %-12s %-18s %s\n' "$i" "${name:0:24}" "$(net_server_policy_line "$policy")" "$sel" "протоколы: $pn"
            [ -n "$amode" ] && [ "$amode" != allow ] && printf '      админ: %s\n' "$amode"
        done < <(net_servers "$user")
        local used total extra
        used=$(net_slots_used "$user"); total=$(net_slots_get "$user"); extra=$(net_slots_extra "$user")
        echo ""
        echo "  Слоты: $used из $total занято$( [ "$extra" -gt 0 ] && echo " (докуплено: $extra)")"
        echo "  Слоты считают только серверы «в пределах слотов»; «доступен всем» — бесплатно."
        echo ""
        echo "  <номер> — включить/выключить сервер"
        echo "  p <номер> — протоколы (что видит клиент)"
        echo "  l <номер> — разрешённые протоколы (админ)"
        echo "  x <номер> — свой прокси человека (через протокол сервера)"
        echo "  d — прямые прокси без сервера"
        echo "  b <номер> — заблокировать сервер   g <номер> — выдать сверх правил"
        echo "  a <номер> — вернуть правило сервера"
        echo "  s — число слотов  0 — назад"
        echo ""
        local act num
        ask act "  Действие: "
        case "$act" in
            ""|0) return ;;
            d|D) _net_direct_proxy_menu "$user"; continue ;;
            s|S)
                echo "  Сейчас: $used из $total. По умолчанию $NET_SLOTS_DEFAULT, максимум $((NET_SLOTS_DEFAULT + NET_SLOTS_MAX))."
                local n; ask n "  Новое число слотов [$total]: "; n="${n:-$total}"
                if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ]; then
                    net_slots_set "$user" "$n" && { net_enforce_slots "$user"; echo "  ✅ Слотов: $(net_slots_get "$user")"; _net_profile_refresh "$user"; }
                else
                    echo "  ❌ Нужно число."
                fi
                pause ;;
            p\ *|l\ *|x\ *|b\ *|g\ *|a\ *)
                set -- $act
                local cmd="$1"; num="${2:-}"
                [[ "$num" =~ ^[0-9]+$ ]] && [ "$num" -ge 1 ] && [ "$num" -le "${#hosts[@]}" ] || { echo "  ❌ Нет такого номера."; pause; continue; }
                local h="${hosts[$((num - 1))]}"
                case "$cmd" in
                    p) _net_protocols_menu "$user" "$h" ;;
                    l) _net_protocols_menu "$user" "$h" 1 ;;
                    x) _net_proxy_menu "$user" "$h" ;;
                    b) net_admin_set "$user" "$h" block; net_enforce_slots "$user"; _net_profile_refresh "$user"; echo "  🚫 $h заблокирован."; pause ;;
                    g) net_admin_set "$user" "$h" grant; _net_profile_refresh "$user"; echo "  ✅ $h выдан сверх правил (слот не занимает)."; pause ;;
                    a) net_admin_set "$user" "$h" allow; net_enforce_slots "$user"; _net_profile_refresh "$user"; echo "  ✅ $h снова по правилу сервера."; pause ;;
                esac
                ;;
            *)
                if [[ "$act" =~ ^[0-9]+$ ]] && [ "$act" -ge 1 ] && [ "$act" -le "${#hosts[@]}" ]; then
                    local h="${hosts[$((act - 1))]}"
                    if net_server_selected_raw "$user" "$h"; then
                        net_client_set "$user" "$h" 0 "$(net_client_protos "$user" "$h")"
                        echo "  ⚪ Выключен: $h"
                    else
                        if net_server_counts_slot "$user" "$h" && [ "$(net_slots_used "$user")" -ge "$(net_slots_get "$user")" ]; then
                            echo "  ❌ Достигнут лимит добавленных серверов в профиль."
                            echo "     Свободных слотов нет: выключите другой сервер или увеличьте слоты (s)."
                        else
                            net_client_set "$user" "$h" 1 "$(net_client_protos "$user" "$h")"
                            echo "  💚 Включён: $h"
                        fi
                    fi
                    net_enforce_slots "$user"
                    _net_profile_refresh "$user"
                    pause
                else
                    echo "  ❌ Неверный выбор."
                    pause
                fi
                ;;
        esac
    done
}

# Меню политики ЭТОЙ ноды: доступен всем / в пределах слотов / никому.
net_server_access_menu() {
    while true; do
        clear
        local cur; cur=$(net_server_policy)
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  🎚  Доступность этого сервера в профилях"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Сейчас: $cur — $(net_server_policy_line "$cur")"
        echo ""
        echo "  1. 🌍 Доступен всем без ограничений (не занимает слот)"
        echo "  2. 🎟  Доступен в пределах слотов (3 по умолчанию, докупаются)"
        echo "  3. 🚫 Не доступен никому по умолчанию (только выдать вручную)"
        echo "  0. ↩  Назад"
        echo ""
        local c; ask c "  Выберите: "
        case "$c" in
            1) net_server_access_set all && echo "  ✅ Теперь сервер доступен всем."
               net_enforce_all_slots; declare -F sub_refresh >/dev/null && sub_refresh ;;
            2) net_server_access_set limited && echo "  ✅ Теперь сервер считается в слотах."
               net_enforce_all_slots; declare -F sub_refresh >/dev/null && sub_refresh ;;
            3) net_server_access_set none && echo "  ✅ Теперь сервер по умолчанию никому не доступен."
               net_enforce_all_slots; declare -F sub_refresh >/dev/null && sub_refresh ;;
            ""|0) return ;;
            *) continue ;;
        esac
        pause
    done
}
