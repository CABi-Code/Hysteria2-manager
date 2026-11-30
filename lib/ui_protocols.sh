#!/bin/bash
# ================================================
# Меню протоколов: включение, параметры, диагностика (см. lib/protocols.sh)
# Часть UI (см. lib/ui.sh — снимок статистики и примитивы таблицы).
# ================================================

# ====================== ПРОТОКОЛЫ ======================
# Управление доп. протоколами рядом с Hysteria: VLESS+REALITY+XHTTP и
# Shadowsocks-2022 (Xray), TUIC v5 (sing-box). Все они попадают в подписку юзера,
# и клиент (Throne/Hiddify) выбирает тот, что проходит в его сети. См.
# lib/protocols.sh и docs/guide/MULTIPROTOCOL.md.
_proto_svc_state() {   # service -> строка со статусом
    if systemctl is-active --quiet "$1" 2>/dev/null; then echo "💚 работает"
    elif systemctl list-unit-files 2>/dev/null | grep -q "^$1"; then echo "🔴 остановлен"
    else echo "⚪ не установлен"; fi
}

# ---- Hysteria2: карточка со ВСЕМИ настройками протокола ----
# Hysteria — такой же протокол раздачи, как VLESS/TUIC, но его параметры жили
# только в установщике: listen, obfs, маскарад, сертификат, bandwidth, QUIC.
# Правки идут через lib/perf.sh (backup → YAML-проверка → откат), поэтому
# сломанное значение не оставит ноду без конфига.
_hy_toggle_service() {
    if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
        local c; ask c "  Выключить Hysteria2? Клиенты этой ноды отключатся. (y)es/(N)o: "
        is_yes "$c" || return 0
        systemctl disable --now "$SERVICE" 2>/dev/null
        echo "  ⚪ Hysteria2 выключена и убрана из автозапуска."
    else
        local c; ask c "  Включить Hysteria2? (y)es/(N)o: "
        is_yes "$c" || return 0
        systemctl enable --now "$SERVICE" 2>/dev/null
        if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
            echo "  💚 Hysteria2 включена."
        else
            echo "  ❌ Не поднялась: journalctl -u $SERVICE -e"
        fi
    fi
    pause
}

_hy_edit_quic() {
    echo "  Enter — оставить. Размеры окон — в БАЙТАХ (33554432 = 32 MiB)."
    local a b c e f g cur
    cur=$(quic_get initStreamReceiveWindow); ask a "  initStreamReceiveWindow [${cur:-${QUIC_NORMAL[0]}}]: "; [ -z "$a" ] && a="${cur:-${QUIC_NORMAL[0]}}"
    cur=$(quic_get maxStreamReceiveWindow);  ask b "  maxStreamReceiveWindow  [${cur:-${QUIC_NORMAL[1]}}]: "; [ -z "$b" ] && b="${cur:-${QUIC_NORMAL[1]}}"
    cur=$(quic_get initConnReceiveWindow);   ask c "  initConnReceiveWindow   [${cur:-${QUIC_NORMAL[2]}}]: "; [ -z "$c" ] && c="${cur:-${QUIC_NORMAL[2]}}"
    cur=$(quic_get maxConnReceiveWindow);    ask e "  maxConnReceiveWindow    [${cur:-${QUIC_NORMAL[3]}}]: "; [ -z "$e" ] && e="${cur:-${QUIC_NORMAL[3]}}"
    cur=$(quic_get maxIdleTimeout);          ask f "  maxIdleTimeout          [${cur:-${QUIC_NORMAL[4]}}]: "; [ -z "$f" ] && f="${cur:-${QUIC_NORMAL[4]}}"
    cur=$(quic_get keepAlivePeriod);         ask g "  keepAlivePeriod         [${cur:-${QUIC_NORMAL[5]}}]: "; [ -z "$g" ] && g="${cur:-${QUIC_NORMAL[5]}}"
    if [[ "$a" =~ ^[0-9]+$ ]] && [[ "$b" =~ ^[0-9]+$ ]] && [[ "$c" =~ ^[0-9]+$ ]] && [[ "$e" =~ ^[0-9]+$ ]]; then
        if set_quic "$a" "$b" "$c" "$e" "$f" "$g"; then
            echo "  ✅ QUIC-окна обновлены (нужен перезапуск Hysteria)."
        else
            echo "  ❌ Ошибка записи — откат."
        fi
    else
        echo "  ❌ Размеры окон — целые числа (байты)."
    fi
    pause
}

