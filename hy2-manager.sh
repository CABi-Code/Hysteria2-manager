#!/bin/bash
# ================================================
# Hysteria 2 Manager
# Управление пользователями, статистика, IP-трекинг
# Сроки действия, защита от утечек
# ================================================

# Разрешаем симлинк, чтобы при запуске через /usr/local/bin/hy2-manager
# мы корректно нашли каталог с lib/. Без readlink -f скрипт пытался
# подгружать модули из /usr/local/bin/lib и все функции терялись.
_self="${BASH_SOURCE[0]}"
_resolved="$(readlink -f "$_self" 2>/dev/null || echo "$_self")"
SCRIPT_DIR="$(cd "$(dirname "$_resolved")" && pwd)"
unset _self _resolved

# === ВЕРСИЯ МЕНЕДЖЕРА ===
# Единый источник версии — файл VERSION в каталоге со скриптом. Так номер
# версии задаётся в одном месте и подставляется везде через $MANAGER_VERSION.
MANAGER_VERSION="$(cat "$SCRIPT_DIR/VERSION" 2>/dev/null | head -1 | tr -d '[:space:]')"
MANAGER_VERSION="${MANAGER_VERSION:-unknown}"

# === ЛОГИ ===
LOG_DIR="/var/log/hy2-manager"
LOG_FILE="$LOG_DIR/error.log"
mkdir -p "$LOG_DIR" 2>/dev/null || true
# stderr перенаправляем в лог-файл НИЖЕ — после загрузки модулей и проверки
# зависимостей (чтобы критичные ошибки старта были видны на экране).
#
# ВАЖНО: ранее stderr дублировался на экран через `exec 2> >(...)`
# (process substitution). Это ломало интерактив: промпт `read -p` пишется
# в stderr без перевода строки и застревал в построчном буфере подстановки —
# пользователь не видел ни «Enter для продолжения…», ни запроса
# подтверждения удаления и вводил вслепую. Теперь промпты печатаются в
# stdout (хелперы ask/pause в lib/config.sh), а stderr тихо уходит в лог.

# === ЗАГРУЗКА МОДУЛЕЙ ===
_required_libs=(config deps api traffic ip_tracking online expiry limits users cron migration node sub_links netprofile caddy diagnose devlimits publish rublock proxies protocols antiabuse perf cluster update tgbot tariffs yoomoney tgbot_client tgbot_admin tgbot_daemon tgbot_menu notify webapi freeplan demo report ruprobe health ui ui_users ui_devices ui_perf ui_protocols ui_network ui_settings ui_subscription)
for _lib in "${_required_libs[@]}"; do
    _libpath="$SCRIPT_DIR/lib/${_lib}.sh"
    if [ ! -f "$_libpath" ]; then
        echo "❌ Модуль не найден: $_libpath" >&2
        echo "   Переустановите менеджер:" >&2
        echo "   sudo bash <(curl -fsSL https://raw.githubusercontent.com/CABi-Code/Hysteria2-manager/main/install.sh)" >&2
        exit 1
    fi
    # shellcheck disable=SC1090
    source "$_libpath"
done
unset _required_libs _lib _libpath

# === ПРОВЕРКА ЗАВИСИМОСТЕЙ ===
check_deps
init_data_dir

# === ЛОГ stderr ===
# С этого момента ошибки (sed/systemctl/curl и т.п.) пишем в лог-файл, чтобы
# они не затирали интерактивный интерфейс. Промпты идут в stdout (ask/pause).
if [ -w "$LOG_DIR" ] || mkdir -p "$LOG_DIR" 2>/dev/null; then
    exec 2>>"$LOG_FILE"
fi

# === CLI АРГУМЕНТЫ ===

if [ "$1" = "--check-expiry" ]; then
    cron_lock check-expiry
    migrate_auth
    migrate_to_command_auth
    setup_stats_api
    check_expired_users
    # Напоминания шлёт отдельный крон --notify-sweep (каждые ~5 мин). Раньше sweep
    # звался и тут: на границе 6 часов оба крона (--check-expiry и --notify-sweep)
    # стартовали в одну минуту, два процесса bot_notify_sweep гонялись за
    # notify_state.dat и слали ОДНО напоминание дважды. Теперь тут не зовём.
    exit 0
