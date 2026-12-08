# Как это работает

Документы про то, что **уже написано и работает на нодах**. Колонка «Код» — файлы,
которые правишь по этому документу; ищи по ней, а не обходом дерева.

Правило: читай документ темы ДО правки её кода. Новая фича — новый документ здесь
плюс строка в таблице.

| Документ | О чём | Код |
|---|---|---|
| [API.md](API.md) | **Web API менеджера** для внешних приложений (мини-апп, биллинг, бот, панель): ключи и scopes, все эндпоинты с примерами, приём платежей Stars | `webapi/*.py`, `webapi/dispatch.sh`, `lib/webapi.sh` |
| [API-NODE.md](API-NODE.md) · [API-USERS.md](API-USERS.md) · [API-OTHER.md](API-OTHER.md) | Эндпоинты Web API по темам: нода и тарифы · пользователь · демо, Telegram, оплаты, поток, крючки нод. Указатель — в `API.md` | `webapi/` |
| [MULTIPROTOCOL.md](MULTIPROTOCOL.md) | **Мультипротокол**: VLESS+REALITY, SS-2022, Trojan/WS (Xray), TUIC v5 (sing-box) рядом с Hysteria, единая подписка, деривация кредов | `lib/protocols.sh`, `lib/ui_protocols.sh` |
| [NETWORK-PROFILE.md](NETWORK-PROFILE.md) | **Сетевой профиль**: что доступно человеку, что он выбрал, слоты серверов (3 бесплатно, дальше докупаются), протоколы и свой прокси (`via`/`direct`) | `lib/netprofile.sh`, `lib/ui_network.sh`, `lib/sub_links.sh`, `webapi/dispatch.sh` |
| [PROXIES.md](PROXIES.md) | **Выход через внешние прокси**: HTTP/SOCKS5-цепочка для Xray/sing-box, формат `host:port:login:password`, режим, ограничения (Hysteria2 — напрямую) | `lib/proxies.sh`, `lib/ui_protocols.sh` |
| [ONLINE.md](ONLINE.md) | **Онлайн-статус и активность**: активность по всем протоколам, гистерезис, live-пуш через SSE, спидометр | `lib/online.sh`, `lib/publish.sh`, `webapi/wa_online.py` |
| [DEVICE-LIMITS.md](DEVICE-LIMITS.md) | **Устройства**: что менеджер считает устройством, где хранится персональное число и как оно едет по кластеру, три механизма применения (кик по адресам, жёсткая проверка по нодам, анти-абуз), чего они не держат | `lib/limits.sh`, `lib/devlimits.sh`, `lib/online.sh`, `lib/antiabuse.sh` |
| [SUB-ALERTS.md](SUB-ALERTS.md) | **Чужое устройство в подписке**: когда бот пишет владельцу и почему чаще молчит — четыре правила против спама и ложных срабатываний, кнопка сброса ссылки | `lib/notify.sh`, `hy2-manager.sh` |
| [SUB-CLIENTS.md](SUB-CLIENTS.md) | **Чем пользуется человек**: приложение, версия, ОС и модель устройства из заголовков запроса за подпиской; почему на туннеле этого не видно ни одному движку; формат `subapps.dat` | `lib/ip_tracking.sh`, `lib/config.sh`, `webapi/wa_payload.py` |
| [SUB-HEADERS.md](SUB-HEADERS.md) | **Оформление подписки**: что клиент показывает поверх ключей — расход и срок (`subscription-userinfo`), анонс под план юзера (демо / бесплатный / платный), кнопки ссылок, свободный список любых параметров клиента; как заголовок делается персональным и чем это стоит | `lib/node.sh`, `lib/sub_links.sh`, `lib/caddy.sh`, `lib/ui_subscription.sh` |
| [RU-BLOCK.md](RU-BLOCK.md) | **Российские сервисы**: нода отрезает РФ-домены и РФ-IP во всех движках, чтобы российские приложения не увидели и не сдали её адрес; клиентам (Happ, v2RayTun) подписка отдаёт профиль «РФ напрямую»; вырезка `.dat` ради памяти, выключатель `RU_BLOCK` | `lib/rublock.sh`, `lib/protocols.sh`, `lib/sub_links.sh`, `lib/cluster.sh` |
| [SUB-BROWSER.md](SUB-BROWSER.md) | **Ссылку-подписку открыли браузером**: вместо простыни base64 — редирект на страницу подписки в кабинете; как браузер отличается от клиента (`Sec-Fetch-Mode`), настройка `SUB_WEB_URL`, ручка «чей это токен» | `lib/node.sh`, `lib/caddy.sh`, `lib/ui_subscription.sh`, `webapi/wa_payload.py` |
| [SLOTS.md](SLOTS.md) | **Слоты**: устройство опознаётся по креду, а не по адресу — у каждой доп. ссылки подписки свой пароль Hysteria. Реализована фаза A (отказа на занятом слоте ещё нет) | `lib/sub_links.sh`, `lib/migration.sh`, `lib/users.sh` |
| [SUB-LINKS.md](SUB-LINKS.md) | **Ссылки подписки**: квота аккаунта, `devices` у каждой ссылки, `tg_id`/`kind`, сводка `used/allocated/free/family`, кластерный раздел `sublinks`, плейсхолдеры заголовков | `lib/sub_links.sh`, `webapi/wa_payload.py`, `webapi/wa_dispatch.py` |
| [PROTOCOL-DEVICE-DIFFERENCES.md](PROTOCOL-DEVICE-DIFFERENCES.md) | **Чем протоколы различаются в учёте устройств**: Hysteria2 — жёсткий слот, Xray/TUIC — мягкий лимит по адресам; что можно обещать клиенту | `lib/migration.sh`, `lib/protocols.sh` |
| [SPEED-LIMITS.md](SPEED-LIMITS.md) | **Лимит скорости для всех протоколов**: tc HTB + fq_codel, пер-IP тарифные классы | `lib/perf.sh`, `lib/ui_perf.sh` |
| [PEER-HEALTH.md](PEER-HEALTH.md) | **Здоровье пиров**: почему недоступная нода была не видна в TUI, диагноз пира (DNS / TLS / секрет), `.health`, баннер в главном меню | `lib/cluster.sh`, `lib/config.sh`, `hy2-manager.sh` |
| [NODE-HEALTH.md](NODE-HEALTH.md) | **Самодиагноз ноды и дозор кластера**: справка ноды о себе в разделе `health` (юниты, свежесть кронов, сертификат, диск), разбор в беды у соседей, самолечение упавших юнитов, `--health`, живое сообщение `--watch` | `lib/health.sh`, `lib/cluster.sh` (`cluster_health_report`), `hy2-manager.sh` |
| [NODE-RECOVERY.md](NODE-RECOVERY.md) | **Потеряли управление нодой**: разбор по тексту диагноза — чужой веб-сервер на :443, вставший крон, лишний юнит бота, отсутствие SSH; что чинить на ноде и когда остаётся только глобальное удаление | `lib/cluster.sh`, `lib/health.sh`, `lib/tgbot.sh` |
| [CLUSTER-PROTOCOLS.md](CLUSTER-PROTOCOLS.md) | **Состояние протоколов по кластеру**: снимок «включён / слушает / порт» с каждой ноды, обмен через `/cluster/protocols`, экран в меню протоколов и почему внешней пробы портов нет | `lib/protocols.sh`, `lib/cluster.sh`, `lib/ui_protocols.sh` |
| [CLUSTER-CHANNELS.md](CLUSTER-CHANNELS.md) | **Каналы связи между нодами**: файловый pull (`/cluster/*`, статика Caddy) против Web API (push «сделай сейчас»), что по какому ходит и почему, как добавить раздел, модель угроз при взломе канала и что ещё стоит перенести | `lib/cluster.sh`, `lib/publish.sh`, `lib/caddy.sh`, `webapi/*` |
| [CLUSTER-SCOPE.md](CLUSTER-SCOPE.md) | **Область действия настроек в кластере**: локальный профиль против кластерного, что уезжает на другие ноды, правила для нового синхронизируемого поля | `lib/cluster.sh`, `lib/limits.sh`, `lib/ui_users.sh` |
| [CLUSTER-REMOVE.md](CLUSTER-REMOVE.md) | **Исключение ноды из кластера**: локальное удаление против глобального tombstone, почему gossip больше не воскрешает ноду, как исключённая нода стирает свой токен, как вернуть ноду (`v` + join-токен) | `lib/cluster.sh`, `lib/config.sh`, `lib/caddy.sh`, `lib/ui_subscription.sh` |
| [SUB-PREFER.md](SUB-PREFER.md) | **Предпочитаемый ключ подписки**: клиент выбирает сервер позицией в списке (верхний ключ), поле `prefer` рядом с лимитами, `sub_prefer_sort`, выставление через API | `lib/limits.sh`, `lib/sub_links.sh`, `webapi/dispatch.sh` |
| [SUB-FAILOVER.md](SUB-FAILOVER.md) | **Рабочий сервер из подписки**: клиентский скрипт проверяет ключи настоящим туннелем, собирает sing-box из живых, прозрачно заворачивает API через nftables; ограничение VLESS | `tools/sub-failover.py` |
| [NOTIFICATIONS.md](NOTIFICATIONS.md) | **Уведомления бота**: подписка (менеджер) и баланс (надстройка), кастомные эмодзи, канал-DM, как добавить новое уведомление | `lib/notify.sh`, `lib/tgbot*.sh` |
| [SALES.md](SALES.md) | **Границы продажи**: менеджер — источник правды по каталогу и ценам, надстройка владеет деньгами покупателя; что решает оператор, а что код | `lib/tariffs.sh`, `lib/tgbot*.sh`, `webapi/*` |
| [TARIFF-PRICING.md](TARIFF-PRICING.md) | **Цена тарифа**: где живёт, мультивалютность, два режима звёздной цены (`fixed` / из рублёвой по курсу) — одна формула для бота и API | `lib/tariffs.sh`, `lib/tgbot_client.sh`, `webapi/wa_dispatch.py` |
| [BOT-MODULES.md](BOT-MODULES.md) | **Модули бота**: продажу, уведомления и админ-панель можно включать по отдельности (`BOT_MODULES`); что при этом остаётся ядром | `lib/tgbot.sh`, `lib/tgbot_client.sh`, `lib/tgbot_daemon.sh`, `lib/tgbot_menu.sh` |
| [BOT-START.md](BOT-START.md) | **`/start` и реферальные ссылки**: бот передаёт команду мини-аппу, тот шлёт приветствие и начисляет бонус (его сторона — в его документации) | `lib/tgbot_client.sh`, `lib/tgbot_daemon.sh` |
| [YOOMONEY.md](YOOMONEY.md) | **Приём рублей через ЮMoney**: продажа тарифов без платёжного провайдера (личный кошелёк, метка платежа, опрос истории) | `lib/yoomoney.sh`, `lib/tgbot_client.sh`, `lib/tgbot_menu.sh` |
| [DEMO-KEYS.md](DEMO-KEYS.md) | **Демо-ключи**: `demo_create()`, таблица `DEMOS_DB`, выбор ноды-приёмника (`DEMO_NODES`), выдача на соседней ноде, enforcement капов минутным тиком, грейс-сутки и авто-purge | `lib/demo.sh`, `webapi/hy2-webapi.py` |
| [DAILY-REPORT.md](DAILY-REPORT.md) | **Суточный отчёт**: клиенты и трафик + техника с сигналами 🔴/🟡 по всему кластеру; раздел `netday` (сеть ноды о себе), выборки скорости в `--online-sync`, снимок трафика; доставку подключает оператор | `lib/report.sh`, `hy2-manager.sh`, `lib/cluster.sh` |
| [RU-PROBE.md](RU-PROBE.md) | **Проба доступности из РФ**: сервер без секретов в российской сети, нода ходит на него по SSH; ping, HTTPS с файлом 64 КБ (замирание ТСПУ) через порты протоколов, одно живое сообщение на эпизод | `lib/ruprobe.sh`, `lib/caddy.sh`, `hy2-manager.sh` |
| [CRON.md](CRON.md) | **Периодические задачи и цена одного тика**: расписание кронов, замок `cron_lock` (один живой прогон на режим), правила против форков в циклах, отказ от лишней работы, ориентиры по времени | `lib/cron.sh`, `hy2-manager.sh`, `lib/config.sh`, `lib/online.sh` |
| [DATA-RETENTION.md](DATA-RETENTION.md) | **Следы пользователя на ноде**: полный список того, что записывается про человека, и срок жизни каждой записи; чего не пишется вовсе (адреса назначения) и почему уровень лога ядер — не вопрос вкуса | `lib/ip_tracking.sh`, `lib/protocols.sh`, `lib/users.sh` |
| [MAINTENANCE.md](MAINTENANCE.md) | **Эксплуатационная гигиена**: ротация логов, временные файлы с `$BASHPID`, retention истории IP, пин и сверка версий ядер | `install.sh`, `lib/ip_tracking.sh`, `lib/publish.sh`, `lib/protocols.sh` |

## Порядок чтения для нового человека

1. [MULTIPROTOCOL.md](MULTIPROTOCOL.md) — что нода вообще раздаёт и откуда берутся
   ключи каждого протокола.
2. [CLUSTER-SCOPE.md](CLUSTER-SCOPE.md) — почему одна и та же настройка на соседней
   ноде может выглядеть иначе. Без этого кластерные баги выглядят мистикой.
3. [ONLINE.md](ONLINE.md) — как считается «юзер в сети» и трафик: на этих файлах
   стоят квоты, лимиты и спидометр.
4. [API.md](API.md) — если трогаешь мини-апп или биллинг.

Что из описанного здесь работает **не так, как написано**, — в
[../issues/](../issues/README.md). Документ темы описывает замысел, реестр —
известные расхождения с ним.
