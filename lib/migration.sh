#!/bin/bash
# ================================================
# Автомиграции конфига Hysteria 2
#   1) auth: password   -> auth: userpass   (старое)
#   2) auth: userpass   -> auth: command    (внешний скрипт, без рестартов)
# ================================================

migrate_auth() {
    # Если уже на внешней аутентификации — старая миграция не нужна.
    grep -qE '^[[:space:]]*type:[[:space:]]*command' "$CONFIG" 2>/dev/null && return 0

    if grep -q 'type: password' "$CONFIG" 2>/dev/null; then
        echo "⚠️  Обнаружен старый тип auth: password"
        echo "   Переключаю на userpass..."
        sed -i 's/type: password/type: userpass/' "$CONFIG"
        sed -i '/^  password:/d' "$CONFIG"
        if ! grep -q '^  userpass:' "$CONFIG"; then
            sed -i '/^auth:/a \  userpass:' "$CONFIG"
        fi
        echo "✅ Переключено на userpass."
    fi
    if ! grep -q '^  userpass:' "$CONFIG" 2>/dev/null; then
        if grep -q '^auth:' "$CONFIG"; then
            sed -i '/^auth:/a \  userpass:' "$CONFIG"
        fi
    fi
}

# Записывает скрипт внешней аутентификации. Hysteria вызывает его на КАЖДОЕ
# подключение с аргументами: $1=addr, $2=auth("user:pass"), $3=tx.
# При успехе печатает id пользователя (имя) и выходит с кодом 0.
# Благодаря этому добавление/удаление пользователя в users.db применяется
# сразу же — рестарт сервера не требуется.
#
# ВАЖНО: скрипт НЕ режет по числу сессий (это и сейчас так).
# Раньше здесь была жёсткая проверка лимита устройств прямо на этапе auth — она
# отклоняла новое подключение по «живому онлайну». На практике это ломало работу:
#   • собственная переподключающаяся/«залипшая» сессия клиента считалась лишней,
#     новый коннект отклонялся → клиент подключался и тут же отваливался (оффлайн);
#   • смена ноды не работала — старая нода ещё числила юзера онлайн, и новая
#     отказывала.
# Поэтому лимит устройств держится НЕ на входе, а по РЕАЛЬНОМУ трафику: раз в
# минуту менеджер смотрит, на каких нодах юзер активно гонит трафик (скорость за
# минуту ≥ порога), и оставляет активной только «первую» ноду, а лишние
# параллельные обрезает (см. enforce_active_node_limit). Так пинги/keepalive
# лимит не расходуют, а одну подписку нельзя активно использовать сразу на
# нескольких нодах.
#
# Единственный отказ, который скрипт всё же может выдать, — ЗАНЯТЫЙ СЛОТ
# (SLOT_REJECT=1, по умолчанию выключено). Он не про число сессий: слот привязан
# к конкретному креду и к адресу, который его занял, поэтому собственное
# переподключение и переезд на другую ноду под него не попадают, а вот вторая
# голова на той же ссылке — попадает. Разбор — docs/guide/SLOTS.md.
install_auth_script() {
    {
        echo '#!/bin/bash'
        echo "DB=\"${USERS_DB}\""
        echo "MAP=\"${AUTHMAP_FILE}\""
        echo "SLOTS=\"${SLOTPASS_DB}\""
        echo "SLOTMAP=\"${SLOTMAP_FILE}\""
        echo "SLOTLAST=\"${SLOTLAST_FILE}\""
        echo "SUBTOKENS=\"${SUBTOKENS_DB}\""
        echo "SUBLINKS=\"${SUBLINKS_FILE}\""
        echo "RAWMAP=\"${RAW_AUTHMAP}\""
        echo "IPHASH=\"${IPHASH_PY}\""
        echo "IPSALT=\"${IP_SALT_FILE}\""
        echo "NODECONF=\"${NODE_CONF}\""
        echo "APISECRET=\"${API_SECRET_FILE}\""
        echo "APIPORT=\"${API_PORT}\""
        echo "NETPROFILE=\"${NETPROFILE_FILE}\""
        echo "NETACCESS=\"${NETACCESS_FILE}\""
        echo "SERVERACCESS=\"${SERVER_ACCESS_FILE}\""
        echo "NODEHOST=\"$(node_host)\""
        cat <<'AUTHEOF'
# Внешняя аутентификация Hysteria 2 (auth.type: command).
# Вызывается на КАЖДОЕ подключение: $1=addr, $2="user:pass", $3=tx.
# При успехе печатает id (имя юзера) и выходит с кодом 0.
auth="$2"
[ -z "$auth" ] && exit 1
user="${auth%%:*}"
pass="${auth#*:}"
{ [ -z "$user" ] || [ "$user" = "$auth" ]; } && exit 1   # нет двоеточия — отказ
[ -r "$DB" ] || exit 1

# Проверка пары user:pass по базе. Число устройств ЮЗЕРА здесь не считается:
# резать по нему на auth ломало переподключения и переезд между нодами.
# Отказать может только занятый СЛОТ (ниже) — счёт идёт по сессиям одной
# конкретной ссылки, а не по всей подписке.
addr="$1"; ip="${addr%:*}"; ip="${ip#[}"; ip="${ip%]}"   # убрать :port и скобки IPv6

slot="-"    # каким кредом пришли: «-» = базовый пароль юзера, иначе токен ссылки
id="$user"  # что увидит движок: имя юзера или id слота (см. ниже)
maxs=""     # сколько устройств закреплено за этой ссылкой (SLOT_REJECT)
# Сравнение СТРОК, а не чисел: awk считает «0123» и «123» одним числом, и
# числовое имя профиля совпадало бы с чужим (P-195). ($1 "") запрещает
# numeric-сравнение; length($1) уже даёт длину строки.
awk -F: -v u="$user" -v p="$pass" '
    ($1 "") == (u "") { rest=substr($0, length($1)+2); if ((rest "") == (p "")) { found=1; exit } }
    END { exit (found?0:1) }
' "$DB" || {
    # Пароль слота: у каждой доп. ссылки подписки свой (docs/design/SLOTS).
    # Второй awk идёт только когда базовый пароль не подошёл, то есть на
    # обычном подключении лишней работы нет. id наружу — по-прежнему имя
    # юзера: на нём держится весь учёт (трафик, онлайн, кик, tc-классы).
    [ -r "$SLOTS" ] || exit 1
    line=$(awk -F'|' -v u="$user" -v p="$pass" '($1 "")==(u "") && ($2 "")==(p "") { print; exit }' "$SLOTS")
    [ -n "$line" ] || exit 1
    slot=$(printf '%s' "$line" | cut -d'|' -f3)
    id=$(printf '%s' "$line" | cut -d'|' -f4)
    [ -n "$id" ] || id="$user"
    maxs=$(printf '%s' "$line" | cut -d'|' -f5)
}
# Основная ссылка: её devices лежат в sublinks.dat у первого токена юзера.
# Отдельной строки в slotpass для базового пароля нет — auth и так знает, что
# он подошёл, а лимит нужен только для SLOT_REJECT.
if [ "$slot" = "-" ]; then
    ptok=$(awk -F: -v u="$user" '($1 "")==(u ""){print $2; exit}' "$SUBTOKENS" 2>/dev/null)
    if [ -n "$ptok" ] && [ -r "$SUBLINKS" ]; then
        maxs=$(awk -F'|' -v u="$user" -v t="$ptok" '($1 "")==(u "") && ($2 "")==(t ""){print $3; exit}' "$SUBLINKS" 2>/dev/null)
    fi
fi
[[ "$maxs" =~ ^[0-9]+$ ]] && [ "$maxs" -ge 1 ] || maxs=1

# Сетевой профиль: сервер или протокол могли быть выключены админом/клиентом.
# Проверка ДО слотов и записи статистики: отказ здесь — это не «лимит», а
# «этот сервер/протокол вам не выдан», и в журнал подключений он попадать не
# должен. Файлы читаются только если они есть: на нодах без профиля (и в
# тестах) поведение прежнее.
profile_allows() {   # user proto
    local u="$1" proto="$2" policy admin amode aproto row cmode cproto
    policy=all
    [ -r "$SERVERACCESS" ] && policy=$(cut -d'|' -f1 "$SERVERACCESS" 2>/dev/null)
    case "$policy" in all|limited|none) ;; *) policy=all ;; esac
    admin=""
    [ -r "$NETACCESS" ] && admin=$(awk -F'|' -v u="$u" -v h="$NODEHOST" \
        '($1 "")==(u "") && ($2 "")==(h "") {print $3"|"$4; exit}' "$NETACCESS" 2>/dev/null)
    if [ -n "$admin" ]; then
        amode=${admin%%|*}; aproto=${admin#*|}
        [ "$amode" = block ] && return 1
        if [ "$amode" = grant ]; then
            [ -z "$aproto" ] || [ "$aproto" = "*" ] && return 0
            case ",$aproto," in *",$proto,"*) return 0 ;; esac
            return 1
        fi
    fi
    if [ "$amode" = allow ] && [ -n "$aproto" ] && [ "$aproto" != "*" ]; then
        [ "$aproto" = "-" ] && return 1
        case ",$aproto," in *",$proto,"*) ;; *) return 1 ;; esac
    fi
    [ "$policy" = none ] && return 1
    row=""
    [ -r "$NETPROFILE" ] && row=$(awk -F'|' -v u="$u" -v h="$NODEHOST" \
        '($1 "")==(u "") && ($2 "")==(h "") {print $3"|"$4; exit}' "$NETPROFILE" 2>/dev/null)
    if [ -n "$row" ]; then
        cmode=${row%%|*}; cproto=${row#*|}
        [ "$cmode" = 1 ] || return 1
    else
        # По умолчанию включены all и limited (лишние limited отсекает
        # подписка/конфиги по слотам); none — только через grant выше.
        case "$policy" in all|limited) ;; *) return 1 ;; esac
        cproto="*"
    fi
    [ -z "$cproto" ] || [ "$cproto" = "*" ] && return 0
    case ",$cproto," in *",$proto,"*) return 0 ;; esac
    return 1
}

