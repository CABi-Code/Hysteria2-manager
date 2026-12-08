#!/bin/bash
# ================================================
# Конфигурация и чтение данных из config.yaml
# ================================================

# UTF-8 локаль нужна, чтобы ${#str} считал символы (а не байты) — иначе
# выравнивание таблицы «плывёт» на эмодзи и кириллице. Выбираем доступную.
if [ -z "${LC_ALL:-}" ] || ! printf '%s' "$LC_ALL" | grep -qi 'utf-\?8'; then
    if locale -a 2>/dev/null | grep -qiE '^C\.utf-?8$'; then
        export LC_ALL=C.UTF-8
    elif locale -a 2>/dev/null | grep -qiE '^en_US\.utf-?8$'; then
        export LC_ALL=en_US.UTF-8
    fi
fi

# HY2M_CONFIG / HY2M_DATA_DIR / HY2M_WEBROOT позволяют запустить менеджер и его
# инструменты (webapi/dispatch.sh, тесты) на фикстурном наборе данных, не трогая
# боевые файлы. В обычной работе env не заданы — пути прежние.
CONFIG="${HY2M_CONFIG:-/etc/hysteria/config.yaml}"
SERVICE="hysteria-server.service"
DATA_DIR="${HY2M_DATA_DIR:-/etc/hysteria/manager}"
STATS_FILE="$DATA_DIR/stats.dat"
IPS_FILE="$DATA_DIR/ips.dat"
EXPIRY_FILE="$DATA_DIR/expiry.dat"
# Когда срок действия юзера был выставлен (user|unixts) — для разрешения
# конфликтов при синхронизации срока по кластеру: «последнее изменение выигрывает».
EXPIRY_TS_FILE="$DATA_DIR/expiry_ts.dat"
DISABLED_FILE="$DATA_DIR/disabled.dat"
LAST_LOG_TS="$DATA_DIR/last_log_ts"
API_SECRET_FILE="$DATA_DIR/api_secret"
# Текущая скорость (B/s) за последний интервал сбора и метка времени этого интервала
SPEED_FILE="$DATA_DIR/speed.dat"
SPEED_TS_FILE="$DATA_DIR/speed_ts"
# Учёт АКТИВНОГО трафика для жёсткой проверки (см. collect_activity в traffic.sh).
# ACTIVITY_FILE «user|active|active_since|rate»: активен ли юзер на ЭТОЙ ноде
# ПРЯМО СЕЙЧАС (скорость за последнюю минуту ≥ порога — реальное использование,
# а не пинг/keepalive) и с какого момента идёт активная серия (active_since — по
# нему выбираем «первую» активную ноду). ACTIVITY_PREV_FILE «user|cum|ts» —
# прошлый снимок кумулятивного трафика (для расчёта скорости за минуту).
ACTIVITY_FILE="$DATA_DIR/activity.dat"
ACTIVITY_PREV_FILE="$DATA_DIR/activity_prev.dat"
# Спидометр мини-аппа: «скорость прямо сейчас» отдельно от минутного
# collect_activity. RATES_FILE «user|bps|ts» пересчитывается таймером каждые
# RATES_TICK_SEC секунд и публикуется пирам (см. collect_rates в traffic.sh).
# RATES_PREV_FILE «user|cum|ts» — прошлый снимок кумулятива для дельты.
RATES_FILE="$DATA_DIR/rates.dat"
RATES_PREV_FILE="$DATA_DIR/rates_prev.dat"
# Каденс тика. Был 5 с — чтобы спидометр мини-аппа получал плавный ряд выборок
# (идея 17: стрелка идёт по таймлайну, а не прыгает раз в 15 с). Цена оценивалась
# в ~9% ядра; замер на боевой ноде 1 vCPU показал **~19%** — второй потребитель
# после крона (P-119). Тик — не «один проход awk»: это отдельный процесс, который
# сорсит все модули и опрашивает API протоколов, ~1000 форков на прогон.
# 15 с возвращают ноде ~13% ядра; ряд выборок спидометр сглаживает сам.
# Увеличьте ещё, если нода тесная. МЕЖНОДОВЫЙ обмен скоростью от этого НЕ
# страдает — см. RATES_SYNC_EVERY.
# Тик спидометра. 15 с на 1-ядерной ноде стоили ~5 с wall и ~1,8 с CPU на
# КАЖДЫЙ тик (запуск менеджера + два API движков + jq/awk) — это заметная
# доля единственного ядра, а на пиках QUIC как раз оно и нужно. 30 с вдвое
# дешевле; спидометр в кабинете обновляется реже, но не врёт.
RATES_TICK_SEC="${RATES_TICK_SEC:-30}"
# Раз во сколько тиков стягивать скорость пиров (cluster_rates_sync). Делитель
# держит межнодовый gossip на ~15 с независимо от локального каденса: при тике 5 с
# он был 3, при 15 с достаточно 1. Кластеру ничего не прибавилось — те же ~15 с,
# что и раньше. Свою скорость публикуем в любом случае: cluster_rates_sync
# начинается с publish_rates, а на негейченном тике его зовут отдельно.
RATES_SYNC_EVERY="${RATES_SYNC_EVERY:-1}"
# Пересчёт «по запросу» (webapi verb traffic-refresh): страница веб-аппа просит
# свежие цифры чаще, чем тикают таймеры. Чаще этого не пересчитываем — опрос
# API протоколов стоит ~0.5 c, а один пересчёт всё равно общий для всех, кто
# спросил. Файл метки — TRAFFIC_REFRESH_TS.
TRAFFIC_REFRESH_MIN_SEC="${TRAFFIC_REFRESH_MIN_SEC:-3}"
TRAFFIC_REFRESH_TS="$DATA_DIR/traffic_refresh.ts"
# Порог «активного» трафика (байт/сек, усреднённо за последнюю минуту). Всё, что
# НИЖЕ порога, считаем фоном (пинги/keepalive/health-check) и НЕ обрезаем жёсткой
# проверкой. 4096 B/s ≈ 240 KiB за минуту — этого не набрать пингами, но легко
# набирает реальный сёрфинг/стриминг. Тюнится через env ACTIVITY_THRESHOLD_BPS.
ACTIVITY_THRESHOLD_BPS="${ACTIVITY_THRESHOLD_BPS:-4096}"
# ---- Анти-абуз: авто-жёсткая проверка по ОДНОВРЕМЕННОМУ активному трафику ----
# Копим «балл абуза» (0..100), когда подписка РЕАЛЬНО используется (скорость за
# минуту ≥ порога) сразу на БОЛЬШЕМ числе нод, чем разрешено устройств. Балл сам
# угасает; при превышении порога на время включается жёсткая проверка. См.
# lib/antiabuse.sh. ABUSE_FILE (синхронизируется по кластеру):
#   «user|score|updated_ts|auto_hc_until|peak_active|viol_minutes».
# ABUSE_OBS_FILE — локальные наблюдения текущего часа (сброс при коррекции):
#   «user|viol_minutes|samples|excess_sum|peak_active|peak_conn».
ABUSE_FILE="$DATA_DIR/abuse.dat"
ABUSE_OBS_FILE="$DATA_DIR/abuse_obs.dat"
# Пороги/веса анти-абуза (тюнятся через env). HIGH — балл, с которого включается
# авто-жёсткая проверка; DECAY_PER_HOUR — на сколько балл угасает за час без
# нарушений; VIOL_WEIGHT/HOURLY_CAP — вклад нарушений за час (макс. за час);
# AUTO_HC_HOURS — на сколько часов взводится авто-жёсткая проверка при превышении.
ABUSE_SCORE_HIGH="${ABUSE_SCORE_HIGH:-60}"
ABUSE_SCORE_LOW="${ABUSE_SCORE_LOW:-25}"
ABUSE_DECAY_PER_HOUR="${ABUSE_DECAY_PER_HOUR:-10}"
ABUSE_VIOL_WEIGHT="${ABUSE_VIOL_WEIGHT:-40}"
ABUSE_HOURLY_CAP="${ABUSE_HOURLY_CAP:-35}"
ABUSE_AUTO_HC_HOURS="${ABUSE_AUTO_HC_HOURS:-6}"
# Маркер «есть изменения конфига, ожидающие перезапуска Hysteria».
# Используется только для правок, которые реально требуют рестарта (порт,
# SNI и т.п.). Управление пользователями работает БЕЗ перезапуска — см. ниже.
RESTART_PENDING_FILE="$DATA_DIR/restart_pending"
# База пользователей для внешней аутентификации (auth.type: command).
# Формат строки: «username:password». Hysteria дергает AUTH_SCRIPT на каждое
# подключение и проверяет пару по этому файлу — поэтому добавление/удаление
# пользователя применяется МГНОВЕННО, без рестарта сервера.
USERS_DB="$DATA_DIR/users.db"
AUTH_SCRIPT="$DATA_DIR/hysteria-auth.sh"