fi

# Частый прогон только напоминаний (cron каждые ~5 мин): чтобы ловить пороги
# 30 мин / 1 час, недостижимые при 6-часовом --check-expiry.
if [ "$1" = "--notify-sweep" ]; then
    cron_lock notify-sweep
    bot_notify_sweep
    # Чужое устройство в подписке (docs/guide/SUB-ALERTS.md). Здесь, а не в
    # --collect: данные готовит сбор раз в полчаса, а сообщение должно уйти
    # ближайшим проходом бота, у которого уже есть и токен, и свой замок.
    notify_foreign_devices
    exit 0
fi

if [ "$1" = "--collect" ]; then
    cron_lock collect
    setup_stats_api
    collect_traffic          # Hysteria + Xray (VLESS/SS2022/Trojan) в общий учёт
    collect_ips
    journal_retention_ensure  # срок журнала: в нём связка «IP ↔ юзер» (P-79)
    authmap_trim       # живой маппинг user→IP: выбросить записи старше двух суток
    slotmap_trim       # карта занятых слотов: там нужна только последняя запись
    slotlast_trim      # когда слот занимали: без адреса, храним 30 дней
    collect_sub_ips    # IP по токенам подписки из access-лога Caddy
    # Перевыпущенный Caddy серт разложить по Trojan/TUIC/Hysteria2 (раз в ~60
    # дней; в остальные разы это две cmp и выход). Подписки перевыпустит
    # --cluster-sync, он ходит чаще.
    proto_sync_certs
    publish_ips        # разослать свежие IP по кластеру (видны на всех нодах)
    publish_subips     # разослать IP по токенам подписки
    publish_netday     # сеть ноды за сутки — для суточного отчёта (DAILY-REPORT.md)
    # Убитый на полуслове публикатор (systemctl stop, kill) оставляет свой
    # «файл.tmp.<pid>». Два часа — заведомо больше любой живой записи, так что
    # под метлу попадают только осиротевшие. См. docs/guide/MAINTENANCE.md.
    find "$DATA_DIR" "$WEBROOT" -name '*.tmp.*' -mmin +120 -delete 2>/dev/null
    # То же для временных каталогов забора данных пира (peer_pull).
    find "$PEERS_DIR" -maxdepth 1 -name '.pull.*' -mmin +120 -exec rm -rf {} + 2>/dev/null
    cron_done collect
    exit 0
fi

if [ "$1" = "--rates-tick" ]; then
    # Тик спидометра (systemd-таймер hy2-rates, раз в RATES_TICK_SEC): пересчёт
    # своей скорости + обмен с пирами. flock -n: если предыдущий тик ещё жив
    # (тормозящий API протокола), пропускаем — очередь тиков нам не нужна.
    cron_lock rates
    collect_rates
    # Межнодовый обмен скоростью реже сбора: локальный спидометр частит (5 с),
    # а тянуть rates у пиров каждые 5 с ради этого — лишний кластерный трафик.
    # Гейт по стенным часам (без файла-счётчика): каждый RATES_SYNC_EVERY-й тик.
    if [ "$(( ($(date +%s) / ${RATES_TICK_SEC:-5}) % ${RATES_SYNC_EVERY:-3} ))" -eq 0 ]; then
        cluster_rates_sync
    else
        publish_rates   # свою всё равно публикуем каждый тик (дешёвая копия файла)
    fi
    # Пер-IP раскладку тарифов держим свежей и здесь (раз в RATES_TICK_SEC=15с), а
    # не только в --online-sync (60с): иначе только что подключившийся клиент с
    # тарифом (особенно демо, тестирующий скорость сразу) до минуты крутится
    # НЕшейпимым в глобальном классе и спидтест показывает выше тарифа.
    # Идемпотентно и дёшево: reconcile трогает tc, только когда набор IP→тариф сменился.
    klimit_reconcile
    exit 0
