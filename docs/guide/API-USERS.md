# Web API: пользователь: статус, устройства, адреса, срок, лимиты

Часть справочника [API.md](API.md) — там доступ, аутентификация, формат ответов и
ошибок, полный указатель эндпоинтов. Во всех примерах:
`BASE=https://node.example.com/api`, `H='Authorization: Bearer hyk_...'`.

### GET /v1/users/{name} — статус пользователя (scope: read)

Трафик и онлайн — **по всему кластеру** (локальные данные + кэши пиров,
свежесть кэшей 1–5 мин). `expiry:null` = бессрочный. `days_left` может быть
отрицательным (просрочен, но ещё не отключён кроном).

`online` — «реально пользуется прямо сейчас»: считается по движению байтовых
счётчиков (скорость ≥ `HY2M_ONLINE_RATE_BPS`, дефолт 2 КБ/с, окно
`HY2M_ONLINE_SAMPLE_SEC`, дефолт 15 с), поэтому пинги клиента к разным
протоколам его не накручивают. `online_connections` — сырое число соединений
всех движков (Hysteria/Xray/TUIC), **включая пинги**; оставлено для
совместимости, для индикатора «онлайн» используйте `online`. Детали:
[docs/guide/ONLINE.md](ONLINE.md).

```bash
curl -H "$H" "$BASE/v1/users/alice"
```
```json
{"ok":true,"data":{
  "username":"alice","status":"active",
  "expiry":"2026-08-15","days_left":30,"unlimited":false,
  "limits":{"devices":3,"hardcheck":false,"rate_mbps":200,"prefer":"de.example.net/vless"},
  "traffic":{"tx_bytes":1000500,"rx_bytes":5000600,"total_bytes":6001100},
  "online_connections":2,"online":true,"devices_seen":2,
  "clients":[{"id":"E74AC1","identified":true,"app":"v2raytun","version":"5.25.81",
              "os":"Android 11","model":"Redmi M2004J19C",
              "first_seen":1787600000,"last_seen":1787690000,"fetches":42}]}}
```

Поле `free` — `null` у того, кто не на бесплатном тарифе. Состояние демо-ключа
живёт отдельно, см. `GET /v1/demo/{name}`.

Поле `clients` — чем человек скачивает подписку ([SUB-CLIENTS.md](SUB-CLIENTS.md)).
Пустой список означает «за подпиской ещё не приходили с этой ноды», а не
«устройств нет». `identified:false` — клиент не прислал `X-Hwid` (Hiddify,
v2rayNG): это не аппарат, а «кто-то с таким приложением», и **считать по таким
записям устройства нельзя**. Сам `X-Hwid` наружу не отдаётся никогда — только
хвост в `id`, которого хватает отличить запись и не хватает опознать аппарат.

### DELETE /v1/users/{name}/clients — забыть приложения (scope: users)

Стирает записи о том, чем человек скачивал подписку
([SUB-CLIENTS.md](SUB-CLIENTS.md)) — по его собственной просьбе с экрана «Мои
данные». В отличие от `DELETE /ips`, удаляет **всё**, а не только старое: на
этих записях не стоит ни лимит устройств, ни шейпинг, ни анти-абуз, поэтому
удаление ничего не ослабляет. Отметки «о каком устройстве уже писали»
(`subapps_seen.dat`) остаются: без них ближайшее обновление подписки принесло бы
человеку заново то самое уведомление, от которого он избавился
([SUB-ALERTS.md](SUB-ALERTS.md)).

```json
{"ok":true,"data":{"username":"alice","removed":4}}
```

### GET /v1/users/{name}/devices — устройства (scope: read)

Устройство = ссылка подписки со своим паролем и своим слотом в движке
([SLOTS.md](SLOTS.md)). Основная ссылка помечена `primary` и снятию не подлежит.
`last_ip`/`last_seen` — с какого адреса и когда слот занимали в последний раз
(пишет сам скрипт аутентификации).

```json
{"username":"alice",
 "devices":[{"token":"tok…","url":"https://node.example.com/sub/tok…",
             "primary":true,"devices":1,"tg_id":null,"kind":"owner",
             "last_ip_hash":"h…","last_seen":1785823993}],
 "used":1,"allowed":3,"limit":3,"allocated":1,"free":2,"family":0,
 "can_add":true}
```