# ====================== ПОДПИСКА / КЛАСТЕР ======================
# Единая подписка: клиент добавляет ссылку https://<домен>/sub/<token>, а нода
# отдаёт base64-список всех ключей hysteria2:// этого юзера со всех серверов
# кластера. Раздаёт статику Caddy (авто-HTTPS), менеджер лишь перегенерирует
# файлы. См. lib/sub_links.sh и lib/cluster.sh.
NODE_CONF="$DATA_DIR/node.conf"            # NODE_NAME / NODE_HOST(домен) / WEBROOT
CLUSTER_CONF="$DATA_DIR/cluster.conf"      # реестр пиров: строки «name|host»
CLUSTER_SECRET_FILE="$DATA_DIR/cluster.secret"  # токен ЭТОЙ ноды для кластера (chmod 600)
# Исключённые из кластера ноды: строки «host|ts» (tombstone, LWW по ts). Нода,
# которую убрали «на всех», остаётся здесь навсегда: иначе gossip вернул бы её
# из чужого peers.list на следующей синхронизации. Снять запись можно только
# осознанным повторным добавлением пира (join/«добавить вручную»). См.
# cluster_remove_peer_global / cluster_apply_removed в lib/cluster.sh.
CLUSTER_REMOVED_FILE="$DATA_DIR/cluster.removed"
# Маркер «эту ноду исключили из кластера». Пока он есть, своего кластерного
# токена у ноды нет: cluster_secret() возвращает пусто, Caddy не принимает
# старый общий секрет, синхронизация не идёт. Снимается только новым join.
CLUSTER_KICK_FILE="$DATA_DIR/cluster.kicked"
SUBTOKENS_DB="$DATA_DIR/subtokens.db"      # «user:token» — секрет подписки юзера
# Параметры ссылки: «user|token|devices|tg_id|kind|ts». devices — сколько
# устройств закреплено за ссылкой, tg_id — кому она выдана (пусто — никому),
# kind — owner|device|family, ts — LWW для кластера. Отдельный файл, чтобы не
# менять формат subtokens.db, который читают все ноды и Web API.
SUBLINKS_FILE="$DATA_DIR/sublinks.dat"
# Сколько ссылок разрешено, когда у юзера devices=0 («без персонального
# лимита»). Без потолка токены/файлы/Caddy-карта растут без предела.
SUB_LINKS_HARD_MAX="${SUB_LINKS_HARD_MAX:-20}"
SLOTPASS_DB="$DATA_DIR/slotpass.db"        # «user|пароль|токен|id|max_sessions» — пароль слота (ссылки подписки)
SLOTMAP_FILE="$DATA_DIR/slotmap.dat"       # «user|слот|ip|ts» — кто занял слот (пишет auth-скрипт)
SLOTLAST_FILE="$DATA_DIR/slotlast.dat"     # «user|слот|ts» — когда слот занимали последний раз (без адреса)
CLUSTER_USERS_FILE="$DATA_DIR/cluster_users"    # имена «кластерных» юзеров
# Жизненный цикл кластерного юзера как ТОЧКА ПРАВДЫ (last-write-wins по ts):
# строки «user|state|ts», state ∈ active|disabled|deleted. Нода, на которой
# произошло действие, бампает ts=now и публикует — остальные применяют у себя.
# deleted — это tombstone: не даёт roster/манифесту пира воскресить удалённого.
CLUSTER_STATE_FILE="$DATA_DIR/cluster_state.dat"
# Сбросы ключей по кластеру (тоже LWW по ts): строки «user|ts». Пароль у юзера
# на каждой ноде СВОЙ, поэтому «сбросить всё утёкшее» = попросить все ноды
# прокрутить свой пароль. См. pwreset_mark/cluster_apply_pwreset в lib/cluster.sh.
PWRESET_FILE="$DATA_DIR/cluster_pwreset.dat"
# Право на забвение по кластеру (LWW по ts): строки «user|ts». Стереть следы
# можно только локально — у каждой ноды свои файлы, — поэтому нода, где человек
# попросил его забыть, объявляет это здесь, а остальные стирают у себя на своём
# sync. Запись остаётся навсегда: она же tombstone, который не даёт зеркалу
# пира вернуть строки удалённого (cluster_scrub_erased). В ней только имя
# профиля — ни tg_id, ни ключей. См. erase_mark/cluster_apply_erase.
ERASE_FILE="$DATA_DIR/cluster_erase.dat"
# Объявление «забыть адреса юзера» по кластеру: «user|ts», LWW как у pwreset.
# Без него кнопка «забыть адреса» в кабинете чистила только ту ноду, что
# ответила на запрос, а копии у соседей жили свой срок и возвращались
# синхронизацией. Человек нажимал «удалить» и данные не удалялись.
IPFORGET_FILE="$DATA_DIR/cluster_ipforget.dat"
# Просьба «обновите менеджер», объявляемая по ФАЙЛОВОМУ каналу: одна строка
# «версия|ts». Раньше это был POST в Web API соседа — и обновление кластера
# зависело от компонента, который на ноде без кабинета просто не включают
# (P-133). Файловый канал обязан работать, иначе кластера нет вообще, поэтому
# доставка кода теперь опирается только на него.
# Наш файл содержит ТОЛЬКО нашу просьбу: чужие мы не перепубликовываем, иначе
# объявление стало бы бессмертным (правило 3 в docs/guide/CLUSTER-SCOPE.md).
UPDATEREQ_FILE="$DATA_DIR/cluster_updatereq.dat"
# Когда последний раз ПЫТАЛИСЬ обновиться по просьбе (unix-время). Триггер —
# сверка по факту («просят версию новее нашей»), поэтому он остаётся верным,
# пока дело не сделано, и без паузы между попытками превратился бы в
# переустановку на каждой синхронизации. Хранить «этот ts я видел» вместо
# попытки нельзя: не доехавшее обновление не повторилось бы никогда — правило 7
# в docs/guide/CLUSTER-SCOPE.md.
UPDATEREQ_SEEN_FILE="$DATA_DIR/.cluster_updatereq.seen"
UPDATEREQ_RETRY_SEC="${UPDATEREQ_RETRY_SEC:-1800}"   # пауза между попытками
UPDATEREQ_TTL_SEC="${UPDATEREQ_TTL_SEC:-86400}"      # после этого просьба протухла
# Бесплатный тариф с лимитами трафика (см. lib/freeplan.sh). Строки:
# «user|state|start|wk_start|wk_base|mo_start|mo_base|notified|ts».
# Файл кластерный (LWW по ts): окна и базы считаются от ОБЩЕГО трафика по всем
# нодам, иначе переключение ноды обнуляло бы израсходованную квоту.
FREEPLAN_FILE="$DATA_DIR/freeplan.dat"
# Демо-профили (см. lib/demo.sh): «user|state|created|expires|cap|base|used».
# Локальные для ЭТОЙ ноды — по кластеру не публикуются (демо принимает одна нода).
DEMOS_DB="$DATA_DIR/demos.db"
# Подпись входов манифеста/подписок: перевыпускать их каждую минуту незачем,
# если ничего не менялось (см. _subs_inputs_changed в lib/sub_links.sh).
SUBS_SIG_FILE="$DATA_DIR/.subs.sig"
WEBROOT="${HY2M_WEBROOT:-/var/www/hy2sub}"  # корень статики Caddy (sub/ и cluster/)
NODEPAGE_DIR="${HY2M_NODEPAGE_DIR:-/var/www/nodepage}"  # нейтральный корень домена ноды (P-165)
                                            # отдельно от DATA_DIR: его читает caddy, не hysteria
