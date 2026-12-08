#!/bin/bash
# ================================================
# Диспетчер мутаций для hy2-webapi.py: единственная точка, через которую
# Web API меняет состояние менеджера. Сорсит lib/*.sh и вызывает ТЕ ЖЕ функции,
# что меню и Telegram-бот, — кластерная публикация, метки времени (LWW) и
# пересборка подписок происходят сами, без дублирования логики в питоне.
#
# Контракт с демоном:
#   • вызов: dispatch.sh <verb> [args...]; аргументы строго позиционные;
#   • stdout: ТОЛЬКО строки key=value (человеческий вывод lib-функций гасится);
#   • коды выхода: 0 ок · 2 объект не найден (404) · 3 конфликт состояния (409)
#     · 64 неизвестный verb/аргументы (bug в демоне) · 75 flock занят (503 busy,
#     EX_TEMPFAIL — «повторите позже») · прочее — ошибка (502);
#   • мутации сериализуются flock'ом ($DATA_DIR/.webapi.lock) — API-вызовы не
#     гоняются между собой (окно гонки с интерактивным меню остаётся, см. docs/guide/API.md).
#
# Безопасность: аргументы валидируются здесь ЗАНОВО (демон уже проверил — это
# второй барьер: никакой eval, только case по verb и позиционные параметры).
# ================================================
# Без set -e и set -u: lib-функции написаны в толерантном стиле (grep без
# совпадений в норме возвращает ненулевой код, опциональные позиционные
# аргументы читаются без :-) — ошибки контракта проверяются явно через || fail.
set -o pipefail

MANAGER_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT_DIR="$MANAGER_DIR"                       # его ждут lib-функции (пути до lib/)
MANAGER_VERSION="$(head -1 "$MANAGER_DIR/VERSION" 2>/dev/null | tr -d '[:space:]')"
LOG_DIR="/var/log/hy2-manager"                  # tgbot.sh читает при сорсинге
LOG_FILE="$LOG_DIR/error.log"

# Набор модулей НЕ дублируем: читаем тот же _required_libs из hy2-manager.sh,
# который парсит и install.sh (единственный источник правды). Своя копия списка
# уже разъезжалась: после разбиения subscription.sh на node/sub_links/... здесь
# остался source несуществующего файла, и demo-create отвечал sub_disabled.
# Интерактивные ui* демону не нужны — их пропускаем.
_libs=$(grep -oP '_required_libs=\(\K[^)]*' "$MANAGER_DIR/hy2-manager.sh" 2>/dev/null)
[ -n "$_libs" ] || { printf 'error=%s\nmessage=%s\n' 'libs_unknown' 'не удалось прочитать список модулей из hy2-manager.sh'; exit 1; }
for _lib in $_libs; do
    case "$_lib" in ui | ui_*) continue ;; esac
    [ -f "$MANAGER_DIR/lib/${_lib}.sh" ] || { printf 'error=%s\nmessage=%s\n' 'lib_missing' "модуль не найден: lib/${_lib}.sh"; exit 1; }
    # shellcheck disable=SC1090
    source "$MANAGER_DIR/lib/${_lib}.sh"
done
unset _libs _lib

fail() {   # exit_code api_code message
    printf 'error=%s\nmessage=%s\n' "$2" "$3"
    exit "$1"
}