- `allowed` — персональный лимит устройств (`0` = без персонального);
- `limit` — эффективный потолок (при `allowed=0` — `SUB_LINKS_HARD_MAX`);
- `allocated` — сколько устройств закреплено за ссылками, `free` — свободно;
- `family` — сколько ссылок с участником/Telegram;
- у каждой ссылки `devices` — закреплено устройств, `tg_id`/`kind` — кому и
  какая (`owner`/`device`/`family`);
- `last_ip_hash` — **хэш** адреса, не IP (P-176); `last_ip` оставлен алиасом
  для совместимости. `last_seen` — из `slotlast.dat`, хранится 30 дней.

### GET /v1/users/{name}/ips — адреса пользователя (scope: read)

Всё, что нода помнит про адреса этого профиля: строки `ips.dat` и кэшей пиров,
слитые по адресу (один телефон на трёх нодах — одна строка). Заведено не для
менеджера, а для человека: надстройка показывает ему в кабинете список того,
что о нём хранится. Куда он ходил, нода не пишет вовсе — здесь только адрес,
время и число подключений, см. [DATA-RETENTION.md](DATA-RETENTION.md).

`retention_days` читается из `IPS_RETENTION_DAYS` (`lib/ip_tracking.sh`), чтобы
потребитель не обещал срок, который в коде давно другой; `null` — прочитать не
удалось.

```json
{"username":"alice","retention_days":7,
 "ips":[{"ip":"203.0.113.7","first_seen":1786900000,"last_seen":1787000000,"count":12}]}
```

Порядок — от самого свежего. Несуществующее имя даёт `404 user_not_found`, а не
пустой список: пустой читался бы как «ничего не хранится».

### GET /v1/users/{name}/footprint — весь след пользователя на узле (scope: read)

Что о человеке лежит в КАЖДОМ файле данных узла, адреса по узлам, сколько строк
о нём в системном журнале и какие секреты хранятся (названия, без значений).
Нужен экрану «что о вас хранится» в кабинете.

Полнота проверяется машиной: `wa_footprint.KNOWN` перечисляет содержимое
`DATA_DIR`, а всё, чего в списке нет, приезжает в поле `undeclared`. Завёл новый
файл с данными и забыл про этот список — потребитель об этом скажет вслух.

```json
{"username":"alice","node":"Узел-1",
 "records":[{"file":"ips.dat","what":"Адреса подключения…","present":true,"detail":"адресов записано: 11"}],
 "secrets":[{"what":"Пароль профиля","where":"users.db","how":"открытым текстом: из него собираются ссылки"}],
 "undeclared":[],
 "ips":{"retention_days":7,"deletable_older_than_hours":24,
        "by_node":[{"node":"Узел-1","self":true,"rows":[{"ip":"203.0.113.7","first_seen":1,"last_seen":2,"count":12}]}]},
 "journal":{"available":true,"scanned_lines":20000,"matched":835,"retention_days":3,
            "deletable":false,"sample":[{"ts":"…","ip":"…","event":"подключение"}]}}
```

`by_node` разделяет свои строки и копии соседей намеренно: удалить можно только
свои, копия соседа вернётся ближайшей синхронизацией. Журнал ограничен
последними `scanned_lines` строками — на людной ноде полный проход стоил бы
гигабайтов чтения.

**`node` — это номер, а не имя.** Свой узел всегда `Узел 1`, соседи — `Узел 2`,
`Узел 3` по порядку. Ни хост, ни человеческая метка ноды (страна и номер
площадки) наружу не уходят: ответ читает ЧЕЛОВЕК, спрашивающий «что вы обо мне
храните», и адрес сервера ему ничего не объясняет, зато описывает устройство
сети тому, кто спрашивает не из любопытства.

### DELETE /v1/users/{name}/ips — забыть адреса (scope: users)

Удаляет записи об адресах пользователя **старше суток** — по его же просьбе из
кабинета. Свежие не трогаются, и это не осторожность, а граница абуза: на
записях последних суток стоит счёт устройств и пер-IP шейпинг, так что «забыть»
их значило бы снять лимит тарифа одной кнопкой. Всё, что старше, не читает
никто (подозрение на общий доступ считается по одновременной активности на
нодах, а не по числу адресов).