PEERS_DIR="$DATA_DIR/peers"                 # кэш манифестов и онлайна пиров
PEERS_HEALTH_FILE="$PEERS_DIR/.health"      # «host|name|ok|ts|причина» — итог последнего
                                            # опроса каждого пира (пишет cluster_sync,
                                            # в т.ч. молчаливый cron-прогон)
# --- Обновления менеджера (GitHub) ---
# Единый источник ссылок на репозиторий — меняется только здесь. Проверка версии
# тянет файл VERSION, само обновление запускает install.sh (режим «только менеджер»).
MANAGER_REPO_RAW="${HY2M_REPO_RAW:-https://raw.githubusercontent.com/CABi-Code/Hysteria2-manager/main}"
MANAGER_VERSION_CACHE="$DATA_DIR/.remote_version"   # кэш проверки версии: «ver|ts»
CADDYFILE="/etc/caddy/Caddyfile"
# Чужие вирт-хосты (мини-апп, редирект основного домена). Менеджер
# их не генерирует и не трогает — только подключает import'ом, чтобы перегенерация
# Caddyfile (setup_caddy) их не стирала.
CADDY_EXTRA_DIR="/etc/caddy/extra"
# Заголовок profile-title для /sub/* — отдельным сниппетом, который Caddyfile
# импортирует. Когда в названии профиля есть плейсхолдеры ({user} и др.), название
# у каждого юзера своё, и сниппет держит map «токен → название». Его перепекает
# regen_subscriptions при изменении состава юзеров/токенов, не трогая Caddyfile.
CADDY_SUBTITLES="/etc/caddy/hy2-sub-titles.conf"
# Лимит одновременных подключений на ОДНУ подписку по ВСЕМУ кластеру (0 = без
# лимита). Не даёт раздать одну подписку на десяток устройств через разные ноды.
# Устар.: значение мигрирует в общекластерную настройку POOL_LIMIT (node.conf),
# см. migrate_device_limit. Файл оставлен для чтения старого значения при апгрейде.
SUB_LIMIT_FILE="$DATA_DIR/device_limit"