if [ -r "$NETPROFILE" ] || [ -r "$NETACCESS" ] || [ -r "$SERVERACCESS" ]; then
    profile_allows "$user" hy2 || exit 1
fi

# Занятый слот не пускает второе устройство. Включается на ноде:
# SLOT_REJECT=1 в node.conf (по умолчанию выключено — это единственное место,
# где менеджер ОТКАЗЫВАЕТ в подключении, включать надо осознанно).
#
# Считаем ЖИВЫЕ СЕССИИ ЭТОГО СЛОТА, а не адреса: движок ведёт их отдельно по
# id, который мы только что выбрали, и два устройства за одним домашним NAT
# дают две сессии — по адресам они неразличимы (guide/SLOTS.md §6).
# Спрашиваем API на каждом подключении: минутный снимок тут не годится, иначе
# собственное переподключение упиралось бы в собственную же старую запись.
# API молчит — пускаем (fail-open): аутентификация не должна падать из-за него.
#
# Слот занят -> просто отказ, занявшего не трогаем. Кик отсюда пробовали: он не
# срабатывает вовсе (движок занят нашим же вызовом auth), и это оказалось к
# лучшему — измерено на изолированном инстансе:
#   • занявший слот продолжает работать, а отказ получает только пришедший;
#   • «проверка пинга» в клиенте, которая дёргает подключение при живом
#     туннеле, не рвёт этот туннель — просто не проходит.
# Цена: после ОБРЫВА без закрытия сессии слот держится ещё ~20-30 с (таймаут
# QUIC), и всё это время своё же устройство переподключиться не может. Замерено:
# сессия числилась живой ~25 с, дальше вход открывался сам.
if grep -q '^SLOT_REJECT=1' "$NODECONF" 2>/dev/null && [ -r "$APISECRET" ]; then
    # maxs пришёл из параметров конкретной ссылки (sub_links: devices).
    # Глобальный SLOT_MAX_SESSIONS оставлен только как аварийный фолбэк для
    # старых строк slotpass без пятого поля.
    if [ -z "$maxs" ]; then
        maxs=$(sed -n 's/^SLOT_MAX_SESSIONS=\([0-9]\+\).*/\1/p' "$NODECONF" 2>/dev/null | head -1)
        [ -n "$maxs" ] || maxs=1
    fi
    secret=$(cat "$APISECRET" 2>/dev/null)
    # Разбираем {"user":2,"user.ab12cd34":1} без jq: он стоит ~100 мс на запуск,
    # а это вызов на КАЖДОЕ подключение. Ключ сравниваем целиком — в id есть и
    # точка, и цифры, так что «вырезать все цифры» из строки нельзя.
    # Секрет — через --config, а не -H: auth вызывается на КАЖДОЕ подключение,
    # и ключ API не должен светиться в `ps` все две секунды запроса.
    live=$(curl -s --max-time 2 \
             --config <(printf 'header = "Authorization: %s"\n' "$secret") \
             "http://127.0.0.1:${APIPORT}/online" 2>/dev/null \
           | tr '{,}' '\n' \
           | awk -F':' -v k="$id" '{ gsub(/[" ]/,"",$1); gsub(/[^0-9]/,"",$2)
                                     if ($1==k && $2!="") { print $2; exit } }')
    [ -n "$live" ] && [ "$live" -ge "$maxs" ] 2>/dev/null && exit 1