fi

if [ "$1" = "--general-diagnose" ]; then
    general_diagnose
    exit 0
fi

if [ "$1" = "--cluster-sync" ]; then
    cron_lock cluster-sync
    # Периодический обмен ключами с пирами + пересборка подписок (cron).
    cluster_sync
    cron_done cluster-sync
    # Флаг полного перевыпуска мог остаться от гонки с фоновым проходом.
    [ -e "$SUB_DIRTY_FILE" ] && sub_refresh_bg
    exit 0
fi

if [ "$1" = "--sub-refresh" ]; then
    # Фоновый полный перевыпуск подписок после правки одного профиля
    # (sub_refresh_bg, lib/sub_links.sh). Один прогон за раз; флаг снимается ДО
    # прохода, поэтому правка, пришедшая во время него, даст ещё один проход.
    cron_lock sub-refresh
    while [ -e "$SUB_DIRTY_FILE" ]; do
        rm -f "$SUB_DIRTY_FILE"
        sub_refresh
    done
    exit 0
fi

if [ "$1" = "--self-update" ]; then
    # Обновить менеджер на ЭТОЙ ноде, без вопросов. Дёргается ручкой
    # /v1/cluster/update (сосед просит обновиться) и годится для крона.
    # Ставится только менеджер: данные, конфиг и Hysteria не трогаются.
    manager_update_silent
    exit $?
fi

if [ "$1" = "--cluster-update" ]; then
    # Попросить ВСЕХ соседей обновить у себя менеджер.
    cluster_update_peers
    exit $?
fi

if [ "$1" = "--ym-poll" ]; then
    cron_lock ym-poll
    # Оплаты ЮMoney: опрос истории операций по меткам ждущих счетов.
    # Клиент может не ждать — в счёте есть кнопка «Проверить оплату» (тот же код).
    ym_poll
    exit 0
fi

if [ "$1" = "--online-sync" ]; then
    cron_lock online-sync
    # Частый обмен онлайном + применение лимита устройств по кластеру (cron, 1 мин).
    setup_stats_api
    # Скрипт auth обновляется при старте меню и --check-expiry; после апгрейда
    # нода может сутками не открывать меню, а новые проверки профиля должны
    # заработать сразу. Переписываем только если в нём ещё нет новых правил.
    grep -q 'profile_allows' "$AUTH_SCRIPT" 2>/dev/null || migrate_to_command_auth
    migrate_device_limit    # на случай, если меню ещё не открывали после апгрейда
    migrate_caddy_api_prefix # /api/* без снятия префикса — Web API был мёртв снаружи
    migrate_caddy_bind_loopback # bind без 127.0.0.1 — dest REALITY был мёртв изнутри (P-136)
    migrate_caddy_nodepage  # корень 443 = нейтральная страница, а не текст про клиентов (P-165)
    nodepage_pad_ensure     # файл > 16 КБ для пробы из РФ (P-147)
    migrate_hy_masquerade   # маскарад Hysteria — своя страница, не чужой сайт (P-168)
    migrate_mptcp_off       # CVE-2026-98432: MPTCP off + свежий xray на каждой ноде (P-164)
    ip_privacy_ensure       # адреса клиентов — только хэшем, соль месяца (P-176)
    rates_timer_ensure      # таймер спидометра ставится сам после обновления ноды
    # TUIC-трафик считаем ЗДЕСЬ (раз в минуту): по дельтам соединений, иначе они
    # успеют закрыться между снимками. До cluster_online_sync — чтобы publish_stats
    # уже включил свежие байты. Xray/Hysteria учитываются в --collect (30 мин).
    declare -F proto_collect_tuic_traffic >/dev/null 2>&1 && proto_collect_tuic_traffic
    # Отложенный рестарт TUIC: состав юзеров мог смениться, а рвать сессии сразу
    # мы не стали (см. proto_tuic_apply). Дешёвый no-op, когда применять нечего.
    declare -F proto_tuic_apply >/dev/null 2>&1 && proto_tuic_apply
    cluster_online_sync
    # Бесплатный тариф: расход по окнам считается минутно — на этой ноде байты
    # видны сразу, а отключение по исчерпанию не должно ждать 30-мин сбора.
    freeplan_tick
    demo_tick           # выдохшиеся демо-профили: TTL в минутах, а не в сутках
    write_authlimits    # снимок для жёсткой проверки (работает и на одиночной ноде)
    klimit_sync_port    # перегенерировать лимит, если сменился порт ИЛИ набор протоколов (SHAPE-дрейф)
    klimit_reconcile    # разложить активные IP по тарифным классам скорости (tc)
    report_sample       # выборка скорости и здоровья пиров для суточного отчёта
    cron_done online-sync
    exit 0