# Персональные лимиты пользователя: «user|devices|hardcheck» (devices — кол-во
# устройств, по умолч. 1, приоритетнее глобальных; hardcheck — 0/1, жёсткая
# проверка на этапе аутентификации). Синхронизируются по кластеру LWW-по-ts
# (метки — в USERLIMITS_TS_FILE, «user|ts»), как срок действия. См. lib/limits.sh.
USERLIMITS_FILE="$DATA_DIR/userlimits.dat"
USERLIMITS_TS_FILE="$DATA_DIR/userlimits_ts.dat"
# Сетевой профиль (lib/netprofile.sh): что человеку доступно и что он выбрал.
# Все четыре файла кластерные, LWW по ts; политика сервера — факт о САМОЙ ноде,
# поэтому у неё отдельный раздел и слияния нет.
NETACCESS_FILE="$DATA_DIR/netaccess.dat"       # user|host|mode|protocols|ts (админ)
NETPROFILE_FILE="$DATA_DIR/netprofile.dat"     # user|host|enabled|protocols|ts (клиент)
NETSLOTS_FILE="$DATA_DIR/netslots.dat"         # user|slots|ts
NETPROXY_FILE="$DATA_DIR/netproxy.dat"         # user|host|mode|type|host|port|login|pass|enabled|ts[|proto]
NETPROXY_DIRECT_FILE="$DATA_DIR/netproxy_direct.dat" # user|id|type|host|port|login|pass|enabled|pos|ts
NETORDER_FILE="$DATA_DIR/netorder.dat"         # user|host|pos|ts — порядок серверов в подписке
SERVER_ACCESS_FILE="$DATA_DIR/server_access.dat" # all|limited|none|ts
# Снимок для скрипта аутентификации: «user|hardcheck|pool_cap|node_cap|cluster_others».
# Обновляется менеджером (cron --online-sync и после правок). Скрипт auth читает
# его, чтобы отклонять лишние устройства. Права как у users.db (640, владелец — сервис).
AUTHLIMITS_FILE="$DATA_DIR/authlimits.dat"
# Кулдаун кика по лимиту устройств: «user|ts». Пилообразный кик каждую минуту
# превращался в постоянные обрывы у человека с роумингом/CGNAT; после кика
# даём лишнему подключению поработать и не долбим тем же самым сразу.
DEVICE_KICK_FILE="$DATA_DIR/device_kick.dat"
DEVICE_KICK_COOLDOWN_SEC="${DEVICE_KICK_COOLDOWN_SEC:-300}"
# Живой маппинг «user|ip|ts» — пишет auth-скрипт на КАЖДОМ подключении (см.
# install_auth_script в lib/migration.sh). По нему klimit_reconcile раскладывает
# активные IP по тарифным классам скорости в реальном времени (см. lib/perf.sh).
# Пишет процесс hysteria (владелец — сервис), читает менеджер (root).
AUTHMAP_FILE="$DATA_DIR/authmap.dat"
# Адреса клиентов — только хэшем (P-176, lib/ip_tracking.sh). Настоящие живут
# лишь в RAW_DIR: это /run, то есть память, и не дольше часа.
IPHASH_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/iphash.py"
IP_SALT_FILE="$DATA_DIR/ip_salt"                 # «эпоха соль ts_смены»
# С подменённым DATA_DIR (тесты) и RAW_DIR свой: иначе тест создал бы каталоги
# в боевом /run с чужими владельцами, и Caddy с Hysteria не смогли бы в них писать.
RAW_DIR="${HY2M_RAW_DIR:-${HY2M_DATA_DIR:+$HY2M_DATA_DIR/run}}"; RAW_DIR="${RAW_DIR:-/run/hy2-manager}"
RAW_AUTHMAP="$RAW_DIR/hy/authmap.raw"            # пишет auth-скрипт (юзер сервиса)
CADDY_RAW_LOG="$RAW_DIR/caddy/access.log"        # пишет Caddy, разбирает collect_sub_ips
# Уникальные IP, скачавшие подписку по КОНКРЕТНОМУ токену. «token|ip|first|last|count».
# Источник — access-лог Caddy, который пишется в stderr → journald (НЕ в файл: файл
# в /var/log/caddy процессу caddy под systemd недоступен и ломает старт Caddy).
# collect_sub_ips читает его через journalctl -u caddy. SUBLOG_TS — метка «since».
SUBIPS_FILE="$DATA_DIR/subips.dat"
SUBLOG_TS="$DATA_DIR/sublog_ts"
# Чем скачивали подписку по токену: «token|hwid|приложение|версия|ОС|модель|first|last|count».
# Заполняется тем же проходом по логу Caddy, что и SUBIPS_FILE (collect_sub_ips):
# приложение называет себя в заголовках HTTP и больше нигде — на туннеле его не
# видно ни одному движку. Срок жизни общий с адресами, IPS_RETENTION_DAYS.
SUBAPPS_FILE="$DATA_DIR/subapps.dat"
# О каких устройствах владельцу уже написали. «token|hwid|ts» — одна строка на
# устройство: подписка обновляется раз в час, и без этой отметки человек получал
# бы одно и то же сообщение каждый час (lib/notify.sh, notify_foreign_devices).
# Ключ начинается с ТОКЕНА не случайно: erase_user обходит весь DATA_DIR и режет
# строки по токенам юзера, поэтому «кому мы писали» стирается вместе с человеком
# само, без ещё одного рукописного списка файлов (docs/guide/DATA-RETENTION.md).
SUBAPPS_SEEN_FILE="$DATA_DIR/subapps_seen.dat"