fi
# Адрес на диск — только хэшем (P-176, lib/iphash.py). Настоящий нужен лишь
# tc-раскладке тарифной скорости и живёт в памяти (RAWMAP в /run, час).
# Без python или соли — «?»: адрес неизвестен, но и не записан открытым.
now=$(date +%s)
rawip="$ip"
if [ -n "$ip" ]; then
    ip=$(printf '%s\n' "$ip" | python3 "$IPHASH" map "$IPSALT" 2>/dev/null | cut -f2)
    [ -n "$ip" ] || ip="?"
    [ -n "$RAWMAP" ] && printf '%s|%s|%s\n' "$user" "$rawip" "$now" >> "$RAWMAP" 2>/dev/null
fi
[ -n "$ip" ] && printf '%s|%s|%s|%s\n' "$user" "$slot" "$ip" "$now" >> "$SLOTMAP" 2>/dev/null
# Когда слот занимали в последний раз — без адреса и без токена. slotmap.dat
# чистится через 6 часов (там хэш адреса), а кабинету нужна дата «подключалось
# 12 марта». Пишем id слота: у основной это имя юзера, у доп. — user.<8 hex>.
[ -n "$id" ] && printf '%s|%s|%s\n' "$user" "$id" "$now" >> "$SLOTLAST" 2>/dev/null