hysteria_detail_menu() {
    while true; do
        clear
        local act state listen port obfs mt mtarget cert key bu bd icb acl
        systemctl is-active --quiet "$SERVICE" 2>/dev/null && state="💚 работает" || state="🔴 остановлена"
        listen=$(hy_listen_raw); port=$(get_port)
        hy_obfs_on && obfs="salamander (пароль задан)" || obfs="выключена"
        mt=$(hy_masq_type); mtarget=$(hy_masq_target)
        cert=$(hy_cert_path); key=$(hy_key_path)
        bu=$(bw_up_get); bd=$(bw_down_get); icb=$(icbw_get)
        rublock_enabled && acl="включена" || acl="выключена"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  🌀 Hysteria2 (основной протокол, QUIC/UDP)"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Состояние  : $state   (автозапуск: $(systemctl is-enabled --quiet "$SERVICE" 2>/dev/null && echo да || echo нет))"
        echo "  Слушает    : ${listen:-:?}"
        if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
            if ss -lun 2>/dev/null | grep -q ":$port "; then
                echo "  Порт       : 💚 UDP $port слушается"
            else
                echo "  Порт       : 🔴 UDP $port не слушается"
            fi
        fi
        echo "  Адрес в кл.: $(hy_link_host)   (домен/IP, который уходит в ключи)"
        echo "  SNI в ключе: $(hy_sni)"
        echo "  Маскарад   : ${mt:-нет}${mtarget:+ → $mtarget}"
        echo "  Сертификат : ${cert:-не задан}"
        echo "               ${key:-}"
        echo "  Обфускация : $obfs"
        echo "  Bandwidth  : ↓ ${bd:-∞} · ↑ ${bu:-∞}   (Brutal-hint; режим: $([ "$icb" = true ] && echo BBR || echo Brutal))"
        echo "  QUIC       : stream $(format_bytes "$(quic_get initStreamReceiveWindow)")/$(format_bytes "$(quic_get maxStreamReceiveWindow)") · conn $(format_bytes "$(quic_get initConnReceiveWindow)")/$(format_bytes "$(quic_get maxConnReceiveWindow)")"
        echo "  Тайм-ауты  : idle $(quic_get maxIdleTimeout) · keepalive $(quic_get keepAlivePeriod)"
        echo "  Учёт (API) : $(hy_stats_listen)   (secret $( [ -n "$(hy_stats_secret)" ] && echo задан || echo НЕТ))"
        echo "  РФ-сервисы : $acl"
        is_restart_pending && echo "  ⚠️  изменения конфига ждут перезапуска (r)"
        echo ""
        echo "  1. Адрес прослушивания (bind IP)"
        echo "  2. Порт UDP"
        echo "  3. Пароль обфускации salamander (пусто — выключить)"
        echo "  4. Маскарад (что отдаёт сервер без ключа)"
        echo "  5. Сертификат и ключ TLS"
        echo "  6. Bandwidth (Brutal-hint) и режим перегрузки"
        echo "  7. QUIC-окна и тайм-ауты"
        echo "  8. Домен/IP Hysteria в ключах (адрес для клиента)"
        echo "  9. SNI Hysteria в ключах"
        echo " 10. Блокировка РФ-сервисов на ноде"
        echo "  e. $([ "$state" = "💚 работает" ] && echo 'Выключить' || echo 'Включить') Hysteria2"
        echo "  r. Перезапустить (применить конфиг) · t. Проверить связность"
        echo "  0. ↩  Назад"
        echo ""
        local c; ask c "  Что изменить: "
        case "$c" in
            ""|0) return ;;
            1)
                echo "  0.0.0.0 — все интерфейсы (обычно так и надо). Свой IP — слушать только его."
                local v; ask v "  Адрес [$(hy_listen_addr)]: "
                [ -n "$v" ] && { hy_set_listen "$v" "$(get_port)" && echo "  ✅ Адрес изменён (нужен перезапуск)." || echo "  ❌ Не удалось."; }
                pause ;;
            2)
                local v; ask v "  Порт UDP [$(get_port)]: "
                if [ -n "$v" ]; then
                    if hy_set_listen "$(hy_listen_addr)" "$v"; then
                        ensure_proto_ports_open >/dev/null 2>&1
                        echo "  ✅ Порт $v сохранён. Откройте его в файрволе/панели хостера и перезапустите (r)."
                    else
                        echo "  ❌ Порт — число 1..65535."
                    fi
                fi
                pause ;;
            3)
                echo "  Пусто — выключить обфускацию (не рекомендуется: без неё QUIC узнаваем)."
                local v; ask v "  Новый пароль (Enter — оставить, «-» — выключить): "
                case "$v" in
                    '') ;;
                    '-') hy_set_obfs "" && echo "  ⚪ Обфускация выключена." || echo "  ❌ Не удалось." ;;
                    *)   hy_set_obfs "$v" && echo "  ✅ Пароль обфускации обновлён (ключи перевыпустятся)." || echo "  ❌ Не удалось." ;;
                esac
                sub_refresh >/dev/null 2>&1
                pause ;;
            4)
                echo "  file — отдать локальную страницу (папка), url — проксировать чужой сайт."
                local v; ask v "  Тип (file/url/off, Enter — оставить): "
                case "$v" in
                    file) local d; ask d "  Папка [$(hy_masq_file)]: "; [ -n "$d" ] && { hy_set_masquerade file "$d" && echo "  ✅" || echo "  ❌"; } ;;
                    url)  local u; ask u "  URL [$(hy_masq_url)]: ";   [ -n "$u" ] && { hy_set_masquerade url "$u"  && echo "  ✅" || echo "  ❌"; } ;;
                    off)  hy_set_masquerade off && echo "  ⚪ Маскарад выключен." || echo "  ❌" ;;
                esac
                pause ;;
            5)
                echo "  Пути к файлам сертификата и ключа (PEM). Enter — оставить."
                local cr kk
                ask cr "  cert [${cert:-}]: "; ask kk "  key  [${key:-}]: "
                if [ -n "$cr$kk" ]; then
                    hy_set_cert "${cr:-$cert}" "${kk:-$key}" && echo "  ✅ Сертификат обновлён." || echo "  ❌ Файлы не читаются или ошибка записи."
                fi
                pause ;;
            6)
                echo "  Bandwidth — потолок для Brutal-клиентов (напр. 100 mbps). Пусто — снять."
                local u d
                ask u "  up   [${bu:-∞}]: "; ask d "  down [${bd:-∞}]: "
                if [ -n "$u$d" ]; then
                    hy_set_bandwidth "$u" "$d" && echo "  ✅ Bandwidth сохранён." || echo "  ❌ Ошибка записи."
                fi
                echo "  Режим: $([ "$icb" = true ] && echo 'BBR (честное деление)' || echo 'Brutal (по заявке клиента)')"
                local m; ask m "  Переключить на $([ "$icb" = true ] && echo Brutal || echo BBR)? (y/N): "
                is_yes "$m" && { set_ignore_client_bw "$([ "$icb" = true ] && echo false || echo true)" && echo "  ✅ Режим изменён."; }
                pause ;;
            7) _hy_edit_quic ;;
            8)
                echo "  Адрес, который клиент видит в ключе. Пусто — общий адрес ноды ($(link_host))."
                echo "  Нужен, когда Hysteria доступна через релей/другой IP, а не напрямую."
                local v; ask v "  Домен/IP [$(node_get HY2_LINK_HOST)]: "
                node_set HY2_LINK_HOST "$v"; sub_refresh >/dev/null 2>&1
                echo "  ✅ Сохранено, подписки перевыпущены."
                pause ;;
            9)
                echo "  SNI в ключе. Пусто — домен ноды (по нему выписан сертификат)."
                local v; ask v "  SNI [$(node_get HY2_SNI)]: "
                node_set HY2_SNI "$v"; sub_refresh >/dev/null 2>&1
                echo "  ✅ Сохранено, подписки перевыпущены."
                pause ;;
            10)
                if rublock_enabled; then
                    local v; ask v "  Выключить блокировку РФ-сервисов? (y/N): "
                    is_yes "$v" && { node_set RU_BLOCK 0; rublock_sync >/dev/null 2>&1; echo "  ⚪ Выключена."; }
                else
                    local v; ask v "  Включить блокировку РФ-сервисов на ноде? (y/N): "
                    is_yes "$v" && { node_set RU_BLOCK 1; rublock_sync >/dev/null 2>&1; echo "  💚 Включена."; }
                fi
                pause ;;
            e|E) _hy_toggle_service ;;
            r|R) restart_hysteria; pause ;;
            t|T) proto_selftest_screen ;;
            *) echo "  ❌ Неверный выбор!"; sleep 1 ;;
        esac
    done
}