# Значение поля «КЛЮЧ=значение» из конфига-файла (node.conf, protocols.conf,
# klimit.conf, webapi.conf, bot.conf — формат у всех один). Первое совпадение,
# как раньше делал `grep|head -1|cut`. Чистый bash: эти геттеры зовутся сотнями
# за прогон крона, а три процесса на чтение одной строки — это и был основной
# источник 400-500 форков в секунду на боевой ноде.
SUB_DIRTY_FILE="$DATA_DIR/.sub_dirty"   # просьба о полном перевыпуске подписок (sub_refresh_bg)

# Форма имени профиля и токена подписки — одна на весь менеджер. Обе строки
# приходят и от соседей по кластеру, и оттуда же попадают в пути файлов, `sed`
# и `rm` под root (P-138, P-139): всё, что не подошло под форму, отбрасывается
# на входе в кэш (peer_pull, lib/cluster.sh) и второй раз — у самого стока.
valid_name()  { [[ "$1" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; }
valid_token() { [[ "$1" =~ ^[A-Za-z0-9_-]{16,128}$ ]]; }

conf_get() {   # file key -> value
    local k v
    [ -f "$1" ] || return 0
    while IFS='=' read -r k v || [ -n "$k" ]; do
        [ "$k" = "$2" ] && { printf '%s\n' "$v"; return 0; }
    done < "$1"
    return 0
}

# Первая строка файла, начинающаяся с «ключ|» (форматы user|... во всех наших
# .dat), и её отдельное поле. Тот же результат, что у `grep "^ключ|" | head -1`
# (+ cut), но без процессов: такие чтения идут в циклах по всем юзерам и по всем
# активным IP, и два-три форка на строку — это и есть та нагрузка, из-за которой
# нода уходила в 100% sy.
row_by_key() {   # file key -> строка
    local line
    [ -f "$1" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in "$2|"*) printf '%s\n' "$line"; return 0 ;; esac
    done < "$1"
    return 0
}
fld_by_key() {   # file key n (нумерация с 1, как у cut -fN) -> поле
    local row f
    row=$(row_by_key "$1" "$2")
    [ -n "$row" ] || return 0
    IFS='|' read -r -a f <<< "$row"
    printf '%s\n' "${f[$(($3 - 1))]:-}"
}

API_PORT=25580
PAGE_SIZE=10
# Интервал автообновления интерактивных меню (секунды)
REFRESH_INTERVAL=2

# ====================== ВВОД / ПРОМПТЫ ======================
# ВАЖНО: stderr перенаправлен в лог-файл (см. hy2-manager.sh), поэтому
# обычный `read -p` не годится — его промпт пишется в stderr и ушёл бы
# в лог, оставаясь невидимым для пользователя. Эти хелперы печатают
# промпт в stdout, поэтому он всегда виден.

# ask <имя_переменной> "<промпт>" [таймаут_сек]
# Возвращает код read (важно: при таймауте read -t код != 0 — это
# используется циклами меню как сигнал «обнови экран»).
ask() {
    local __ask_var="$1" __ask_msg="$2" __ask_to="${3:-}"
    printf '%s' "$__ask_msg"
    if [ -n "$__ask_to" ]; then
        read -r -t "$__ask_to" "$__ask_var"
    else
        read -r "$__ask_var"
    fi
}

# pause ["<сообщение>"] — «нажмите Enter», промпт виден в stdout
pause() {
    local __pause_msg="${1:-  Enter для продолжения...}"
    printf '%s' "$__pause_msg"
    read -r _
}

# is_yes <ответ> — подтверждение. Только английские y/yes в любом регистре:
# в интерфейсе приглашение всегда «(y)es/(N)o», и молчаливое «да» больше не
# считается согласием. Всё остальное — отказ, в том числе пустой ответ.
is_yes() {
    case "$1" in
        y|Y|yes|Yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

# ====================== ПЕРЕЗАПУСК HYSTERIA ======================
# Перезапуск ненадолго отключает ВСЕХ клиентов, поэтому делаем его явно,
# а не как побочный эффект каждой правки конфига.

mark_restart_pending()  { touch "$RESTART_PENDING_FILE" 2>/dev/null; }
clear_restart_pending() { rm -f "$RESTART_PENDING_FILE" 2>/dev/null; }
is_restart_pending()    { [ -f "$RESTART_PENDING_FILE" ]; }

# Перезапускает сервис Hysteria и снимает маркер ожидающих изменений.
restart_hysteria() {
    echo "  🔄 Перезапуск Hysteria 2 (всех клиентов кратковременно отключит)..."
    systemctl restart "$SERVICE" 2>/dev/null
    sleep 2
    clear_restart_pending
    if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
        echo "  ✅ Hysteria перезапущена, изменения применены"
    else
        echo "  ⚠️  Hysteria НЕ запустилась! journalctl -u $SERVICE -e"
    fi
}

# curl с секретным заголовком БЕЗ секрета в argv. `ps aux` виден любому
# локальному пользователю, а `-H "Authorization: <секрет>"` показывал ключ
# кластера/API всей машине. Заголовок уходит через --config из подстановки
# процесса: в командной строке curl остаётся только /dev/fd/N.
curl_sec() {   # header_name secret curl-args...
    local __h="$1" __s="$2"; shift 2
    curl --config <(printf 'header = "%s: %s"\n' "$__h" "$__s") "$@"
}

# Строгий IPv4 (для адресов, которые уходят в ссылки и файрвол). Пусто/мусор
# от внешнего сервиса раньше попадали в конфиг как есть: «<html>», IPv6 или
# строка ошибки Cloudflare, и нода «теряла» адрес.
is_ipv4() {
    local ip="$1" o
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    for o in ${ip//./ }; do [ "$o" -le 255 ] 2>/dev/null || return 1; done
    return 0
}

# Публичный IPv4 ноды. Кэш на час: функция зовётся часто (ссылки, публикация,
# диагностика), а внешний сервис не должен быть точкой отказа. Ответ проверяем
# на формат — мусор не кэшируем и не отдаём.
get_ip() {
    local ip cache="$DATA_DIR/public_ip" age=999999
    if [ -s "$cache" ]; then
        age=$(( $(date +%s) - $(stat -c %Y "$cache" 2>/dev/null || echo 0) ))
        if [ "$age" -ge 0 ] && [ "$age" -lt 3600 ]; then
            ip=$(head -1 "$cache" 2>/dev/null | tr -d '[:space:]')
            is_ipv4 "$ip" && { printf '%s' "$ip"; return 0; }
        fi
    fi
    local u
    for u in https://ifconfig.me https://api.ipify.org https://icanhazip.com; do
        ip=$(curl -4fsS --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]')
        if is_ipv4 "$ip"; then
            mkdir -p "$DATA_DIR" 2>/dev/null
            printf '%s\n' "$ip" > "$cache" 2>/dev/null && chmod 644 "$cache" 2>/dev/null
            printf '%s' "$ip"; return 0
        fi
    done
    # Локальный fallback: первый IPv4 из hostname -I.
    ip=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1)
    is_ipv4 "$ip" && { printf '%s' "$ip"; return 0; }
    return 1
}

# Порт из listen. Форма listen допускает и ":11478", и "1.2.3.4:11478", и
# "[::]:11478" — старый шаблон '(?<=listen: :)\d+' ловил только первую и на
# остальных молча проваливался в дефолт 11478: при смене порта все ссылки и
# конфиги уезжали на несуществующий порт. Берём последнее число после ':'.
get_port() {
    local result
    result=$(grep -oP '^\s*listen:\s*\S*:\K\d+' "$CONFIG" 2>/dev/null | head -1)
    echo "${result:-11478}"
}

get_obfs_pass() {
    local result
    result=$(grep -oP '(?<=password: ")[^"]+' <(grep -A 5 "salamander:" "$CONFIG") 2>/dev/null | head -1)
    echo "${result:-}"
}

get_sni() {
    local result
    result=$(grep -oP '(?<=url: https://)[^/]+' "$CONFIG" 2>/dev/null | head -1)
    # Маскарад без url (type: file, P-168) — имени в нём нет; домен ноды и есть
    # SAN её серта. Чужой хост — только для ноды без домена.
    [ -n "$result" ] || result=$(node_host 2>/dev/null)
    echo "${result:-www.twitch.tv}"
}

# Пароль активного пользователя берём из базы users.db (а не из config.yaml).
get_user_password() {
    awk -F: -v u="$1" '($1 "")==(u "") { print substr($0, length($1)+2); exit }' "$USERS_DB" 2>/dev/null
}

# Активные пользователи = строки users.db (отключённые тут не значатся).
get_active_users() {
    cut -d: -f1 "$USERS_DB" 2>/dev/null | grep -v '^$'
}

# Пары «user|pass» из секции userpass конфига — нужно ТОЛЬКО при разовой
# миграции со старого формата (auth.type: userpass) на users.db.
config_userpass_pairs() {
    awk '
        /^[[:space:]]*userpass:/ { in_block=1; next }
        in_block && /^[[:space:]]+[a-zA-Z0-9_-]+:/ {
            name=$0; sub(/^[[:space:]]+/, "", name); sub(/:.*/, "", name)
            pass=$0; sub(/^[^:]*:[[:space:]]*/, "", pass); gsub(/"/, "", pass); sub(/[[:space:]]+$/, "", pass)
            print name "|" pass
            next
        }
        in_block && /^[[:space:]]*[a-zA-Z]/ && !/^[[:space:]]+[a-zA-Z0-9_-]+:/ { in_block=0 }
        in_block && /^[a-zA-Z]/ { in_block=0 }
    ' "$CONFIG" 2>/dev/null
}

get_all_users() {
    {
        get_active_users
        cut -d'|' -f1 "$DISABLED_FILE" 2>/dev/null
    } | grep -v '^$' | sort -u
}