fi

if [ "$1" = "--daily-report" ]; then
    # Суточный отчёт HTML-текстом в stdout; доставку настраивает оператор
    # (docs/guide/DAILY-REPORT.md). Замок — чтобы два прогона не съели один снимок.
    cron_lock daily-report
    setup_stats_api
    daily_report
    exit 0
fi

if [ "$1" = "--ruprobe" ]; then
    # Проба доступности из РФ (docs/guide/RU-PROBE.md): печатает «ключ\nHTML»
    # живого сообщения, пока инцидент открыт; доставку настраивает оператор.
    cron_lock ruprobe
    ruprobe_run
    exit 0
fi

if [ "$1" = "--watch" ]; then
    # Дозор кластера (docs/guide/NODE-HEALTH.md): «ключ\nHTML» живого сообщения,
    # пока в кластере подтверждённая неполадка; доставку настраивает оператор.
    cron_lock watch
    watch_run
    exit 0
fi

if [ "$1" = "--health" ]; then
    # Картина кластера одной командой, без меню: пусто и код 0 — всё в порядке.
    out=$(cluster_health_report)
    [ -z "$out" ] && { echo "💚 Неполадок не видно"; exit 0; }
    printf '%s\n' "$out"
    exit 1
fi

if [ "$1" = "--antiabuse" ]; then
    cron_lock antiabuse
    # Часовая коррекция балла анти-абуза + авто-жёсткая проверка (cron, 1 час).
    setup_stats_api
    abuse_correct
    exit 0
fi

if [ "$1" = "--bot-daemon" ]; then
    # Демон Telegram-бота (systemd-юнит hy2-bot.service). Работает без TTY:
    # long-polling Telegram API, самообслуживание клиентов + админ-действия.
    setup_stats_api
    tgbot_daemon
    exit 0
fi

# === ИНИЦИАЛИЗАЦИЯ ===
# Меню не повторяет работу крона. Миграции, снимок лимитов и правила скорости
# делает --online-sync каждые две минуты, сбор трафика и адресов — --collect раз
# в полчаса; открытие меню раньше прогоняло всё это заново и на слабом ядре
# стоило десятков секунд до первого кадра. Теперь шаг выполняется здесь, только
# если крон его давно не делал (нода без крона, свежая установка, крон встал) —
# об этом говорит отметка финиша режима (cron_done, lib/health.sh).
_cron_fresh() {   # режим минут -> 0, если режим отработал не раньше N минут назад
    [ -n "$(find "$DATA_DIR/.$1.done" -mmin "-$2" 2>/dev/null)" ]
}

migrate_auth
migrate_to_command_auth
if ! _cron_fresh online-sync 10; then
    migrate_device_limit        # старый device_limit -> общекластерный POOL_LIMIT
    migrate_caddy_api_prefix    # /api/* без снятия префикса — Web API был мёртв снаружи
    migrate_caddy_bind_loopback # bind без 127.0.0.1 — dest REALITY был мёртв изнутри (P-136)
    migrate_caddy_nodepage      # корень 443 = нейтральная страница, а не текст про клиентов (P-165)
    migrate_hy_masquerade       # маскарад Hysteria — своя страница, не чужой сайт (P-168)
    ip_privacy_ensure           # адреса клиентов — только хэшем, соль месяца (P-176)
    rates_timer_ensure          # таймер тика скорости (спидометр мини-аппа)
    write_authlimits            # снимок лимитов для скрипта аутентификации
    klimit_sync_port            # kernel-лимит: перегенерировать правила, если порт сменился