# ---- Выход через внешние прокси (upstream) ----
# Список неограничен. Формат ввода — «host:port:login:password» (тип по
# умолчанию socks5) либо с префиксом http:// / socks5://. Через прокси идут
# VLESS/SS/Trojan (Xray) и TUIC (sing-box); Hysteria2 исходящий прокси не
# умеет — это ограничение движка, оно написано на экране.
proxies_menu() {
    while true; do
        clear
        local -a names
        names=()
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  🌍 Выход через прокси (upstream)"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Режим: $(proxy_route_enabled && echo '💚 трафик протоколов идёт через прокси' || echo '⚪ напрямую (прокси не используются)')"
        echo "  ⓘ Hysteria2 исходящий прокси не поддерживает — она всегда идёт напрямую."
        echo ""
        if [ "$(proxy_count)" = 0 ]; then
            echo "  Прокси не заданы."
        else
            printf "  %-3s %-10s %-7s %-26s %-10s %s\n" "№" "Имя" "Тип" "Адрес" "Состояние" "Логин"
            local i=0 name type host port user pass en
            while IFS='|' read -r name type host port user pass en; do
                [ -n "$name" ] || continue
                i=$((i+1)); names+=("$name")
                printf "  %-3s %-10s %-7s %-26s %-10s %s\n" \
                    "$i" "$name" "$type" "$host:$port" \
                    "$([ "$en" = 1 ] && echo '💚 вкл' || echo '⚪ выкл')" "${user:-—}"
            done < <(proxy_rows)
        fi
        echo ""
        echo "  a. ➕ Добавить (host:port:login:password или socks5://…/http://…)"
        echo "  d. 🗑  Удалить по номеру"
        echo "  t. 🔌 Проверить все (реальный запрос через прокси)"
        echo "  o. Включить/выключить прокси по номеру"
        echo "  r. 🔀 Режим: $(proxy_route_enabled && echo 'вернуть напрямую' || echo 'пустить трафик через прокси')"
        echo "  0. ↩  Назад"
        echo ""
        local c; ask c "  Выберите: "
        case "$c" in
            ""|0) return ;;
            a|A)
                echo "  Пример: 82.39.238.49:23819:user:pass"
                echo "  Без логина/пароля: host:port   ·   HTTP: http://host:port:user:pass"
                local spec nm
                ask spec "  Прокси: "
                [ -n "$spec" ] || continue
                ask nm "  Имя (Enter — авто): "
                if nm=$(proxy_add_spec "$spec" "$nm"); then
                    echo "  ✅ Добавлен «$nm»."
                    if proxy_route_enabled; then
                        proxy_apply
                    else
                        echo "  ⓘ Включите режим (r), чтобы трафик пошёл через прокси."
                    fi
                else
                    echo "  ❌ Не разобрал. Нужно host:port[:login:password]."
                fi
                pause ;;
            d|D)
                local n; ask n "  Номер для удаления: "
                if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#names[@]}" ]; then
                    proxy_del "${names[$((n-1))]}" && echo "  ✅ Удалён."
                    proxy_route_enabled && proxy_apply
                else
                    echo "  ❌ Нет такого номера."
                fi
                pause ;;
            t|T)
                [ "${#names[@]}" -gt 0 ] || { pause; continue; }
                local nm
                for nm in "${names[@]}"; do
                    printf "  %-10s : " "$nm"
                    proxy_test "$nm" || true
                    echo ""
                done
                pause ;;
            o|O)
                local n; ask n "  Номер: "
                if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#names[@]}" ]; then
                    local nm="${names[$((n-1))]}" cur
                    cur=$(proxy_get_row "$nm" | cut -d'|' -f7)
                    if [ "$cur" = 1 ]; then proxy_set_enabled "$nm" 0; echo "  ⚪ Выключен."
                    else proxy_set_enabled "$nm" 1; echo "  💚 Включён."; fi
                    proxy_route_enabled && proxy_apply
                else
                    echo "  ❌ Нет такого номера."
                fi
                pause ;;
            r|R)
                if proxy_route_enabled; then
                    proxy_route_set 0
                    proxy_apply
                    echo "  ⚪ Трафик снова идёт напрямую."
                else
                    if [ "$(proxy_enabled_rows | grep -c . || true)" = 0 ]; then
                        echo "  ❌ Нет включённых прокси — сначала добавьте и включите."
                    else
                        proxy_route_set 1
                        proxy_apply
                        echo "  💚 Трафик протоколов пойдёт через прокси (кроме Hysteria2)."
                    fi
                fi
                pause ;;
            *) echo "  ❌ Неверный выбор!"; sleep 1 ;;
        esac
    done
}