valid_user()  { [[ "$1" =~ ^[A-Za-z0-9_-]{1,64}$ ]] || fail 64 bad_username "недопустимое имя пользователя"; }
valid_tgid()  { [[ "$1" =~ ^[0-9]{1,20}$ ]] || fail 64 bad_tg_id "недопустимый tg_id"; }
valid_num()   { [[ "$1" =~ ^[0-9]{1,7}$ ]] || fail 64 bad_number "ожидалось число"; }
# Со знаком: extend умеет и укорачивать срок (эскроу подарочных дней в мини-аппе).
valid_snum()  { [[ "$1" =~ ^-?[0-9]{1,7}$ ]] || fail 64 bad_number "ожидалось число"; }
valid_code()  { [[ "$1" =~ ^[A-Za-z0-9]{4,64}$ ]] || fail 64 bad_code "недопустимый код"; }
# Тариф пишется строкой «code|title|days|devices|prices|currencies|opts»: любой
# «|» или перевод строки в аргументе расщепил бы запись, поэтому проверяем здесь
# ещё раз, независимо от демона.
valid_tcode()       { [[ "$1" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || fail 64 bad_code "недопустимый код тарифа"; }
valid_ttitle()      { [ -n "$1" ] && [ ${#1} -le 64 ] && [[ "$1" != *"|"* ]] && [[ "$1" != *$'\n'* ]] || fail 64 bad_title "недопустимое название тарифа"; }
valid_tprices()     { [[ "$1" =~ ^[0-9]+([.][0-9]{1,2})?(/[0-9]+([.][0-9]{1,2})?)*$ ]] || fail 64 bad_price "недопустимая цена"; }
valid_tcurrencies() { [[ "$1" =~ ^[A-Z]{3}(/[A-Z]{3})*$ ]] || fail 64 bad_currency "недопустимая валюта"; }
valid_topts()       { [[ "$1" =~ ^[A-Za-z0-9=\;.]{0,128}$ ]] || fail 64 bad_options "недопустимые опции тарифа"; }
# Сервер в сетевом профиле — домен/IP ноды; он идёт в awk и в файл, поэтому
# форма строгая, как у имени профиля.
valid_server_host() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]{0,251}[A-Za-z0-9])?$ ]] || fail 64 bad_server "недопустимый адрес сервера"; }
valid_proto_csv()   { [ -z "$1" ] || [[ "$1" =~ ^(\*|([a-z0-9]+)(,[a-z0-9]+)*)$ ]] || fail 64 bad_protocols "недопустимый список протоколов"; }
valid_proxy_host()  { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]{0,251}[A-Za-z0-9])?$ ]] || fail 64 bad_proxy "недопустимый адрес прокси"; }
valid_login()       { [ ${#1} -le 128 ] && [[ "$1" != *"|"* ]] && [[ "$1" != *$'\n'* ]] || fail 64 bad_login "недопустимый логин"; }

# Мутации сериализуются между собой. -w 15: лучше отдать 503 busy (rc 75,
# демон добавит Retry-After), чем висеть вечно.
take_lock() {
    exec 200>"$DATA_DIR/.webapi.lock"
    flock -w 15 200 || fail 75 busy "менеджер занят, повторите позже"
}

verb="${1:-}"; shift || true

case "$verb" in

    provision)   # <user> → password=…, sub_url=…
        [ $# -eq 1 ] || fail 64 bad_args "provision <user>"
        valid_user "$1"
        take_lock
        # Ручка идемпотентная, и мини-апп зовёт её перед каждой выдачей доступа.
        # Уже заведённому юзеру перегенерация не нужна: sub_refresh правит
        # конфиги Xray/sing-box и РЕСТАРТУЕТ их (рвутся живые сессии платящих),
        # а весь блок занимает ~20 с — клиент отваливался по таймауту 5 с и
        # получал «сервер недоступен». Снятому с отключённых sub_refresh делает
        # сам enable_user внутри bot_provision_user.
        existed=0
        { db_user_exists "$1" || is_user_disabled "$1"; } && existed=1
        pass=$(bot_provision_user "$1") || fail 1 provision_failed "не удалось создать пользователя"
        [ -n "$pass" ] || fail 1 provision_failed "пустой пароль"
        if [ "$existed" = 0 ]; then
            write_authlimits >/dev/null 2>&1 || true
            sub_refresh "$1" >/dev/null 2>&1 || true
        fi
        printf 'password=%s\n' "$pass"
        if sub_enabled; then
            printf 'sub_url=%s\n' "$(subscription_url "$1")"
        fi
        ;;

    extend)      # <user> <days> → expiry=YYYY-MM-DD
        [ $# -eq 2 ] || fail 64 bad_args "extend <user> <days>"
        valid_user "$1"; valid_snum "$2"
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        new=$(bot_extend_user "$1" "$2") || fail 1 extend_failed "не удалось продлить"
        printf 'expiry=%s\n' "$new"
        ;;

    enable)      # <user>
        [ $# -eq 1 ] || fail 64 bad_args "enable <user>"
        valid_user "$1"
        take_lock
        if db_user_exists "$1"; then
            printf 'status=active\n'; exit 0    # уже включён — идемпотентно
        fi
        is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        # Код возврата lib-функций не контракт (см. disable ниже) — проверяем состояние.
        enable_user "$1" >/dev/null 2>&1
        db_user_exists "$1" || fail 1 enable_failed "не удалось включить"
        printf 'status=active\n'
        ;;

    disable)     # <user>
        [ $# -eq 1 ] || fail 64 bad_args "disable <user>"
        valid_user "$1"
        take_lock
        if is_user_disabled "$1"; then
            printf 'status=disabled\n'; exit 0  # уже выключен — идемпотентно
        fi
        db_user_exists "$1" || fail 2 user_not_found "пользователь не найден"
        # disable_user с «silent» всегда возвращает 1 (последним выполняется
        # проваленный [ silent != silent ]) — успех проверяем по состоянию базы.
        disable_user "$1" silent >/dev/null 2>&1
        is_user_disabled "$1" || fail 1 disable_failed "не удалось отключить"
        printf 'status=disabled\n'
        ;;

    set-limits)  # <user> <devices> <rate_mbps> [set|raise]  (hardcheck сохраняется)
        [ $# -ge 3 ] && [ $# -le 4 ] || fail 64 bad_args "set-limits <user> <devices> <rate> [set|raise]"
        valid_user "$1"; valid_num "$2"; valid_num "$3"
        _lmode="${4:-set}"
        case "$_lmode" in set|raise) ;; *) fail 64 bad_mode "mode: set|raise" ;; esac
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        if [ "$_lmode" = "raise" ]; then
            # Покупка/грант не понижает ручной лимит: берём максимум из
            # текущего и запрошенного. Понижает только явная продажа (set).
            _lcur=$(get_user_devices "$1")
            [ "${_lcur:-0}" -gt "${2:-0}" ] 2>/dev/null && set -- "$1" "$_lcur" "$3" "$4"
        fi
        set_user_limits "$1" "$2" "$(get_user_hardcheck "$1")" "" "$3" "$(get_user_prefer "$1")" >/dev/null 2>&1
        # Лимит изменился — в заголовках подписки меняются devices/free, даже
        # если ни одна ссылка не снята. Без этого кабинет и клиент показывали
        # бы старые числа до пятиминутного cluster_sync (P-202).
        declare -F sub_titles_refresh >/dev/null 2>&1 && sub_titles_refresh
        write_authlimits >/dev/null 2>&1 || true
        # Пересобрать kernel-лимит: гарантирует HTB-класс под назначенную скорость
        # (иначе тариф без совпадающего класса игнорируется klimit_reconcile) и
        # немедленно раскладывает пер-IP правила. Меню бота делает то же (ui.sh).
        klimit_apply "$(klimit_down)" "$(klimit_up)" >/dev/null 2>&1 || true
        printf 'devices=%s\nrate=%s\n' "$(get_user_devices "$1")" "$(get_user_rate "$1")"
        ;;

    set-prefer)  # <user> <«host/протокол»|-> — первый ключ подписки, «-» снять
        # Отдельно от set-limits намеренно: там пересборка kernel-лимитов и
        # снимок жёсткой проверки, к порядку ключей отношения не имеющие, а
        # вместе это уже несколько секунд — дольше, чем клиент ждёт ответ.
        [ $# -eq 2 ] || fail 64 bad_args "set-prefer <user> <host/протокол|->"
        valid_user "$1"
        _pref="$2"; [ "$_pref" = "-" ] && _pref=""
        [ -z "$_pref" ] || prefer_valid "$_pref" || fail 64 bad_prefer "prefer: «host/протокол» или «-»"
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        if [ "$_pref" != "$(get_user_prefer "$1")" ]; then
            set_user_prefer "$1" "$_pref" >/dev/null 2>&1
            # Порядок живёт в файле подписки: без пересборки клиент увидел бы
            # старый до ближайшего общего regen (десятки секунд на всех юзеров).
            regen_user_subscription "$1" >/dev/null 2>&1 || true
        fi
        printf 'prefer=%s\n' "$(get_user_prefer "$1")"
        ;;

    reset-subscription)  # <user> → sub_url=… (новая ссылка + новые ключи везде)
        [ $# -eq 1 ] || fail 64 bad_args "reset-subscription <user>"
        valid_user "$1"
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        sub_enabled || fail 3 sub_disabled "подписка на ноде не настроена"
        take_lock
        url=$(reset_subscription "$1") || fail 1 reset_failed "не удалось сбросить подписку"
        [ -n "$url" ] || fail 1 reset_failed "пустая ссылка после сброса"
        printf 'sub_url=%s\n' "$url"
        ;;

    network-state)  # <user> → server=…, slots=…, proxy=… (строки для Web API)
        [ $# -eq 1 ] || fail 64 bad_args "network-state <user>"
        valid_user "$1"
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        net_state_lines "$1"
        ;;

    net-select)  # <user> <host> <0|1>
        [ $# -eq 3 ] || fail 64 bad_args "net-select <user> <host> <0|1>"
        valid_user "$1"; valid_server_host "$2"
        case "$3" in 0|1) ;; *) fail 64 bad_enabled "ожидалось 0 или 1" ;; esac
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        if [ "$3" = 1 ]; then
            _amode=$(net_admin_mode "$1" "$2")
            _pol=$(net_server_policy "$2")
            if [ "$_amode" = block ]; then
                fail 3 server_blocked "сервер отключён для этого профиля"
            fi
            if [ "$_amode" != grant ] && [ "$_pol" = none ]; then
                fail 3 server_not_available "сервер не входит в профиль"
            fi
        fi
        # Политики/выданные серверы знают, занимает ли он слот. Мест нет —
        # это доменный отказ, а не «ошибка сервера»: кабинет покажет понятный
        # текст и предложит докупить слоты.
        if [ "$3" = 1 ] && net_server_counts_slot "$1" "$2" \
           && ! net_server_selected_raw "$1" "$2"; then
            _used=$(net_slots_used "$1"); _slots=$(net_slots_get "$1")
            [ "${_used:-0}" -ge "${_slots:-0}" ] 2>/dev/null \
                && fail 3 server_slot_limit "достигнут лимит добавленных серверов в профиль"
        fi
        _old_protos=$(net_client_protos "$1" "$2")
        net_client_set "$1" "$2" "$3" "$_old_protos" || fail 1 net_save_failed "не удалось сохранить выбор"
        net_enforce_slots "$1"
        net_order_prefer_sync "$1" >/dev/null 2>&1 || true
        proto_sync_users >/dev/null 2>&1 || true
        regen_user_subscription "$1" >/dev/null 2>&1 || true
        printf 'enabled=%s\n' "$(net_client_mode "$1" "$2")"
        ;;

    net-protocols)  # <user> <host> <csv|*>
        [ $# -eq 3 ] || fail 64 bad_args "net-protocols <user> <host> <csv>"
        valid_user "$1"; valid_server_host "$2"; valid_proto_csv "$3"
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        _csv=$(net_norm_protos "$3")
        _enabled=1; [ -z "$_csv" ] && _enabled=0
        net_client_set "$1" "$2" "$_enabled" "${_csv:-*}" || fail 1 net_save_failed "не удалось сохранить протоколы"
        net_order_prefer_sync "$1" >/dev/null 2>&1 || true
        proto_sync_users >/dev/null 2>&1 || true
        regen_user_subscription "$1" >/dev/null 2>&1 || true
        printf 'protocols=%s\n' "$(net_client_protos "$1" "$2")"
        ;;

    net-proxy)  # <user> <host> <via|direct> <socks5|http> <phost> <pport> <login> <0|1|-> [proto]
        [ $# -eq 8 ] || [ $# -eq 9 ] || fail 64 bad_args "net-proxy <user> <host> <mode> <type> <phost> <pport> <login> <enabled> [proto]"
        valid_user "$1"; valid_server_host "$2"
        case "$3" in via|direct) ;; *) fail 64 bad_mode "режим: via или direct" ;; esac
        case "$4" in socks5|http) ;; *) fail 64 bad_mode "тип: socks5 или http" ;; esac
        valid_proxy_host "$5"; valid_num "$6"; valid_login "$7"
        case "$8" in 0|1|-) ;; *) fail 64 bad_enabled "ожидалось 0, 1 или -" ;; esac
        [ $# -eq 9 ] && case "$9" in vless|vlessx|ss|trojan) ;; *) fail 64 bad_protocols "протокол: vless, vlessx, ss или trojan" ;; esac
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        _amode=$(net_admin_mode "$1" "$2"); _pol=$(net_server_policy "$2")
        [ "$_amode" = block ] && fail 3 server_blocked "сервер отключён для этого профиля"
        [ "$_amode" != grant ] && [ "$_pol" = none ] && fail 3 server_not_available "сервер не входит в профиль"
        take_lock
        _en=1; [ "$8" = 0 ] && _en=0
        # Пароль приходит в окружении, а не в argv: `ps` его не видит (P-196).
        net_proxy_set "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$_en" "${9:-}"
        case $? in
            0) ;;
            2) fail 3 private_proxy "адрес прокси ведёт во внутреннюю сеть — так нельзя" ;;
            3) fail 3 bad_protocol "у сервера нет такого Xray-протокола" ;;
            *) fail 1 proxy_failed "не удалось сохранить прокси" ;;
        esac
        # net_proxy_set уже пересобрал локальный конфиг Xray (hot apply).
        # Полный sub_refresh здесь гонял бы proto_sync_users второй раз и
        # перезапускал движки на каждый клик — клиент не дожидался ответа.
        declare -F regen_user_subscription >/dev/null && regen_user_subscription "$1" >/dev/null 2>&1 || true
        printf 'proxy=ok\n'
        ;;

    net-proxy-del)  # <user> <host> [proto]
        [ $# -eq 2 ] || [ $# -eq 3 ] || fail 64 bad_args "net-proxy-del <user> <host> [proto]"
        valid_user "$1"; valid_server_host "$2"
        [ $# -eq 3 ] && case "$3" in vless|vlessx|ss|trojan) ;; *) fail 64 bad_protocols "протокол: vless, vlessx, ss или trojan" ;; esac
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        net_proxy_del "$1" "$2" "${3:-}"
        declare -F regen_user_subscription >/dev/null && regen_user_subscription "$1" >/dev/null 2>&1 || true
        printf 'removed=1\n'
        ;;

    net-proxy-direct)  # <user> <id|-> <socks5|http> <phost> <pport> <login> <0|1> [pos]
        [ $# -eq 7 ] || [ $# -eq 8 ] || fail 64 bad_args "net-proxy-direct <user> <id|-> <type> <phost> <pport> <login> <enabled> [pos]"
        valid_user "$1"
        [ "$2" = "-" ] || valid_user "$2"
        case "$3" in socks5|http) ;; *) fail 64 bad_mode "тип: socks5 или http" ;; esac
        valid_proxy_host "$4"; valid_num "$5"; valid_login "$6"
        case "$7" in 0|1) ;; *) fail 64 bad_enabled "ожидалось 0 или 1" ;; esac
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        _id=""; [ "$2" = "-" ] || _id="$2"
        _pos="${8:-0}"
        _newid=$(net_proxy_direct_set "$1" "$_id" "$3" "$4" "$5" "$6" "$7" "$_pos")
        case $? in
            0) ;;
            2) fail 3 private_proxy "адрес прокси ведёт во внутреннюю сеть — так нельзя" ;;
            4) fail 3 proxy_limit "достигнут лимит прямых прокси (100)" ;;
            *) fail 1 proxy_failed "не удалось сохранить прокси" ;;
        esac
        # Прямой прокси — только строка подписки, конфиги движков не меняются.
        declare -F regen_user_subscription >/dev/null && regen_user_subscription "$1" >/dev/null 2>&1 || true
        printf 'proxy_id=%s\nproxies=%s\n' "$_newid" "$(net_proxy_direct_count "$1")"
        ;;

    net-proxies-order)  # <user> <id> [id...]
        [ $# -ge 2 ] || fail 64 bad_args "net-proxies-order <user> <id> [id...]"
        _user="$1"; shift
        valid_user "$_user"
        for _id in "$@"; do valid_user "$_id"; done
        db_user_exists "$_user" || is_user_disabled "$_user" || fail 2 user_not_found "пользователь не найден"
        take_lock
        net_proxy_direct_order "$_user" "$@" || fail 1 order_failed "не удалось сохранить порядок прокси"
        declare -F regen_user_subscription >/dev/null && regen_user_subscription "$_user" >/dev/null 2>&1 || true
        printf 'ordered=%s\n' "$#"
        ;;

    net-proxy-direct-del)  # <user> <id>
        [ $# -eq 2 ] || fail 64 bad_args "net-proxy-direct-del <user> <id>"
        valid_user "$1"; valid_user "$2"
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        net_proxy_direct_del "$1" "$2"
        declare -F regen_user_subscription >/dev/null && regen_user_subscription "$1" >/dev/null 2>&1 || true
        printf 'removed=1\n'
        ;;

    net-order)  # <user> <host> [host...]
        [ $# -ge 2 ] || fail 64 bad_args "net-order <user> <host> [host...]"
        _user="$1"; shift
        valid_user "$_user"
        for _h in "$@"; do valid_server_host "$_h"; done
        db_user_exists "$_user" || is_user_disabled "$_user" || fail 2 user_not_found "пользователь не найден"
        take_lock
        _before=$(net_selected_hosts "$_user" | sort | paste -sd, -)
        net_order_set "$_user" "$@" || fail 1 order_failed "не удалось сохранить порядок"
        _after=$(net_selected_hosts "$_user" | sort | paste -sd, -)
        # Порядок сам по себе не меняет состав клиентов Xray, если все
        # выбранные серверы остались выбранными. Не гоняем тяжёлый
        # proto_sync_users ради перестановки — иначе сохранение 20 секунд.
        [ "$_before" = "$_after" ] || proto_sync_users >/dev/null 2>&1 || true
        regen_user_subscription "$_user" >/dev/null 2>&1 || true
        printf 'ordered=%s\n' "$#"
        ;;

    set-server-slots)  # <user> <N>
        [ $# -eq 2 ] || fail 64 bad_args "set-server-slots <user> <N>"
        valid_user "$1"; valid_num "$2"
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        net_slots_set "$1" "$2" || fail 1 slots_failed "не удалось сохранить число слотов"
        net_enforce_slots "$1"
        # Подняли слоты — у пользователя мог появиться ещё один сервер по
        # умолчанию; подписка должна увидеть это сразу, а не через пять минут.
        declare -F sub_refresh >/dev/null && sub_refresh "$1" >/dev/null 2>&1 || true
        printf 'server_slots=%s\n' "$(net_slots_get "$1")"
        ;;

    erase)       # <user> — стереть ВСЕ следы человека (право на забвение)
        [ $# -eq 1 ] || fail 64 bad_args "erase <user>"
        valid_user "$1"
        take_lock
        # Профиля может уже не быть: стирают и остатки после обычного удаления.
        erase_user "$1" >/dev/null || fail 1 erase_failed "не удалось стереть следы"
        printf 'erased=1\n'
        ;;

    free-activate)  # <user> — подключить бесплатный тариф по кнопке
        [ $# -eq 1 ] || fail 64 bad_args "free-activate <user>"
        valid_user "$1"
        db_user_exists "$1" || is_user_disabled "$1" || fail 2 user_not_found "пользователь не найден"
        free_enabled || fail 3 free_disabled "бесплатный тариф не настроен"
        take_lock
        freeplan_activate "$1"
        case $? in
            0) printf 'state=%s\n' "$(freeplan_field "$1" 2)" ;;
            3) fail 3 subscription_active "платная подписка ещё действует" ;;
            4) fail 3 free_disabled "бесплатный тариф отключён для этого профиля" ;;
            *) fail 1 free_failed "не удалось подключить бесплатный тариф" ;;
        esac
        ;;

    traffic-refresh)  # → refreshed=1|0 — пересчитать трафик/активность сейчас
        [ $# -eq 0 ] || fail 64 bad_args "traffic-refresh"
        # Кулдаун общий на ноду: пересчёт глобальный (один проход по всем
        # юзерам), поэтому десяти спросившим подряд хватает одного прогона.
        _now=$(date +%s); _last=$(cat "$TRAFFIC_REFRESH_TS" 2>/dev/null)
        [[ "$_last" =~ ^[0-9]+$ ]] || _last=0
        if [ $(( _now - _last )) -lt "$TRAFFIC_REFRESH_MIN_SEC" ]; then
            printf 'refreshed=0\n'
            exit 0
        fi
        # Блокировка НЕ ждущая: пересчёт уже идёт (или занята мутация) — молча
        # отвечаем refreshed=0. Ждать нельзя: страница спрашивает каждые
        # несколько секунд, очередь из ждунов дороже, чем чуть менее свежие цифры.
        exec 200>"$DATA_DIR/.webapi.lock"
        flock -n 200 || { printf 'refreshed=0\n'; exit 0; }
        printf '%s' "$_now" > "$TRAFFIC_REFRESH_TS"
        # Только collect_activity: он даёт и свежий кумулятив (расход демо и
        # free-плана), и флаг active — то самое «в сети». Спидометр (collect_rates)
        # сюда не берём: его тик и так идёт каждые RATES_TICK_SEC, а лишний
        # опрос API протоколов удваивает цену запроса. Ошибку глотаем:
        # свежесть не важнее доступности.
        collect_activity >/dev/null 2>&1 || true
        printf 'refreshed=1\n'
        ;;

    demo-create)  # → user=… sub_url=… expires=… cap=… rate=…
        [ $# -eq 0 ] || fail 64 bad_args "demo-create"
        sub_enabled || fail 3 sub_disabled "подписка на ноде не настроена"
        take_lock
        # Потолок живых демо (DEMO_MAX_ACTIVE) — не поломка, а сработавшая
        # защита от фарма: отдаём 3 (конфликт состояния → 409 у Web API), чтобы
        # код demo_capacity дошёл до гостя и тот увидел «попробуйте позже», а не
        # «ошибка менеджера».
        out=$(demo_create) || {
            [ $? -eq 2 ] && fail 3 demo_capacity "демо сейчас все заняты, попробуйте позже"
            fail 1 demo_failed "не удалось выдать демо"
        }
        [ -n "$out" ] || fail 1 demo_failed "пустой ответ demo_create"
        printf '%s\n' "$out"
        ;;

    demo-promote)  # <user> → sub_url=… (демо становится обычным профилем, ссылка та же)
        [ $# -eq 1 ] || fail 64 bad_args "demo-promote <user>"
        valid_user "$1"
        take_lock
        demo_promote "$1"; rc=$?
        case "$rc" in
            0) ;;
            2) fail 2 demo_not_found "демо не найдено или уже стёрто" ;;
            3) fail 3 demo_remote "демо выдано на другой ноде" ;;
            *) fail 1 promote_failed "не удалось повысить демо" ;;
        esac
        printf 'sub_url=%s\n' "$(subscription_url "$1")"
        ;;

    tg-bind)     # <tg_id> <user> [replace]
        # replace — перенести привязку с другого профиля этого же человека
        # (потребитель объединил два его доступа в один). Без флага чужую
        # привязку не трогаем: молча переписать её значит угнать уведомления.
        [ $# -ge 2 ] && [ $# -le 3 ] || fail 64 bad_args "tg-bind <tg_id> <user> [replace]"
        valid_tgid "$1"; valid_user "$2"
        db_user_exists "$2" || is_user_disabled "$2" || fail 2 user_not_found "пользователь не найден"
        take_lock
        existing=$(tg_bound_user "$1" || true)
        if [ -n "$existing" ] && [ "$existing" != "$2" ] && [ "${3:-}" != replace ]; then
            fail 3 already_bound "tg_id уже привязан к другому пользователю"
        fi
        tg_bind "$1" "$2" >/dev/null 2>&1
        printf 'bound=1\n'
        ;;

    redeem)      # <code> [tg_id] → username=… (код одноразовый — гасится)
        [ $# -ge 1 ] && [ $# -le 2 ] || fail 64 bad_args "redeem <code> [tg_id]"
        valid_code "$1"
        [ $# -eq 2 ] && valid_tgid "$2"
        take_lock
        user=$(bot_code_lookup "$1" || true)
        [ -n "$user" ] || fail 2 code_invalid "код не найден или истёк"
        if [ $# -eq 2 ]; then
            existing=$(tg_bound_user "$2" || true)
            if [ -n "$existing" ] && [ "$existing" != "$user" ]; then
                fail 3 already_bound "tg_id уже привязан к другому пользователю"
            fi
            tg_bind "$2" "$user" >/dev/null 2>&1
        fi
        printf 'username=%s\n' "$user"
        ;;

    user-links)  # <user> → link=hysteria2://… (read-verb: сборка ссылки требует
                 # config.yaml/get_ip — оставляем её родным lib-функциям)
        [ $# -eq 1 ] || fail 64 bad_args "user-links <user>"
        valid_user "$1"
        pass=$(get_user_password "$1" || true)
        [ -z "$pass" ] && pass=$(get_disabled_password "$1" || true)
        [ -n "$pass" ] || fail 2 user_not_found "пользователь не найден"
        printf 'link=%s\n' "$(build_user_link "$1" "$pass")"
        ;;

    user-all-links)  # <user> → link=<uri> построчно (все протоколы + все ноды
                     # кластера). Read-verb: сборка ссылок требует config/get_ip.
        [ $# -eq 1 ] || fail 64 bad_args "user-all-links <user>"
        valid_user "$1"
        # Печатаем по строке «link=<uri>»: контракт stdout = key=value,
        # демон читает повторяющийся ключ как список (run_dispatch_lines).
        while IFS= read -r _uri; do
            [ -n "$_uri" ] && printf 'link=%s\n' "$_uri"
        done < <(build_user_all_links "$1")
        ;;

    link-add)  # <user> [devices] [tg_id] [kind] → token=… (новая ссылка)
        [ $# -ge 1 ] && [ $# -le 4 ] || fail 64 bad_args "link-add <user> [devices] [tg_id] [kind]"
        valid_user "$1"
        _ldev="${2:-1}"; _ltg="${3:-}"; _lkind="${4:-device}"
        valid_num "$_ldev" || fail 64 bad_devices "devices: целое"
        [ "$_ldev" -ge 1 ] 2>/dev/null || fail 64 bad_devices "devices: целое ≥ 1"
        [ -z "$_ltg" ] || valid_num "$_ltg" || fail 64 bad_tg_id "tg_id: целое или пусто"
        case "$_lkind" in owner|device|family) ;; *) fail 64 bad_kind "kind: owner|device|family" ;; esac
        db_user_exists "$1" || fail 2 user_not_found "пользователь не найден"
        sub_enabled || fail 3 sub_disabled "подписка на ноде не настроена"
        take_lock
        tok=$(sub_link_add "$1" "$_ldev" "$_ltg" "$_lkind") \
            || fail 3 links_exhausted "нет свободных устройств для новой ссылки"
        [ -n "$tok" ] || fail 3 links_exhausted "нет свободных устройств для новой ссылки"
        # Только этот юзер: полный sub_refresh перебирает всех и занимает
        # десятки секунд, а кнопке в мини-аппе надо ответить сразу.
        regen_user_subscription "$1" >/dev/null 2>&1 || true
        publish_subtokens >/dev/null 2>&1 || true
        sub_titles_refresh
        declare -F cluster_nudge_peers >/dev/null 2>&1 && cluster_nudge_peers
        printf 'token=%s\n' "$tok"
        ;;

    link-set)  # <user> <token> [devices] [tg_id] [kind] — параметры ссылки
        [ $# -ge 2 ] && [ $# -le 5 ] || fail 64 bad_args "link-set <user> <token> [devices] [tg_id] [kind]"
        valid_user "$1"; valid_token "$2" || fail 64 bad_token "token: латиница/цифры/_-"
        _ldev="${3:-}"; _ltg="${4:-}"; _lkind="${5:-}"
        if [ -n "$_ldev" ]; then
            valid_num "$_ldev" || fail 64 bad_devices "devices: целое"
            [ "$_ldev" -ge 1 ] 2>/dev/null || fail 64 bad_devices "devices: целое ≥ 1"
        fi
        [ -z "$_ltg" ] || valid_num "$_ltg" || fail 64 bad_tg_id "tg_id: целое или пусто"
        if [ -n "$_lkind" ]; then
            case "$_lkind" in owner|device|family) ;; *) fail 64 bad_kind "kind: owner|device|family" ;; esac
        fi
        db_user_exists "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        sub_link_set_meta "$1" "$2" "$_ldev" "$_ltg" "$_lkind"
        case $? in
            0) : ;;
            2) fail 2 link_not_found "ссылка не найдена" ;;
            *) fail 3 links_exhausted "не влезает в свободные устройства" ;;
        esac
        write_slotpass_db >/dev/null 2>&1 || true
        publish_subtokens >/dev/null 2>&1 || true
        sub_titles_refresh
        declare -F cluster_nudge_peers >/dev/null 2>&1 && cluster_nudge_peers
        printf 'token=%s\n' "$2"
        ;;

    ips-forget)  # <user> — забыть адреса старше активного окна (просьба самого юзера)
        # Свежие записи не трогаем намеренно: на них стоит счёт устройств и
        # пер-IP шейпинг, и «забыть» стало бы кнопкой снятия лимита. Подробности
        # и границы — в комментарии ips_forget (lib/ip_tracking.sh).
        [ $# -eq 1 ] || fail 64 bad_args "ips-forget <user>"
        valid_user "$1"
        db_user_exists "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        res=$(ips_forget "$1") || fail 1 forget_failed "не удалось переписать файл адресов"
        # Публикация: соседи получат подрезанную копию ближайшей синхронизацией,
        # иначе их копия так и осталась бы с уже забытыми адресами.
        publish_ips >/dev/null 2>&1 || true
        # И объявляем просьбу кластеру: у СОСЕДЕЙ свои файлы адресов, наша
        # подрезка их не касается. Без объявления копия соседа доживала свой
        # срок и возвращалась к нам синхронизацией — человек нажимал «удалить»,
        # а данные оставались (cluster_apply_ipforget в lib/cluster.sh).
        declare -F ipforget_mark >/dev/null 2>&1 && ipforget_mark "$1" || true
        printf 'removed=%s\nleft=%s\n' "${res%%|*}" "${res##*|}"
        ;;

    apps-forget)  # <user> — забыть, чем скачивали подписку (просьба самого юзера)
        # Здесь, в отличие от ips-forget, удаляем ВСЁ: на этих записях не стоит
        # ничего — ни лимит устройств, ни шейпинг, ни анти-абуз. Разбор границы
        # «что удалять можно» — в комментарии apps_forget (lib/ip_tracking.sh).
        [ $# -eq 1 ] || fail 64 bad_args "apps-forget <user>"
        valid_user "$1"
        db_user_exists "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        res=$(apps_forget "$1") || fail 1 forget_failed "не удалось переписать файл"
        # Та же просьба покрывает и записи об устройствах: cluster_apply_ipforget
        # зовёт у соседей обе чистки разом.
        declare -F ipforget_mark >/dev/null 2>&1 && ipforget_mark "$1" || true
        printf 'removed=%s\n' "$res"
        ;;

    link-del)  # <user> <token> (основную ссылку снять нельзя)
        [ $# -eq 2 ] || fail 64 bad_args "link-del <user> <token>"
        valid_user "$1"; valid_token "$2" || fail 64 bad_token "token: латиница/цифры/_-"
        db_user_exists "$1" || fail 2 user_not_found "пользователь не найден"
        take_lock
        sub_link_remove "$1" "$2"
        case $? in
            0) : ;;
            2) fail 3 link_primary "основную ссылку снять нельзя" ;;
            *) fail 2 link_not_found "ссылка не найдена" ;;
        esac
        regen_user_subscription "$1" >/dev/null 2>&1 || true
        publish_subtokens >/dev/null 2>&1 || true
        sub_titles_refresh
        declare -F cluster_nudge_peers >/dev/null 2>&1 && cluster_nudge_peers
        printf 'removed=%s\n' "$2"
        ;;

    tariff-set)  # <code> <title> <days> <devices> <prices> <currencies> <options>
                 # Upsert: существующий правим НА МЕСТЕ (позиция в витрине —
                 # часть каталога), новый дописываем в конец. Бота не
                 # рестартуем: tariff_list читает файл на каждом обращении.
        [ $# -eq 7 ] || fail 64 bad_args "tariff-set <code> <title> <days> <devices> <prices> <currencies> <options>"
        valid_tcode "$1"; valid_ttitle "$2"; valid_num "$3"; valid_num "$4"
        valid_tprices "$5"; valid_tcurrencies "$6"; valid_topts "$7"
        take_lock
        if [ -n "$(tariff_get "$1")" ]; then
            # force_opts: пустые опции от API означают «опций нет», а не
            # «оставь как было» (иначе снять лимиты снаружи было бы нельзя).
            tariff_update "$1" "$1" "$2" "$3" "$4" "$5" "$6" "$7" force_opts \
                || fail 1 tariff_write_failed "не удалось записать тариф"
        else
            tariff_add "$1" "$2" "$3" "$4" "$5" "$6" "$7" \
                || fail 1 tariff_write_failed "не удалось записать тариф"
        fi
        printf 'code=%s\n' "$1"
        ;;

    tariff-del)  # <code>
        [ $# -eq 1 ] || fail 64 bad_args "tariff-del <code>"
        valid_tcode "$1"
        take_lock
        [ -n "$(tariff_get "$1")" ] || fail 2 tariff_not_found "тариф не найден"
        tariff_del "$1"
        printf 'code=%s\n' "$1"
        ;;

    tariff-move) # <code> <up|down|позиция>
        [ $# -eq 2 ] || fail 64 bad_args "tariff-move <code> <up|down|N>"
        valid_tcode "$1"
        take_lock
        [ -n "$(tariff_get "$1")" ] || fail 2 tariff_not_found "тариф не найден"
        case "$2" in
            up|down) tariff_move "$1" "$2" || fail 3 tariff_at_edge "тариф уже с краю" ;;
            [0-9]|[0-9][0-9]|[0-9][0-9][0-9])
                tariff_move_to "$1" "$2" || fail 3 tariff_move_failed "не удалось переместить" ;;
            *) fail 64 bad_args "направление: up, down или номер позиции" ;;
        esac
        printf 'code=%s\n' "$1"
        ;;

    pricing-set) # <fixed|rate> <rub_per_star> — режим звёздной цены (bot.conf)
        [ $# -eq 2 ] || fail 64 bad_args "pricing-set <fixed|rate> <rub_per_star>"
        case "$1" in fixed | rate) ;; *) fail 64 bad_args "режим: fixed или rate" ;; esac
        [[ "$2" =~ ^[0-9]+([.][0-9]+)?$ ]] || fail 64 bad_number "курс — число"
        awk -v r="$2" 'BEGIN{exit !(r+0>0)}' || fail 64 bad_number "курс — число больше нуля"
        take_lock
        bot_set STARS_MODE "$1"
        bot_set STARS_RUB_PER_STAR "$2"
        printf 'stars_mode=%s\nrub_per_star=%s\n' "$1" "$2"
        ;;

    cluster-nudge)  # сосед просит синхронизироваться сейчас, не ждать крона
        # Замок НЕ берём и результата не ждём: синхронизация идёт минуты, а
        # вызывающая сторона — соседняя нода в момент чужой оплаты. Если
        # прогон уже идёт, cron_lock внутри просто пропустит этот тик, и это
        # правильный ответ («уже синхронизируюсь»).
        setsid nohup "$MANAGER_DIR/hy2-manager.sh" --cluster-sync >/dev/null 2>&1 &
        printf 'accepted=1\n'
        ;;

    cluster-update)  # сосед просит обновить у себя менеджер (только менеджер)
        # Данные, конфиг, сертификаты и Hysteria не трогаются — install.sh
        # запускается в режиме manager_only и другого режима удалённо не знает.
        manager_update_silent || fail 69 update_failed "не удалось скачать установщик"
        printf 'accepted=1\nversion_before=%s\n' "$(cat "$MANAGER_DIR/VERSION" 2>/dev/null)"
        ;;

    *)
        fail 64 unknown_verb "неизвестная команда: ${verb:-<пусто>}"
        ;;
esac