```json
{"username":"alice","removed":11,"left":2,"kept_newer_than_hours":24}
```

Заодно чистятся адреса, скачивавшие подписку по ссылкам этого пользователя
(`subips.dat`), и публикуется подрезанный файл для соседей. Копии на соседних
узлах эта ручка не трогает — они уйдут там по своему сроку.

### POST /v1/users/{name}/erase — стереть все следы (scope: users)

Право на забвение: удаляет профиль (если он ещё есть) и **всё остальное, что
знает о человеке этот узел** — привязку Telegram, адреса в `authmap`/`subips`,
окна бесплатного тарифа, слоты-устройства, строки журналов. Тела нет.

```json
{"username":"alice","erased":true}
```

Идемпотентно: профиля может уже не быть, тогда чистятся только остатки.
Остаются две служебные метки — `имя|deleted` и `tg_id||ts`: без них профиль и
привязка вернутся с соседнего узла. Соседям операцию нужно повторить: их копии
данных живут у них. Имя стёртого в аудит API не пишется.

Отличие от `DELETE /v1/users/{name}/ips`: та ручка забывает адреса старше суток
по просьбе живого пользователя, эта — стирает человека целиком.
Подробности и список того, что чистится, — `docs/guide/DATA-RETENTION.md`.

### POST /v1/users/{name}/devices — новая ссылка-устройство (scope: users)

Тело (всё опционально): `{"devices":1,"tg_id":123,"kind":"family"}`.
`devices` — сколько устройств закрепить (1…1000), `tg_id` — Telegram
участника, `kind` — `owner|device|family`. Ответ: `token`, `devices` (тот же
payload, что у GET). `409 links_exhausted` — нет свободных устройств.

### POST /v1/users/{name}/devices/{token} — параметры ссылки (scope: users)

Тело: `{"devices":2}` и/или `{"tg_id":123,"kind":"family"}`. Меняет только
переданные поля. `409 links_exhausted` — не влезает в свободные устройства.

### DELETE /v1/users/{name}/devices/{token} — снять ссылку (scope: users)

Ответ: `removed`, `devices`. `409 link_primary` — основную снять нельзя,
`404 link_not_found` — такой ссылки у юзера нет.

### GET /v1/users/{name}/subscription — ссылки доступа (scope: read)

`subscription_url` — основная ссылка-подписка (все серверы кластера,
автообновление в клиенте). Прямые ключи (для клиентов без подписок) отдаются
двумя видами:

- `links` — плоский список строк-URI; теперь по **всем протоколам и всем нодам
  кластера** (не только `hysteria2://` этой ноды), тот же контент, что в подписке;
- `direct_links` — те же ключи в разобранном виде: `{url, protocol,
  protocol_name, host, port, label}`. `host`/`port` — для группировки по серверам,
  `label` — подпись ключа (метка ноды из `SUB_TAG_TMPL`), `protocol` — схема URI
  (`hysteria2`/`vless`/`ss`/`tuic`/`trojan`).

Поле `prefer` в том же ответе — какой ключ идёт первым (`«host/протокол»`, пусто =
порядок как собрался): кабинет помечает «основной» в том же списке, что получил,
без второго запроса. Ставится через `POST /v1/users/{name}/limits`
([SUB-PREFER.md](SUB-PREFER.md)).

```json
{"ok":true,"data":{"username":"alice",
  "subscription_url":"https://node.example.com/sub/tok...",
  "subscription_urls":["https://node.example.com/sub/tok..."],
  "links":["hysteria2://alice:pass@node-a:443/?...#Нода-A | HY2",
           "vless://uuid@node-a:8443?...#Нода-A | VLESS", "..."],
  "direct_links":[
    {"url":"hysteria2://...","protocol":"hysteria2","protocol_name":"Hysteria2",
     "host":"node-a.example.com","port":"443","label":"Нода-A | HY2"},
    {"url":"vless://...","protocol":"vless","protocol_name":"VLESS",
     "host":"node-a.example.com","port":"8443","label":"Нода-A | VLESS"}]}}
```