protocols_menu() {
    while true; do
        clear
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  🧩 Протоколы (мультипротокольная раздача)"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        if ! sub_enabled; then
            echo "  ⚠️  Сначала настройте подписку (Настройки → 5): доп. протоколы"
            echo "     раздаются клиенту именно через единую ссылку-подписку."
            echo ""
        fi
        local vs vx ss ts tj
        proto_vless_enabled  && vs="💚 вкл" || vs="⚪ выкл"
        proto_vlessx_enabled && vx="💚 вкл" || vx="⚪ выкл"
        proto_ss_enabled     && ss="💚 вкл" || ss="⚪ выкл"
        proto_tuic_enabled   && ts="💚 вкл" || ts="⚪ выкл"
        proto_trojan_enabled && tj="💚 вкл" || tj="⚪ выкл"
        local hs
        if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then hs="💚 вкл"; else hs="⚪ выкл"; fi
        echo "  1. Hysteria2 (основной)        : $hs   (UDP $(get_port), obfs $(hy_obfs_on && echo salamander || echo выкл))"
        echo "  2. VLESS + REALITY (TCP+Vision): $vs   (TCP $(proto_vless_port))"
        echo "  3. Shadowsocks-2022            : $ss   (TCP $(proto_ss_port), $(proto_ss_method))"
        echo "  4. TUIC v5                     : $ts   (UDP $(proto_tuic_port))"
        echo "  5. Trojan / WebSocket + TLS    : $tj   (TCP $(proto_trojan_port))"
        echo "  6. VLESS + REALITY + XHTTP     : $vx   (TCP $(proto_vlessx_port))  — резерв к п.2"
        echo ""
        echo "  Сервисы: Xray $(_proto_svc_state "$XRAY_SERVICE") · sing-box $(_proto_svc_state "$SINGBOX_SERVICE")"
        echo ""
        echo "  Номер протокола — открыть его настройки (адрес, порт, параметры,"
        echo "  включение/выключение). Ничего не удаляется выбором номера."
        echo ""
        echo "  7. ⚙  Все параметры одной таблицей (порты, шифр SS, REALITY dest/SNI, пути)"
        echo "  8. 🔁 Переустановить/пересобрать сервисы (bootstrap)"
        echo "  9. 🔍 Диагностика (версии бинарников, статус, порты)"
        echo " 10. 🌐 Протоколы по нодам кластера"
        if declare -F proxy_status_line >/dev/null 2>&1; then
            echo " 11. 🌍 Выход через прокси: $(proxy_status_line)"
        fi
        echo "  0. ↩  Назад"
        echo ""
        local choice
        ask choice "  Выберите: "
        case "$choice" in
            1) hysteria_detail_menu ;;
            2) proto_detail_menu vless  "VLESS + REALITY (TCP+Vision)" ;;
            3) proto_detail_menu ss     "Shadowsocks-2022" ;;
            4) proto_detail_menu tuic   "TUIC v5" ;;
            5) proto_detail_menu trojan "Trojan / WebSocket + TLS" ;;
            6) proto_detail_menu vlessx "VLESS + REALITY + XHTTP" ;;
            7) proto_params_menu ;;
            8)
                echo ""
                if ! proto_any_enabled; then
                    echo "  Нет включённых протоколов — включать нечего."
                else
                    echo "  ⏳ Установка бинарников и пересборка конфигов..."
                    if proto_bootstrap; then
                        # Ключи в подписке несут sni/pbk/sid/fp/порт ВНУТРИ себя.
                        # Пересобрать конфиг ноды и не перевыпустить ссылки —
                        # значит развести сервер и клиентов: сервер уже ждёт
                        # новое имя, а в ссылках у людей старое, и VLESS у них
                        # не поднимается. Само это лечилось только ближайшей
                        # cluster_sync, то есть до пяти минут молчаливого «не
                        # работает» ровно после того, как админ всё сделал верно.
                        echo "  ⏳ Перевыпуск ссылок в подписках..."
                        sub_refresh
                        echo "  ✅ Готово. Клиенты получат новые ключи при обновлении подписки."
                    else
                        echo "  ⚠️  Были ошибки — см. вывод выше"
                    fi
                fi
                pause
                ;;
            9) proto_diagnose_menu ;;
            10) proto_cluster_screen ;;
            11) proxies_menu ;;
            0) return ;;
            *) echo "  ❌ Неверный выбор!"; sleep 1 ;;
        esac
    done
}