fi
setup_stats_api
# Свежие цифры трафика и адресов список пользователей (клавиша 2) собирает сам
# при входе; здесь — только если получасовой сбор не шёл дольше положенного.
if ! _cron_fresh collect 40; then
    collect_traffic
    journal_retention_ensure    # срок жизни журнала: в нём связки «IP ↔ юзер» (P-79)
    collect_ips
    collect_sub_ips
fi
check_expired_users
setup_cron

# Самовосстановление подписки: если она настроена, но Caddy лежит или его конфиг
# битый — открываем порты и пересобираем конфиг автоматически (без действий юзера).
if sub_enabled; then
    ensure_ports_open
    if ! systemctl is-active --quiet caddy 2>/dev/null \
       || ! caddy validate --config "$CADDYFILE" --adapter caddyfile &>/dev/null; then
        setup_caddy >/dev/null 2>&1
    fi
fi

# Самовосстановление доп. протоколов — только когда есть что восстанавливать:
# какой-то из положенных юнитов не работает (тот же список, что у самодиагноза).
# Раньше полная пересборка конфигов и проверка движков шла на каждом открытии.
if declare -F proto_any_enabled >/dev/null 2>&1 && proto_any_enabled; then
    while IFS='|' read -r _l _u; do
        systemctl is-active --quiet "$_u" 2>/dev/null && continue
        proto_bootstrap >/dev/null 2>&1 || true
        break
    done < <(health_units | grep -E '^(xray|tuic)\|')
fi

CACHED_IP=$(get_ip)
CACHED_PORT=$(get_port)
CACHED_OBFS=$(get_obfs_pass)
CACHED_SNI=$(get_sni)
refresh_online

# === ГЛАВНОЕ МЕНЮ ===