> Содержимое `data` включает секреты (токен подписки). Не логируйте его и не
> показывайте чужим пользователям.

### GET /v1/users/by-telegram/{tg_id} — статус по Telegram ID (scope: read)

То же тело, что `/v1/users/{name}`. `404 not_linked` — аккаунт не привязан.

### GET /v1/users/by-subtoken/{token} — владелец ссылки-подписки (scope: read)

То же тело, что `/v1/users/{name}`. Нужно, чтобы показать человеку страницу
подписки, когда ссылку открыли браузером — см.
[SUB-BROWSER.md](SUB-BROWSER.md). Поиск идёт и по токенам, выданным соседними
нодами. `404 unknown_token` — такого токена нет ни у кого;
`400 invalid_token` — формат не тот.

### GET /v1/telegram/{tg_id} — есть ли привязка (scope: read)

```json
{"ok":true,"data":{"tg_id":"123456789","bound":true,"username":"alice"}}
```

### POST /v1/users — создать/восстановить пользователя (scope: users)

Идемпотентен: существующему активному вернёт его текущий пароль
(`created:false`), отключённого — включит.

**Новый пользователь сразу становится кластерным**: попадает в ростер и в
`cluster_state`, публикуется пирам, и те заводят его у себя на своей
синхронизации (~5 мин). Раньше это была ручная кнопка в меню, и каждый профиль,
созданный через API или бота, оставался на одной ноде — подписка собирала ключи
только с неё. Обход пиров при этом НЕ делается: он ничего не ускорит (забирают
данные всё равно они сами), а ответ клиенту задержит.

Существующему пользователю ручка отвечает мгновенно; создание нового занимает
~15–20 с (перегенерация конфигов протоколов и рестарт Xray/sing-box), это
нормально — закладывайте таймаут с запасом.

```bash
curl -X POST -H "$H" -H 'Content-Type: application/json' \
     -d '{"username":"alice"}' "$BASE/v1/users"
```
```json
{"ok":true,"data":{"username":"alice","created":true,
  "password":"...","subscription_url":"https://node.example.com/sub/..."}}
```

### POST /v1/users/{name}/extend — продлить срок (scope: users)

`days`: целое 1..3650. Продление от максимума(сегодня, текущий срок) — та же
логика, что у оплат бота.

```bash
curl -X POST -H "$H" -H 'Content-Type: application/json' \
     -d '{"days":30}' "$BASE/v1/users/alice/extend"
# {"ok":true,"data":{"username":"alice","expiry":"2026-09-14","days_left":60}}
```

### POST /v1/users/{name}/enable · /disable — вкл/выкл (scope: users)

Идемпотентны. Отключение применяется мгновенно (пользователь кикается со всех
активных сессий), подписка пересобирается пустой.

```bash
curl -X POST -H "$H" "$BASE/v1/users/alice/disable"
# {"ok":true,"data":{"username":"alice","status":"disabled"}}
```

### POST /v1/users/{name}/limits — лимиты (scope: users)

`devices` (0 = глобальный лимит пула), `rate_mbps` (0 = без личного тарифа
скорости), `mode` — `set` (по умолчанию, можно понизить) или `raise` (только
поднять, не понижая ручной лимит). Непереданные поля сохраняют текущее
значение; `hardcheck` через API не меняется (только в меню).

```bash
curl -X POST -H "$H" -H 'Content-Type: application/json' \
     -d '{"devices":5,"rate_mbps":300,"mode":"raise"}' "$BASE/v1/users/alice/limits"
```

`mode=raise` — то, что делает покупка/грант: подарок админа не исчезает от
покупки тарифа с меньшим числом устройств. Понижает только явная продажа
(`mode=set`).