# Область параметра относится к экрану протокола?
_proto_scope_match() {   # name scope
    case "$1:$2" in
        vless:vless|vless:reality|vless:xray)       return 0 ;;
        vlessx:vlessx|vlessx:reality|vlessx:xray)   return 0 ;;
        ss:ss|ss:xray)                              return 0 ;;
        trojan:trojan|trojan:xray)                  return 0 ;;
        tuic:tuic)                                  return 0 ;;
    esac
    return 1
}

_proto_enabled() {   # name
    case "$1" in
        vless)  proto_vless_enabled ;;
        vlessx) proto_vlessx_enabled ;;
        ss)     proto_ss_enabled ;;
        trojan) proto_trojan_enabled ;;
        tuic)   proto_tuic_enabled ;;
    esac
}

# Карточка протокола: адрес, порт, состояние и ВСЕ его параметры. Номер пункта
# в меню протоколов открывает ЭТО, а не выключает протокол. Включение и
# выключение живут внутри карточки (e) — раньше выбор номера молча гасил
# сервис, и это выглядело как удаление протокола.
proto_detail_menu() {   # name human
    local name="$1" human="$2"
    local svc scheme ptype port portfn
    local -a pkeys pget plab ptyp phint
    local k g l t h sc i n c

    case "$name" in
        vless)  svc="$XRAY_SERVICE";    scheme="vless://";  ptype="TCP"; portfn=proto_vless_port;;
        vlessx) svc="$XRAY_SERVICE";    scheme="vless://";  ptype="TCP"; portfn=proto_vlessx_port;;
        ss)     svc="$XRAY_SERVICE";    scheme="ss://";     ptype="TCP"; portfn=proto_ss_port;;
        trojan) svc="$XRAY_SERVICE";    scheme="trojan://"; ptype="TCP"; portfn=proto_trojan_port;;
        tuic)   svc="$SINGBOX_SERVICE"; scheme="tuic://";   ptype="UDP"; portfn=proto_tuic_port;;
    esac

    while true; do
        port=$($portfn)
        pkeys=(); pget=(); plab=(); ptyp=(); phint=()
        while IFS='|' read -r k g l t h sc; do
            [ -n "$k" ] || continue
            _proto_scope_match "$name" "$sc" || continue
            pkeys+=("$k"); pget+=("$g"); plab+=("$l"); ptyp+=("$t"); phint+=("$h")
        done < <(_proto_params_table)
        n=${#pkeys[@]}

        clear
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  🧩 $human"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        if _proto_enabled "$name"; then
            echo "  Состояние  : 💚 включён"
        else
            echo "  Состояние  : ⚪ выключен (ключ не раздаётся, сервис может быть остановлен)"
        fi
        echo "  Сервис     : $([ "$svc" = "$XRAY_SERVICE" ] && echo 'Xray' || echo 'sing-box') — $(_proto_svc_state "$svc")"
        echo "  Адрес      : $(link_host)   (домен/IP этой ноды)"
        echo "  Порт       : $ptype $port"
        echo "  Схема ключа: $scheme"
        if _proto_enabled "$name"; then
            if ss -l"$( [ "$ptype" = "TCP" ] && echo t || echo u )"n 2>/dev/null | grep -q ":$port "; then
                echo "  Слушает    : 💚 порт $port/$ptype открыт на этой ноде"
            else
                echo "  Слушает    : 🔴 порт $port/$ptype не слушается (пересоберите сервисы)"
            fi
        fi
        echo ""
        echo "  Параметры этого протокола:"
        if [ "$n" -eq 0 ]; then
            echo "    (нет настраиваемых параметров)"
        else
            for (( i=0; i<n; i++ )); do
                printf "   %2d. %-40s : %s\n" "$((i+1))" "${plab[i]}" "$(${pget[i]})"
            done
        fi
        echo ""
        echo "  Служебные значения (только чтение):"
        case "$name" in
            vless|vlessx)
                echo "     REALITY pbk : $(proto_reality_pubkey | cut -c1-28)…"
                echo "     REALITY sid : $(proto_reality_shortid)"
                ;;
            ss)
                echo "     iPSK сервера: $(proto_ipsk | cut -c1-12)…   (uPSK выводится из пароля юзера)"
                ;;
            trojan|tuic)
                if proto_tls_trusted; then
                    echo "     Сертификат  : настоящий (ключ идёт с проверкой TLS)"
                else
                    echo "     Сертификат  : самоподписанный (ключ идёт с allow_insecure)"
                fi
                ;;
        esac
        echo ""
        echo "  Адрес/домен меняется в «Подписка и кластер» → 9 (общий для всех"
        echo "  протоколов ноды). После смены портов/параметров пересоберите сервисы."
        echo ""
        echo "  e — $(_proto_enabled "$name" && echo 'выключить' || echo 'включить') протокол"
        echo "  r — пересобрать сервисы · t — проверить связность"
        echo "  0 — ↩  назад"
        echo ""
        ask c "  Что изменить (номер параметра): "
        case "$c" in
            ""|0) return ;;
            e|E) _proto_toggle "$name" "$human" ;;
            r|R)
                echo ""
                if ! _proto_enabled "$name"; then
                    echo "  ⚪ Протокол выключен — пересобирать нечего."
                else
                    echo "  ⏳ Пересборка сервисов..."
                    if proto_bootstrap; then
                        sub_refresh
                        echo "  ✅ Готово."
                    else
                        echo "  ⚠️  Были ошибки — см. вывод выше."
                    fi
                fi
                pause
                ;;
            t|T) proto_selftest_screen ;;
            *)
                if [[ "$c" =~ ^[0-9]+$ ]] && [ "$c" -ge 1 ] && [ "$c" -le "$n" ]; then
                    i=$((c-1))
                    _proto_param_edit "${pkeys[i]}" "${pget[i]}" "${plab[i]}" "${ptyp[i]}" "${phint[i]}"
                else
                    echo "  ❌ Неверный выбор!"; sleep 1
                fi
                ;;
        esac
    done
}