# Маппинг user→хэш адреса: из него онлайн берёт адреса Hysteria-сессий (счёт
# устройств). Один короткий append на подключение (строка < PIPE_BUF → атомарна),
# файл создаётся под пользователем сервиса в DATA_DIR. Ошибки записи глушим —
# на auth не влияют.
if [ -n "$MAP" ] && [ -n "$ip" ]; then
    printf '%s|%s|%s\n' "$user" "$ip" "$now" >> "$MAP" 2>/dev/null
fi

printf '%s\n' "$id"
exit 0
AUTHEOF
    } > "$AUTH_SCRIPT"
    # Владение/права выставляет secure_auth_files — отдаёт их пользователю
    # сервиса, чтобы процесс hysteria гарантированно мог выполнить скрипт.
    secure_auth_files
}

# Заменяет секцию auth конфига на внешнюю аутентификацию командой.
rewrite_auth_section() {
    local tmp
    tmp=$(mktemp) || return 1
    awk -v cmd="$AUTH_SCRIPT" '
        /^auth:/ {
            print "auth:"
            print "  type: command"
            print "  command: " cmd
            skip=1
            next
        }
        skip && /^[[:space:]]/ { next }   # строки внутри блока auth — выкидываем
        skip && /^[^[:space:]]/ { skip=0 } # начался новый top-level ключ
        { print }
    ' "$CONFIG" > "$tmp" && cat "$tmp" > "$CONFIG"
    rm -f "$tmp"
}

