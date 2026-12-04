# Рабочий сервер из подписки: failover клиента

Что это: клиентский скрипт `tools/sub-failover.py`. Он **не прибит к одному
адресу**: забирает подписку, проверяет каждый ключ настоящим туннелем и собирает
локальный `sing-box` из тех серверов, которые реально ответили. Пока жив хоть
один — локальный прокси на `127.0.0.1:1080` работает, и приложение, которое на
него смотрит, не замечает, что сервер сменился.

Зачем: типичная поломка выглядит как «всё умерло», хотя умер один адрес.
Клиент, у которого в конфиге записан один адрес, не умеет сам переехать на
другой; скрипт умеет. Он же обновляет ключи: порт, UUID и пароль берутся из подписки, а
не из старого конфига.

## Что делает

1. **Берёт подписку** — `--url https://…/sub/TOKEN` или `--user <имя>` (тогда
   токен и `NODE_HOST` читаются из `subtokens.db` и `node.conf` менеджера).
2. **Разбирает ключи**: Hysteria2, VLESS (TCP/Reality, WS, gRPC, XHTTP), Trojan,
   TUIC, Shadowsocks. Тег ключа очищается от `| онлайн N` — иначе счётчик менялся
   бы каждые пару минут и каждый прогон пересобирал бы конфиг.
3. **Проверяет каждый ключ**: поднимает временный `sing-box` с этим outbound'ом
   и запрашивает `--test-url` (по умолчанию
   `https://www.gstatic.com/generate_204`) через локальный SOCKS. Работает —
   ключ в списке. `--test-url` можно указать адресом самого API: любой
   HTTP-ответ, включая `401`/`403`, считается успехом — значит, запрос дошёл.
4. **Собирает итоговый конфиг** `--config` (по умолчанию
   `/etc/sing-box/config.json`): mixed-inbound на `127.0.0.1:1080`, рабочие
   outbound'ы, `direct` и (если не `--no-urltest`) группа `urltest`.
   `--prefer <regex>` поднимает нужные подписи наверх — например, метку страны,
   чтобы первым был её выход.
5. **Прозрачно заворачивает API** (необязательно): `--api-hosts a,b` резолвит
   адреса и ставит в nftables правило `TCP/443 → 127.0.0.1:12345`, где слушает
   redirect-inbound того же `sing-box`. Уже запущенный процесс начинает ходить
   через рабочий сервер без перезапуска и без `HTTPS_PROXY`.
6. **Перезапускает службу только при изменении конфига**. Если ни один ключ не
   ответил — оставляет прежний конфиг и снимает nft-правило, чтобы не уронить
   сеть совсем. При неудачном рестарте возвращает `.bak`.

## Установка на сервере

```bash
install -m 755 tools/sub-failover.py /usr/local/sbin/sub-failover

cat >/etc/systemd/system/sing-box-failover.service <<'EOF'
[Unit]
Description=Pick a working server from the subscription for the local sing-box
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sub-failover --user <имя> --prefer <метка> \
  --config /etc/sing-box/config.json --service sing-box.service \
  --redirect-port 12345 --api-hosts <api-хост>,<api-хост> --no-urltest
Nice=10
IOSchedulingClass=idle
EOF

cat >/etc/systemd/system/sing-box-failover.timer <<'EOF'
[Unit]
Description=Refresh the working server every 2 minutes

[Timer]
OnBootSec=1min
OnUnitActiveSec=2min
AccuracySec=30s
Unit=sing-box-failover.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now sing-box-failover.timer
systemctl start sing-box-failover.service
```

Проверка без записи и рестарта:

```bash
/usr/local/sbin/sub-failover --user <имя> --prefer <метка> --dry-run -v
curl -s --socks5-hostname 127.0.0.1:1080 https://api.ipify.org
```

`--no-urltest` важен, когда нужен **конкретный выход** (например, страна,
которую проверяет внешний сервис). С `urltest` `sing-box` сам выбирает самый быстрый
outbound и может уехать в Финляндию. Без него первым работает `--prefer`, а
таймер раз в две минуты перепроверяет и переезжает, если тот умер.

## Файлы и зависимости

| Файл | Что |
|---|---|
| `tools/sub-failover.py` | сам скрипт; без секретов, токен читает на месте |
| `/etc/sing-box/config.json` | итоговый конфиг клиента (600, с ключами) |
| `/etc/sing-box/config.json.bak` | предыдущий конфиг на случай отката |
| `/run/sub-failover.lock` | один прогон за раз |
| `sing-box-failover.timer` | перепроверка каждые 2 минуты |
| `nft table ip cibpn_ai` | прозрачный redirect API-хостов (если `--api-hosts`) |

Нужны `curl`, `nft`, `sing-box` 1.13+. Скрипт запускается от root: читает
`subtokens.db`, пишет конфиг и правила.

## Ограничение VLESS

Текущий `sing-box` 1.13 не проходит Reality-проверку к нашим Xray-инбаундам:
`reality verification failed`, хотя `xray` с тем же ключом работает. Скрипт
поэтому **пропускает VLESS** (в логе — `❌ … VLESS`), а Hysteria2, Trojan и TUIC
проверяет и использует. Если VLESS нужен как основной (сеть режет UDP и
Trojan/WS), к скрипту добавляется второй backend на `xray`:

- отдельный конфиг `xray` с mixed/socks-inbound и VLESS-outbound;
- проверка VLESS тем же `curl` через этот inbound;
- итоговый `sing-box` оставляет только HY2/TUIC/Trojan, а `xray` — только VLESS;
- перед `127.0.0.1:1080` ставится маленький TCP-форвардер, который пробует
  сначала один backend, потом другой. Это отдельная работа; в текущем виде
  скрипт честно пишет, что VLESS не взят.

## Безопасность

- Токен подписки и ключи **не печатаются**: в лог идут только подписи серверов.
- `--user` читает `subtokens.db` (600, root); `--url` можно дать вручную.
- Итоговый конфиг содержит ключи — 600, рядом `.bak`.
- nft-правило ставится **только** на адреса из `--api-hosts`; при отсутствии
  рабочих ключей снимается. IPv4; если API пойдёт по IPv6, правило не поймает —
  тогда нужен `ip6`-аналог и redirect-inbound на `::1`.

## Как дополнять

- **Новый протокол** — ветка в `parse_link`; проверить временным `sing-box` и
  добавить в `tests/test-sub-failover.sh`.
- **Другой backend** (Xray для VLESS) — см. раздел выше; точки — `test_outbound`,
  `build_config`, `verify_proxy`.
- **Больше адресов API** — список `--api-hosts`; резолвится каждый прогон.
- **Другая частота** — `OnUnitActiveSec` таймера; скрипт идемпотентен.

Проверка: `bash tests/test-sub-failover.sh` (разбор ключей, теги, сборка
конфига; сети не требует).