# Переключить протокол вкл/выкл. При включении ставит движок и поднимает сервис.
_proto_toggle() {   # name human
    local name="$1" human="$2"
    echo ""
    local enabled=0
    case "$name" in
        vless)  proto_vless_enabled  && enabled=1 ;;
        vlessx) proto_vlessx_enabled && enabled=1 ;;
        ss)     proto_ss_enabled     && enabled=1 ;;
        tuic)   proto_tuic_enabled   && enabled=1 ;;
        trojan) proto_trojan_enabled && enabled=1 ;;
    esac
    if [ "$enabled" = 1 ]; then
        local c; ask c "  Выключить $human? (y)es/(N)o: "
        if is_yes "$c"; then
            proto_disable_protocol "$name"
            echo "  ⚪ $human выключен (сервис остановлен, если больше не нужен)."
        fi
    else
        if ! sub_enabled; then
            echo "  ⚠️  Подписка не настроена — ключи некуда раздавать. Включите её сначала."
            pause; return
        fi
        local c; ask c "  Включить $human? Скачает движок и поднимет сервис. (y)es/(N)o: "
        if is_yes "$c"; then
            echo "  ⏳ Устанавливаю и настраиваю..."
            if proto_enable_protocol "$name"; then
                echo "  💚 $human включён. Ключи появятся в подписках всех юзеров."
                sub_refresh
            else
                echo "  ❌ Не удалось включить (см. вывод/лог). Флаг оставлен, повторите bootstrap."
            fi
        fi
    fi
    pause
}

# Все настраиваемые параметры протоколов ОДНОЙ таблицей.
# Поля: ключ | функция-геттер | подпись | тип | подсказка
# Тип задаёт и проверку ввода, и текст приглашения:
#   port          — 1..65535
#   hostport      — «хост:порт» (REALITY dest)
#   domain        — имя хоста
#   path          — путь, обязан начинаться с «/»
#   choice:a,b,c  — одно из перечисленного
#   text          — что угодно непустое
#
# Раньше это был список из десяти `echo` и такого же `case`, где номера
# приходилось держать в голове в двух местах: добавление одного параметра уже
# заставило вклинить пункт «a», потому что цифры кончились. Теперь новый
# параметр — ОДНА строка здесь, и он сразу и показывается, и правится, и
# проверяется.
#
# Шестое поле — область (vless/vlessx/ss/tuic/trojan/reality/xray): в каком
# экране протокола показывать параметр. reality — общий для VLESS и
# VLESS-XHTTP (один и тот же REALITY-инбаунд), xray — общий для всех
# Xray-протоколов.
_proto_params_table() {
    cat <<'TBL'
PROTO_VLESS_HOST|proto_vless_host|Адрес/домен VLESS в ключе|domain|пусто = общий адрес ноды|vless
PROTO_VLESS_PORT|proto_vless_port|Порт TCP+Vision|port|443/80 заняты Caddy|vless
PROTO_VLESS_FP|proto_vless_fp|Отпечаток ClientHello|choice:chrome,firefox,safari,ios,edge,random,randomized|маскировка под браузер (uTLS)|vless
PROTO_VLESSX_HOST|proto_vlessx_host|Адрес/домен VLESS-X в ключе|domain|пусто = общий адрес ноды|vlessx
PROTO_VLESSX_PORT|proto_vlessx_port|Порт XHTTP (резерв)|port|свой порт, рядом с основным|vlessx
PROTO_VLESSX_FP|proto_vlessx_fp|Отпечаток ClientHello|choice:chrome,firefox,safari,ios,edge,random,randomized|XHTTP похож на HTTP/2, chrome частотнее|vlessx
PROTO_XHTTP_PATH|proto_xhttp_path|Путь XHTTP|path|например /dl|vlessx
PROTO_XHTTP_MODE|proto_xhttp_mode|Режим XHTTP в ссылке|choice:stream-one,stream-up,packet-up,auto|stream-one: без отдельного стрима выгрузки|vlessx
PROTO_REALITY_DEST|proto_reality_dest|REALITY — dest (куда ходит сам сервер)|hostport|ОБЯЗАТЕЛЬНО с портом; штатно 127.0.0.1:443|reality
PROTO_REALITY_SNI|proto_reality_sni|REALITY — SNI (имя в ключе клиента)|domain|A-запись обязана вести на ЭТУ ноду|reality
PROTO_SPX|proto_spx|REALITY — spiderX|path|дефолт /, меняют редко|reality
PROTO_TROJAN_HOST|proto_trojan_host|Адрес/домен Trojan в ключе|domain|пусто = общий адрес ноды|trojan
PROTO_TROJAN_PORT|proto_trojan_port|Порт|port||trojan
PROTO_TROJAN_WS_PATH|proto_trojan_ws_path|Путь WebSocket|path|например /ws|trojan
PROTO_SS_HOST|proto_ss_host|Адрес/домен SS в ключе|domain|пусто = общий адрес ноды|ss
PROTO_SS_PORT|proto_ss_port|Порт|port||ss
PROTO_SS_METHOD|proto_ss_method|Шифр|choice:2022-blake3-aes-128-gcm,2022-blake3-aes-256-gcm|128 быстрее|ss
PROTO_TUIC_HOST|proto_tuic_host|Адрес/домен TUIC в ключе|domain|пусто = общий адрес ноды|tuic
PROTO_TUIC_PORT|proto_tuic_port|Порт (UDP)|port||tuic
PROTO_TUIC_CC|proto_tuic_cc|Контроль перегрузки|choice:bbr,cubic,new_reno|на потерях обычно bbr|tuic
PROTO_TUIC_URM|proto_tuic_urm|Режим UDP|choice:native,quic||tuic
PROTO_TUIC_ALPN|proto_tuic_alpn|ALPN|text|обычно h3|tuic
PROTO_TCP_KA_IDLE|proto_tcp_ka_idle|Keepalive после тишины, с|secs|мёртвые соединения не копятся (P-158)|xray
PROTO_TCP_KA_INTERVAL|proto_tcp_ka_interval|Интервал проб keepalive, с|secs|разрыв после 9 неотвеченных|xray
TBL
}