# Разовый перевод на внешнюю аутентификацию. Идемпотентно: если уже command —
# просто обновляет скрипт и права. Делает ОДИН рестарт, дальше управление
# пользователями идёт без перезапусков. При сбое откатывает конфиг.
migrate_to_command_auth() {
    if grep -qE '^[[:space:]]*type:[[:space:]]*command' "$CONFIG" 2>/dev/null; then
        install_auth_script
        secure_auth_files
        return 0
    fi
    grep -q '^[[:space:]]*userpass:' "$CONFIG" 2>/dev/null || return 0

    echo "🔄 Перевожу аутентификацию на внешний скрипт"
    echo "   (разовый перезапуск — дальше пользователи добавляются/удаляются без рестартов)..."

    local bak="${CONFIG}.authbak.$(date +%s)"
    cp -a "$CONFIG" "$bak" 2>/dev/null

    # users.db из текущих userpass (не затирая уже существующие записи)
    touch "$USERS_DB"
    config_userpass_pairs | while IFS='|' read -r u p; do
        [ -n "$u" ] && [ -n "$p" ] || continue
        grep -q "^${u}:" "$USERS_DB" || printf '%s:%s\n' "$u" "$p" >> "$USERS_DB"
    done

    install_auth_script
    secure_auth_files

    # Защита от блокировки ВСЕХ: если в базу не попало ни одной пары (старый
    # формат не распарсился), переключаться на command нельзя — иначе остались
    # бы вообще без рабочей аутентификации. Конфиг не трогаем.
    if ! grep -q '[^[:space:]]' "$USERS_DB" 2>/dev/null; then
        echo "❌ База пользователей пуста — миграция отменена, конфиг не изменён."
        return 1
    fi

    # Самопроверка на первой паре из базы, ИЗ-ПОД ПОЛЬЗОВАТЕЛЯ СЕРВИСА — именно
    # так скрипт будет вызывать Hysteria. Ловит и логику, и проблемы с правами.
    # Если не прошла, конфиг НЕ трогаем и сервер НЕ перезапускаем.
    local tu tp
    IFS=: read -r tu tp < "$USERS_DB"
    if ! auth_check_as_service "$tu" "$tp"; then
        echo "❌ Скрипт аутентификации не прошёл самопроверку — миграция отменена, ничего не изменено."
        return 1
    fi

    rewrite_auth_section
    secure_auth_files

    systemctl restart "$SERVICE" 2>/dev/null
    sleep 2
    if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
        clear_restart_pending
        echo "✅ Готово. Пользователи теперь применяются мгновенно, без перезапуска Hysteria."
        sleep 2
    else
        echo "❌ Hysteria не запустилась — откатываю конфиг."
        cp -a "$bak" "$CONFIG" 2>/dev/null
        systemctl restart "$SERVICE" 2>/dev/null
        sleep 2
    fi
}

# Маскарад Hysteria — своя нейтральная страница, а не чужой популярный сайт
# (P-168). Сейчас маскарад не срабатывает (без пароля salamander сервер
# молчит), но если obfs выключат, сканер увидит наш сертификат и чужое
# содержимое: то же расхождение, что стоило бана адреса в P-129.
#
# Только при настоящем серте. Без него SNI ссылки берётся из хоста маскарада
# (get_sni), а sniGuard рвёт хендшейк при SNI мимо SAN самоподписанного серта,
# так что убрать url значит сломать ссылки (P-74). Условие — «нет нужного»
# (урок P-133). Конфиг меняется, только если сервис с новым поднялся, иначе откат.
migrate_hy_masquerade() {
    [ -f "$CONFIG" ] || return 0
    declare -F proto_tls_trusted >/dev/null 2>&1 && proto_tls_trusted || return 0
    grep -qE "^[[:space:]]*dir:[[:space:]]*${NODEPAGE_DIR}\$" "$CONFIG" 2>/dev/null && return 0
    write_nodepage || return 0
    local bak; bak=$(mktemp) || return 0
    cp -p "$CONFIG" "$bak"
    # Блок masquerade: от строки «masquerade:» до следующего ключа верхнего уровня.
    awk -v dir="$NODEPAGE_DIR" '
        /^masquerade:/ { print "masquerade:\n  type: file\n  file:\n    dir: " dir; skip=1; done=1; next }
        skip && /^[^[:space:]#]/ { skip=0 }
        !skip { print }
        END { if (!done) print "\nmasquerade:\n  type: file\n  file:\n    dir: " dir }
    ' "$bak" > "$CONFIG.new" && cat "$CONFIG.new" > "$CONFIG"
    rm -f "$CONFIG.new"
    systemctl restart "$SERVICE" >/dev/null 2>&1
    sleep 2
    if ! systemctl is-active --quiet "$SERVICE"; then
        cat "$bak" > "$CONFIG"
        systemctl restart "$SERVICE" >/dev/null 2>&1
    fi
    rm -f "$bak"
}