> Вызов небыстрый — на ноде это ~5,5 с ([P-77](../issues/OPS.md#p-77)). Держите
> таймаут с запасом.

### POST /v1/users/{name}/prefer — первый ключ подписки (scope: users)

`prefer` — строка `«host/протокол»`: `host` тот же, по которому кабинет
группирует ключи по серверам (из `direct_links`), протокол — схема ссылки
(`hysteria2`, `vless`, `ss`, `tuic`, `trojan`). Пустая строка или `null` снимает
выбор. Ключа с таким адресом может не быть (нода отвалилась, протокол выключили)
— подписка просто соберётся в обычном порядке.

Отдельно от `limits`, потому что это кнопка клиента в кабинете: здесь только
запись поля и пересборка подписки этого юзера (~0,5 с), без kernel-лимитов.
Зачем оно нужно и почему выбор хранится на сервере — [SUB-PREFER.md](SUB-PREFER.md).

```bash
curl -X POST -H "$H" -H 'Content-Type: application/json' \
     -d '{"prefer":"de.example.net/vless"}' "$BASE/v1/users/alice/prefer"
# {"ok":true,"data":{"username":"alice","prefer":"de.example.net/vless"}}
```

### Сетевой профиль — серверы, протоколы, слоты и свой прокси

Что доступно человеку, решает менеджер; что из этого оставить — выбирает он.
Полное устройство — [NETWORK-PROFILE.md](NETWORK-PROFILE.md).

`GET /v1/users/{name}/network` (scope: read) отдаёт серверы, политику каждого,
протоколы и слоты в порядке подписки. `selected` — выбор человека, `available` —
можно ли включить (сервер `none` без `grant` включить нельзя). `reason` —
машинный код (`slot_limit`, `not_available`, `blocked`). `protocols[].proxy` —
via-прокси, привязанный к этому протоколу (у каждого протокола свой); `proxies[]`
— прямые прокси без сервера. Пароль прокси наружу **не** отдаётся, только
`has_password`.

Via-прокси не заменяет обычный ключ: в подписке рядом появляется
дополнительный ключ с подписью `<сервер> > proxy | <протокол> | онлайн …`.
На ноде это отдельный клиент Xray с email `<user>~proxy`; его трафик, онлайн и
кик по лимиту устройств считаются на того же человека.

```json
{"ok":true,"data":{
  "username":"alice",
  "slots":{"used":2,"total":3,"default":3,"extra":0,"free":1,"can_add":true},
  "servers":[{"host":"de.example.net","name":"Германия","policy":"limited",
              "available":true,"selected":true,"granted":false,"reason":null,
              "protocols":[{"key":"hy2","name":"Hysteria2",
                            "available":true,"selected":true}],
              "proxy":{"enabled":true,"mode":"via","type":"socks5",
                       "host":"proxy.example.net","port":1080,
                       "login":"u","has_password":true}}],
  "proxies":[{"kind":"direct","id":"pd1a2b3c4d5e","type":"http",
              "host":"proxy2.example.net","port":8080,"login":"",
              "has_password":false,"enabled":true,"pos":1}],
  "expiry":"2026-12-27","days_left":27,"unlimited":false}}
```

| Метод | Тело | Что делает |
|---|---|---|
| `POST /v1/users/{name}/network/server` | `{host, enabled}` | включить/выключить сервер; при нехватке слота — `409 server_slot_limit` |
| `POST /v1/users/{name}/network/protocols` | `{host, protocols:["hy2","vless"]}` | оставить только эти протоколы; пустой список = сервер выключен |
| `POST /v1/users/{name}/network/order` | `{servers:[…], proxies:[…]}` | порядок серверов и прямых прокси в подписке |
| `POST /v1/users/{name}/network/proxy` | `{host, protocol:"vless\|vlessx\|ss\|trojan", mode:"via", type:"socks5\|http", proxy_host, proxy_port, login?, password?, enabled}` | сохранить via-прокси под протоколом; пустой `password` = не менять прежний |
| `DELETE /v1/users/{name}/network/proxy/{host}?protocol=vless` | — | удалить via-прокси под протоколом (без `protocol` — все); надгробие для кластера |
| `POST /v1/users/{name}/network/proxies` | `{id?, type, proxy_host, proxy_port, login?, password?, enabled, pos?}` | прямой прокси без сервера, до 100 |
| `DELETE /v1/users/{name}/network/proxies/{id}` | — | удалить прямой прокси |
| `POST /v1/users/{name}/server-slots` | `{slots}` | поставить число мест; цену считает надстройка, менеджер только применяет |

Ошибки: `404 user_not_found`, `409 server_slot_limit` (мест нет),
`409 private_proxy` (адрес ведёт во внутреннюю сеть), `400 invalid_*`.