# Проверка значения по типу. Печатает причину отказа, возвращает 1.
_proto_param_valid() {   # тип значение
    case "$1" in
        port)
            [[ "$2" =~ ^[0-9]+$ ]] && [ "$2" -ge 1 ] && [ "$2" -le 65535 ] && return 0
            echo "  ❌ Порт — число 1..65535." ;;
        hostport)
            # Отсутствие порта — самая частая и самая незаметная ошибка: REALITY
            # молча не сможет дозвониться до dest и будет рвать КАЖДОЕ соединение,
            # причём порт при этом слушается и выглядит живым.
            [[ "$2" =~ ^[A-Za-z0-9._-]+:[0-9]+$ ]] && return 0
            echo "  ❌ Нужен «хост:порт», например 127.0.0.1:443. Без порта REALITY не дозвонится." ;;
        domain)
            [[ "$2" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$ ]] && return 0
            echo "  ❌ Похоже, это не имя хоста." ;;
        path)
            [ "${2:0:1}" = "/" ] && return 0
            echo "  ❌ Путь начинается со «/»." ;;
        secs)
            [[ "$2" =~ ^[0-9]+$ ]] && [ "$2" -ge 10 ] && [ "$2" -le 86400 ] && return 0
            echo "  ❌ Секунды — число 10..86400." ;;
        choice:*)
            # Разбор по ЗАПЯТОЙ, а не словами: варианты хранятся как в таблице,
            # чтобы список в подсказке и список в проверке были одной строкой.
            local o; local -a opts; IFS=',' read -ra opts <<< "${1#choice:}"
            for o in "${opts[@]}"; do [ "$o" = "$2" ] && return 0; done
            echo "  ❌ Допустимо: ${1#choice:}" ;;
        *) [ -n "$2" ] && return 0; echo "  ❌ Пустое значение." ;;
    esac
    return 1
}

# Правка ОДНОГО параметра. Вынесено из общей таблицы, чтобы тот же экран
# использовали карточки протоколов (proto_detail_menu), а проверка и подсказки
# не разъезжались в двух копиях.
_proto_param_edit() {   # key getter label type hint
    local key="$1" getter="$2" label="$3" type="$4" hint="$5" v
    echo ""
    echo "  $label"
    [ -n "$hint" ] && echo "  $hint"
    case "$type" in
        choice:*) echo "  Варианты: ${type#choice:}" ;;
    esac
    echo "  Сейчас: $($getter)   (пусто — оставить как есть)"
    ask v "  Новое значение: "
    [ -n "$v" ] || return 0
    _proto_param_valid "$type" "$v" || { sleep 2; return 0; }
    proto_set "$key" "$v"
    echo "  ✅ Сохранено."
    # dest и SNI — единственная пара, которую нельзя проверить «на глаз»:
    # SNI обязан быть именем, на которое DEST УМЕЕТ отдать сертификат. Не
    # умеет — REALITY рвёт каждое соединение, и снаружи это выглядит как
    # «ключ не работает», без подсказок. Так уже сломали две ноды: одну именем
    # без A-записи, другую именем, которого нет в Caddy. Поэтому сразу после
    # правки показываем вердикт — теми же строками самопроверки, что и на её
    # экране.
    case "$key" in
        PROTO_REALITY_SNI|PROTO_REALITY_DEST)
            echo ""
            echo "  Проверяю пару dest ↔ SNI..."
            proto_selftest 2>/dev/null | grep -F 'REALITY' \
                | while IFS=$'\t' read -r icon what verdict; do
                      printf "  %s %-20s %s\n" "$icon" "$what" "$verdict"
                  done
            echo ""
            echo "  Если выше ❌ — ключи работать НЕ будут, поправьте до пересборки."
            pause
            ;;
        *) sleep 1 ;;
    esac
}