# Добавление пользователя (вынесено из цикла меню, чтобы главный цикл был читаем).
add_user_flow() {
    clear
    local USERNAME PASSWORD SCOPE EXP_DAYS EXP_DATE LINK
    ask USERNAME "  Имя пользователя (латиница, цифры, _): "
    [ -z "$USERNAME" ] && echo "  ❌ Имя не может быть пустым!" && sleep 2 && return

    if [[ ! "$USERNAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        echo "  ❌ Допустимы: латиница, цифры, _ и -"
        sleep 2
        return
    fi

    if is_reserved_username "$USERNAME"; then
        echo "  ❌ Имя '$USERNAME' зарезервировано (конфликт с YAML-ключами)"
        sleep 2
        return
    fi

    if db_user_exists "$USERNAME"; then
        echo "  ❌ $USERNAME уже существует!"
        sleep 2
        return
    fi

    if is_user_disabled "$USERNAME"; then
        echo "  ❌ $USERNAME существует (отключён). Включите или удалите."
        sleep 2
        return
    fi

    PASSWORD=$(pwgen -s 64 1)
    echo "  🔑 Сгенерирован 64-символьный пароль"

    db_add_user "$USERNAME" "$PASSWORD"

    if ! db_user_exists "$USERNAME"; then
        echo "  ❌ Ошибка! Пользователь не добавлен в базу."
        echo "  Проверьте $USERS_DB"
        sleep 3
        return
    fi

    echo "  ✅ Пользователь $USERNAME добавлен (применено сразу, без перезапуска)"

    # Локально или на весь кластер? (только если подписка/кластер настроены)
    if sub_enabled; then
        echo ""
        echo "  Где завести пользователя?"
        echo "    1. Только на этой ноде (по умолчанию)"
        echo "    2. На всех нодах кластера (появится на остальных автоматически)"
        ask SCOPE "  Выбор (1/2): "
        if [ "$SCOPE" = "2" ]; then
            cluster_share_user "$USERNAME"
            echo "  🌐 Помечен как кластерный. На других нодах появится в течение ~5 мин"
            echo "     (с собственным паролем там; в подписке соберутся ключи со всех нод)."
        fi
    fi

    ask EXP_DAYS "  Срок действия в днях от сегодня (Enter — без срока): "
    if [[ "$EXP_DAYS" =~ ^[0-9]+$ ]] && [ "$EXP_DAYS" -gt 0 ]; then
        EXP_DATE=$(days_to_date "$EXP_DAYS")
        if [ -n "$EXP_DATE" ]; then
            set_user_expiry "$USERNAME" "$EXP_DATE"
            echo "  ⏰ Срок действия: $EXP_DATE (через $EXP_DAYS дн.)"
        fi
    fi

    LINK=$(build_user_link "$USERNAME" "$PASSWORD" "$(link_host)" "$CACHED_PORT" "$CACHED_OBFS" "$CACHED_SNI")
    echo ""
    echo "  🔗 ГОТОВАЯ ССЫЛКА:"
    echo "  $LINK"
    echo ""
    echo "  💡 Hiddify, Nekobox, Streisand и т.д."
    echo "  ✅ Клиент может подключаться прямо сейчас."

    # Если настроена подписка — обновляем её и показываем единую ссылку,
    # которая соберёт ключи этого юзера со всех серверов кластера.
    if sub_enabled; then
        sub_refresh "$USERNAME"
        echo ""
        echo "  🌐 ССЫЛКА-ПОДПИСКА (все серверы, автообновление):"
        echo "  $(subscription_url "$USERNAME")"
        echo "  ℹ️  Заведите этого юзера тем же именем на других нодах —"
        echo "      их ключи появятся в этой подписке автоматически."
    fi
    pause "  Enter для возврата..."
}

main_need_clear=1
while true; do
    refresh_online

    active_count=$(get_active_users | grep -c '^' 2>/dev/null | tr -dc '0-9'); active_count=${active_count:-0}
    disabled_count=$(grep -c '^' "$DISABLED_FILE" 2>/dev/null | tr -dc '0-9'); disabled_count=${disabled_count:-0}
    total_count=$((active_count + disabled_count))
    online_count=$(echo "${CACHED_ONLINE:-{}}" | jq 'to_entries | map(select(.value > 0)) | length' 2>/dev/null | tr -dc '0-9')
    online_count=${online_count:-?}; [ -z "$online_count" ] && online_count="?"

    if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
        hy_status="💚 Работает"
    else
        hy_status="🔴 Остановлен"
    fi
    if systemctl is-enabled --quiet "$SERVICE" 2>/dev/null; then
        hy_autostart="автозапуск ✅"
    else
        hy_autostart="автозапуск ❌"
    fi

    # Рамка без правой границы на строках с данными: эмодзи/кириллица имеют
    # «плавающую» ширину в терминалах, и закрытый бокс всегда разъезжался.
    main_frame=$(
        # Экран описывает НОДУ, а не один протокол: порт Hysteria здесь больше
        # не выносится, его место — в карточке протокола. Все движки видны одной
        # строкой, чтобы менеджер не выглядел «только про Hysteria».
        case "$hy_status" in 💚*) hy_icon="💚" ;; *) hy_icon="🔴" ;; esac
        proto_line="HY2 $hy_icon"
        if declare -F proto_status_line >/dev/null 2>&1; then
            _pl=$(proto_status_line 2>/dev/null)
            [ -n "$_pl" ] && proto_line="$proto_line · $_pl"
        elif declare -F proto_any_enabled >/dev/null 2>&1 && proto_any_enabled; then
            proto_line="$proto_line · доп. протоколы включены"
        fi
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Менеджер ноды v${MANAGER_VERSION}"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Нода          : $(node_label) · $(node_host)"
        echo "  Адрес         : $CACHED_IP"
        echo "  Протоколы     : $proto_line"
        echo "  Пользователи  : $total_count (активных $active_count · онлайн $online_count)"
        if declare -F klimit_down >/dev/null && { [ "$(klimit_down)" -gt 0 ] || [ "$(klimit_up)" -gt 0 ]; } 2>/dev/null; then
            echo "  Лимит скорости: ↓$(klimit_down)/↑$(klimit_up) Мбит на клиента $(klimit_active && echo '💚' || echo '🔴 (не загружен!)')"
        fi
        if sub_enabled; then
            cluster_nodes=$(grep -c '^' "$CLUSTER_CONF" 2>/dev/null | tr -dc '0-9'); cluster_nodes=${cluster_nodes:-1}
            dev_limit=$(get_device_limit)
            [ "$dev_limit" -gt 0 ] 2>/dev/null && limit_str=" · лимит устройств $dev_limit" || limit_str=""
            echo "  Подписка      : 💚 нода «$(node_name)» · нод в кластере: $cluster_nodes$limit_str"
        else
            echo "  Подписка      : ⚪ не настроена (Настройки → 5)"
        fi
        if declare -F bot_enabled >/dev/null && bot_enabled; then
            echo "  Telegram-бот  : $(bot_running && echo '💚 работает' || echo '🔴 остановлен (Настройки → 6)')"
        fi
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        if is_restart_pending; then
            echo "  ⚠️  Есть изменения, ожидающие перезапуска Hysteria (Настройки → 2)"
        fi
        # Отчёт считаем ОДИН раз на кадр: баннер — это его число строк.
        _cl_report=$(cluster_health_report 2>/dev/null)
        [ -n "$_cl_report" ] && {
            echo "  🔴 Неполадок в кластере: $(grep -c . <<< "$_cl_report") — часть ключей может не работать у клиентов"
            sed 's/^/       · /' <<< "$_cl_report"
        }
        if declare -F manager_update_banner >/dev/null 2>&1; then
            _upd_banner=$(manager_update_banner 2>/dev/null)
            [ -n "$_upd_banner" ] && echo "  🔔 $_upd_banner — обновить: Настройки → 8"
        fi
        echo ""
        echo "  1. ➕ Добавить нового пользователя"
        echo "  2. 👥 Пользователи (статистика, IP, действия)"
        echo "  3. 🔗 Получить ссылку"
        echo "  4. ⚙  Настройки"
        sub_enabled && echo "  5. 🔄 Получить синхронизацию (локально)"
        echo "  6. 🌐 Web API для приложений $(webapi_enabled && echo '💚' || echo '⚪')"
        echo "  0. 🚪 Выход"
        echo ""
    )
    [ "$main_need_clear" = 1 ] && { clear; main_need_clear=0; }
    render_frame "$main_frame"

    # Одна клавиша = действие (без Enter). Нет нажатия за REFRESH_INTERVAL сек —
    # перерисовываем экран (обновление статуса/онлайна).
    printf '  Клавиша 1-6, 0 — выход (экран обновляется каждые %sс): ' "$REFRESH_INTERVAL"
    choice=$(read_key "$REFRESH_INTERVAL")

    case $choice in
        1)
            main_need_clear=1
            add_user_flow
            ;;

        2)
            main_need_clear=1
            collect_traffic
            collect_ips
            user_list_menu
            ;;

        3)
            main_need_clear=1
            get_link_menu
            ;;

        4)
            main_need_clear=1
            settings_menu
            ;;

        5)
            main_need_clear=1
            if sub_enabled; then
                cluster_sync_now
                pause "  Enter для возврата..."
            fi
            ;;

        6)
            main_need_clear=1
            webapi_menu
            ;;

        0|q|Q)
            echo ""
            echo "  👋 Выход..."
            exit 0
            ;;

        TIMEOUT|ENTER|ESC)
            # Нет ввода/Enter — просто обновляем экран
            ;;

        *)
            :   # неизвестная клавиша — тихо перерисуем
            ;;
    esac
done