# Параметры протоколов. Всё, что влияет на связь, — здесь и в одном месте.
proto_params_menu() {
    local -a keys getters labels types hints
    local line k g l t h sc i n
    while IFS='|' read -r k g l t h sc; do
        [ -n "$k" ] || continue
        keys+=("$k"); getters+=("$g"); labels+=("$l"); types+=("$t"); hints+=("$h")
    done < <(_proto_params_table)
    n=${#keys[@]}

    while true; do
        clear
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  ⚙  Параметры протоколов"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        for (( i=0; i<n; i++ )); do
            printf "  %2d. %-38s : %s\n" "$((i+1))" "${labels[i]}" "$(${getters[i]})"
        done
        echo ""
        echo "  ── Только для чтения (генерятся при установке) ──"
        echo "     REALITY pbk : $(proto_reality_pubkey | cut -c1-24)…"
        echo "     REALITY sid : $(proto_reality_shortid)"
        echo ""
        echo "  ⚠️  После смены параметров пересоберите сервисы (Протоколы → 7),"
        echo "     иначе конфиг ноды и ключи в подписке разъедутся."
        echo "  d. 🔍 Проверить связность прямо сейчас"
        echo "  0. ↩  Назад"
        echo ""
        local c
        ask c "  Что изменить: "
        case "$c" in
            0) return ;;
            d|D) proto_selftest_screen ;;
            *)
                [[ "$c" =~ ^[0-9]+$ ]] && [ "$c" -ge 1 ] && [ "$c" -le "$n" ] || {
                    echo "  ❌ Неверный выбор!"; sleep 1; continue; }
                i=$((c-1))
                _proto_param_edit "${keys[i]}" "${getters[i]}" "${labels[i]}" "${types[i]}" "${hints[i]}"
                ;;
        esac
    done
}

# Диагностика доп. протоколов.
# Состояние протоколов на всех нодах кластера (данные с пиров — из кэша
# синхронизации, см. lib/cluster.sh и docs/guide/CLUSTER-PROTOCOLS.md).
proto_cluster_screen() {
    clear
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  🌐 Протоколы по нодам кластера"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  💚 работает · 🔴 включён, но не слушает · ⚪ выключен"
    echo ""
    local data
    data=$(cluster_protocols 2>/dev/null)
    if [ -z "$data" ]; then
        echo "  Данных нет: кластер не настроен."
    else
        printf '%s\n' "$data" | awk -F'|' '
            { st = ($3 != 1) ? "⚪" : ($4 == 1 ? "💚" : "🔴")
              line[$1] = line[$1] sprintf("%s %s %s/%s   ", toupper($2), st, toupper($6), $5)
              age[$1] = $7
              if (!($1 in seen)) { seen[$1] = 1; order[++n] = $1 } }
            END {
              for (i = 1; i <= n; i++) {
                node = order[i]
                a = age[node] + 0
                fresh = (a == 0) ? "сейчас" : (a < 90 ? a " с назад" : int(a/60) " мин назад")
                printf "  🖥  %s   (данные: %s)\n     %s\n\n", node, fresh, line[node]
              } }'
        echo "  ⚠️  Состояние ЛОКАЛЬНОЕ: 💚 значит «порт слушается на самой ноде»."
        echo "     Снаружи он всё ещё может быть закрыт файрволом или не проброшен"
        echo "     фронтом/релеем — это видно только проверкой с клиента."
    fi
    echo ""
    pause
}

# Экран самопроверки: своя нода подробно + соседи снаружи одной пробой.
proto_selftest_screen() {
    clear
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  🔍 Проверка связности протоколов"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  💚 работает · ⚠️ подозрительно · ❌ сломано"
    echo ""
    echo "  ── Эта нода ──"
    proto_selftest | while IFS=$'\t' read -r icon what verdict; do
        printf "  %s %-22s %s\n" "$icon" "$what" "$verdict"
    done
    if declare -F cluster_peers >/dev/null 2>&1 && [ -n "$(cluster_peers)" ]; then
        echo ""
        echo "  ── Соседи (проба снаружи, их файлы нам недоступны) ──"
        local h
        while read -r h; do
            [ -n "$h" ] || continue
            proto_selftest_peer "$h" | while IFS=$'\t' read -r icon what verdict; do
                printf "  %s %-30s %s\n" "$icon" "$what" "$verdict"
            done
        done < <(cluster_peers)
    fi
    echo ""
    echo "  Подсказка: «TCP принят, TLS-ответа нет» — это почти всегда REALITY dest."
    echo "  Штатное значение dest — 127.0.0.1:443 (свой же Caddy), SNI — домен ноды."
    pause
}

proto_diagnose_menu() {
    clear
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  🔍 Диагностика протоколов"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Xray бинарник : $( [ -x "$XRAY_BIN" ] && "$XRAY_BIN" version 2>/dev/null | head -1 || echo 'не установлен' )"
    echo "  sing-box      : $( [ -x "$SINGBOX_BIN" ] && "$SINGBOX_BIN" version 2>/dev/null | head -1 || echo 'не установлен' )"
    echo "  Сервис Xray   : $(_proto_svc_state "$XRAY_SERVICE")"
    echo "  Сервис sing-box: $(_proto_svc_state "$SINGBOX_SERVICE")"
    echo ""
    echo "  REALITY pubkey: $(proto_reality_pubkey | cut -c1-20)…  shortId: $(proto_reality_shortid)"
    echo ""
    echo "  Прослушиваемые порты:"
    local p
    for p in $(proto_vless_port) $(proto_vlessx_port) $(proto_ss_port) $(proto_trojan_port); do
        proto_xray_needed || break
        if ss -ltn 2>/dev/null | grep -q ":$p "; then echo "    TCP $p : 💚 слушается"; else echo "    TCP $p : 🔴 нет"; fi
    done
    if proto_tuic_enabled; then
        p=$(proto_tuic_port)
        if ss -lun 2>/dev/null | grep -q ":$p "; then echo "    UDP $p : 💚 слушается"; else echo "    UDP $p : 🔴 нет"; fi
    fi
    echo ""
    echo ""
    echo "  ── Связность ──"
    proto_selftest | while IFS=$'\t' read -r icon what verdict; do
        printf "  %s %-22s %s\n" "$icon" "$what" "$verdict"
    done
    echo ""
    echo "  Логи сервисов: journalctl -u $XRAY_SERVICE -e   |   journalctl -u $SINGBOX_SERVICE -e"
    pause
}
