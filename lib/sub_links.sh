#!/bin/bash
# ================================================
# Ссылки и токены подписки: генерация, лимит ссылок, манифест, регенерация.
# Клиент добавляет https://<домен>/sub/<token>, Caddy раздаёт статику. См. node.sh.
# ================================================

# ---- Релей (фронт-сервер, реально прячет IP ноды) ----
# Релей — отдельный дешёвый VPS. Клиенты/DNS видят IP релея, релей форвардит
# трафик (UDP Hysteria + TCP 80/443) на скрытую ноду. dig покажет IP релея.
# Генерирует скрипт, который надо запустить НА РЕЛЕЙ-СЕРВЕРЕ (от root). Печатает
# путь к скрипту. Форвардит UDP-порт Hysteria и TCP 80/443 на реальную ноду.
generate_relay_script() {
    local node_ip hyport out
    node_ip=$(node_ip); hyport=$(get_port)
    out="$DATA_DIR/relay-setup.sh"
    cat > "$out" <<EOF
#!/bin/bash
# ╔═══════════════════════════════════════════════════════════════╗
# ║  ЗАПУСКАТЬ НА РЕЛЕЙ-СЕРВЕРЕ (отдельный VPS), от root.           ║
# ║  Форвардит трафик на скрытую ноду ${node_ip}.                  ║
# ╚═══════════════════════════════════════════════════════════════╝
set -e
NODE_IP="${node_ip}"
HYPORT="${hyport}"

# Включаем форвардинг пакетов
sysctl -w net.ipv4.ip_forward=1 >/dev/null
grep -q '^net.ipv4.ip_forward=1' /etc/sysctl.conf || echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf

# UDP — сам туннель (Hysteria/QUIC)
iptables -t nat -C PREROUTING -p udp --dport "\$HYPORT" -j DNAT --to-destination "\$NODE_IP:\$HYPORT" 2>/dev/null || \\
  iptables -t nat -A PREROUTING -p udp --dport "\$HYPORT" -j DNAT --to-destination "\$NODE_IP:\$HYPORT"

# TCP 80/443 — подписка (Caddy на ноде). Нужно, только если домен подписки тоже
# указывает на релей. Без этого можно убрать, но тогда IP ноды виден в подписке.
for tp in 80 443; do
  iptables -t nat -C PREROUTING -p tcp --dport "\$tp" -j DNAT --to-destination "\$NODE_IP:\$tp" 2>/dev/null || \\
    iptables -t nat -A PREROUTING -p tcp --dport "\$tp" -j DNAT --to-destination "\$NODE_IP:\$tp"
done

# Обратный путь
iptables -t nat -C POSTROUTING -d "\$NODE_IP" -j MASQUERADE 2>/dev/null || \\
  iptables -t nat -A POSTROUTING -d "\$NODE_IP" -j MASQUERADE

# Сохраняем правила (если установлен iptables-persistent)
mkdir -p /etc/iptables && iptables-save > /etc/iptables/rules.v4 2>/dev/null || true

echo "✅ Релей настроен: UDP \$HYPORT + TCP 80,443 -> \$NODE_IP"
echo "   Не забудьте открыть эти порты в firewall релея."
EOF
    chmod +x "$out"
    printf '%s' "$out"
}

# Права на секреты подписки (читает только менеджер от root).
secure_sub_files() {
    [ -f "$SUBTOKENS_DB" ] && chmod 600 "$SUBTOKENS_DB" 2>/dev/null || true
    # В sublinks.dat лежит Telegram ID участника — не даём читать его всем
    # локальным пользователям.
    [ -f "$SUBLINKS_FILE" ] && chmod 600 "$SUBLINKS_FILE" 2>/dev/null || true
    [ -f "$CLUSTER_SECRET_FILE" ] && chmod 600 "$CLUSTER_SECRET_FILE" 2>/dev/null || true
}

# Файлы в WEBROOT читает процесс Caddy (обычно пользователь caddy). Каталоги
# делаем проходимыми для группы caddy, но не для остальных (имена файлов в sub/
# = токены, их нельзя давать листать чужим). Манифест с паролями — 640.
secure_web_files() {
    local cg=root
    id caddy >/dev/null 2>&1 && cg=caddy
    mkdir -p "$WEBROOT/sub" "$WEBROOT/cluster"
    chown -R "root:${cg}" "$WEBROOT" 2>/dev/null || true
    chmod 750 "$WEBROOT" "$WEBROOT/sub" "$WEBROOT/cluster" 2>/dev/null || true
    find "$WEBROOT/sub" -type f -exec chmod 640 {} + 2>/dev/null || true
    # Весь cluster/ — 640, а не поимённо: раздел, который забыли перечислить,
    # наследует режим источника, и `cp -f` секретного файла (subtokens.db, 600)
    # оставлял его нечитаемым для Caddy — пир получал 403 вместо данных (P-112).
    find "$WEBROOT/cluster" -type f -exec chmod 640 {} + 2>/dev/null || true
}

# Собирает клиентскую ссылку hysteria2:// для юзера. ip/port/obfs/sni можно
# передать (меню кеширует их), иначе берём из конфига. tag — суффикс #...,
# по умолчанию имя юзера; для подписки добавляем имя ноды (user@node), чтобы
# клиент видел, с какого сервера ключ.
build_user_link() {
    local user="$1" pass="$2"
    local ip="${3:-$(link_host)}" port="${4:-$(get_port)}"
    local obfs="${5:-$(get_obfs_pass)}" sni="${6:-$(get_sni)}"
    local tag="${7:-$user}" insec="&insecure=1"
    # Свой адрес у Hysteria (карточка протокола). Пусто — общий адрес ноды.
    declare -F hy_link_host >/dev/null 2>&1 && ip=$(hy_link_host)
    # {protocol} — своя метка у каждого ключа (у юзера ключи разных протоколов).
    # Подставляется здесь, а не в render_tag: там протокол ещё не известен. HY2.
    tag=${tag//\{protocol\}/HY2}
    # Настоящий серт (proto_sync_certs) — идём с проверкой и с SNI ДОМЕНА НОДЫ:
    # серт выписан на него, а не на хост маскарада из get_sni. Клиентов, которые
    # insecure не поддерживают (Happ и всё на свежем Xray-core), это и лечит.
    if declare -F proto_tls_trusted >/dev/null 2>&1 && proto_tls_trusted; then
        insec=""; sni=$(node_host 2>/dev/null || echo "$sni")
    else
        # Самоподписанный серт: вместо слепого insecure=1 отдаём отпечаток
        # (pinSHA256). Клиент сверяет его с сервером и не принимает чужой серт;
        # старые клиенты, которые параметр не знают, всё равно идут с insecure —
        # поэтому он остаётся фолбэком, если отпечаток посчитать не удалось.
        local _crt _pin
        _crt=$(declare -F hy_cert_path >/dev/null 2>&1 && hy_cert_path || _proto_hy_cert 2>/dev/null)
        if declare -F cert_pin_sha256 >/dev/null 2>&1 && [ -n "$_crt" ] && _pin=$(cert_pin_sha256 "$_crt"); then
            insec="&pinSHA256=${_pin}"
        fi
    fi
    # Явный SNI из карточки Hysteria сильнее вычисленного: админ мог выписать
    # серт на другое имя или поставить перед нодой фронт. Именно ЯВНЫЙ: пустое
    # значение не должно затирать домен ноды хостом маскарада.
    if declare -F hy_sni_override >/dev/null 2>&1; then
        local _hy_sni; _hy_sni=$(hy_sni_override)
        [ -n "$_hy_sni" ] && sni="$_hy_sni"
    fi
    # Подпись ОБЯЗАНА быть urlencode: в ней пробелы, «|» и эмодзи, а сырой
    # пробел в URI недопустим — строгий парсер клиента такую ссылку отбросит.
    # Остальные протоколы гоняют тег через тот же _proto_urlenc.
    declare -F sub_frag >/dev/null 2>&1 && tag=$(sub_frag "$tag" "$(sub_desc_for HY2)")
    printf 'hysteria2://%s:%s@%s:%s/?obfs=salamander&obfs-password=%s&sni=%s%s#%s' \
        "$user" "$pass" "$ip" "$port" "$obfs" "$sni" "$insec" "$tag"
}

# Сетевой фильтр с безопасным фолбэком: старые тесты и частичные наборы
# модулей не грузят lib/netprofile.sh — без него подписка собирается как раньше.
sub_network_filter() {   # user
    if declare -F net_filter_links >/dev/null 2>&1; then
        net_filter_links "$1"
    else
        awk -F'\t' 'NF>=2{print $2}' | sub_order_links
    fi
}

# Плоский список ВСЕХ прямых ссылок юзера: локальный hysteria2:// + локальные
# доп. протоколы (VLESS/SS2022/TUIC/Trojan) + ключи всех остальных нод кластера
# из кэшированных манифестов пиров. По одной ссылке на строку, дедуп по host:port
# — ровно тот же контент, что кодируется в base64-подписку (см. regen_subscriptions),
# только в открытом виде. Нужен Web API, чтобы отдать кабинету прямые ключи по
# всем протоколам и всему доступному кластеру, а не только hysteria2 этой ноды.
build_user_all_links() {
    local user="$1"
    local ip port obfs sni lp cst
    # Отключённый/удалённый по кластеру не получает ссылок (как и в подписке).
    cst=""
    declare -F cstate_get >/dev/null 2>&1 && cst=$(cstate_get "$user")
    [ "$cst" = "deleted" ] || [ "$cst" = "disabled" ] && return 0
    lp=$(get_user_password "$user")
    ip=$(link_host); port=$(get_port); obfs=$(get_obfs_pass); sni=$(get_sni)
    local self
    self=$(node_host)
    {
        [ -n "$lp" ] && { build_user_link "$user" "$lp" "$ip" "$port" "$obfs" "$sni" "$(render_tag "$user")" | awk -v h="$self" '{print h"\t"$0}'; }
        # Локальные ссылки доп. протоколов этого юзера.
        [ -n "$lp" ] && declare -F proto_user_uris >/dev/null 2>&1 && \
            proto_user_uris "$user" "$lp" "$ip" "$(render_tag "$user")" \
            | awk -v h="$self" '{print h"\t"$0}'
        # Дополнительные ключи via-прокси: тот же сервер, но отдельный email и
        # маршрут через прокси. В подписи — «> proxy».
        [ -n "$lp" ] && declare -F net_proxy_sub_links >/dev/null 2>&1 && \
            net_proxy_sub_links "$user" "$lp" "$ip" "$(render_tag "$user")" \
            | awk -v h="$self" '{print h"\t"$0}'
        # Ключи остальных нод кластера из манифестов пиров. Провенанс — имя
        # файла манифеста: это и есть хост ноды, к которой относится ключ.
        if [ -d "$PEERS_DIR" ]; then
            local _mf _ph
            for _mf in "$PEERS_DIR"/*.manifest; do
                [ -f "$_mf" ] || continue
                _ph=$(basename "$_mf" .manifest)
                awk -F'\t' -v u="$user" -v h="$_ph" '($1 "")==(u ""){print h"\t"$2}' "$_mf"
            done
        fi
        # Прямые ключи «своего прокси» (mode=direct).
        declare -F net_proxy_direct_keys >/dev/null 2>&1 && net_proxy_direct_keys "$user"
    } | awk -F'\t' 'NF>=2 && $2!=""' | sub_network_filter "$user" | grep -v '^$' | awk -v sd="$(_sub_desc_flag)" '
        {
          # Хвост Happ (?serverDescription=) Hiddify показывает как имя сервера.
          # Вырезаем его из ЛЮБОЙ ссылки — и своей, и чужой из манифеста.
          if (!sd) sub(/[?&]serverDescription=[^#]*$/,"")
          # Санитайз {protocol} от старых нод (см. regen_subscriptions).
          if (index($0,"{protocol}")>0) {
            lbl="KEY"
            if      ($0 ~ /^hysteria2:\/\//) lbl="HY2"
            else if ($0 ~ /^vless:\/\//)     lbl="VLESS"
            else if ($0 ~ /^ss:\/\//)        lbl="SS22"
            else if ($0 ~ /^tuic:\/\//)      lbl="TUIC"
            else if ($0 ~ /^trojan:\/\//)    lbl="TROJAN"
            gsub(/\{protocol\}/, lbl)
          }
          s=$0
          sub(/^[^/]*\/\//,"",s)   # убрать схему
          sub(/\/.*/,"",s)          # оставить user:pass@host:port
          n=split(s,p,"@"); hp=p[n] # host:port = после ПОСЛЕДНЕГО @
          if (!seen[hp]++) print $0
        }' | sub_prefer_sort "$user"
}

# Токен подписки юзера (создаёт при отсутствии). Высокоэнтропийный — он и есть
# «секрет» в ссылке https://домен/sub/<token>.
sub_token_for() {
    local user="$1" token
    touch "$SUBTOKENS_DB" 2>/dev/null
    token=$(awk -F: -v u="$user" '($1 "")==(u ""){print $2; exit}' "$SUBTOKENS_DB" 2>/dev/null)
    if [ -z "$token" ]; then
        token=$(pwgen -s 40 1)
        printf '%s:%s\n' "$user" "$token" >> "$SUBTOKENS_DB"
        secure_sub_files
        sub_link_meta_ensure "$user" "$token" 1 "" owner
    else
        # У старых профилей метаданных ещё нет — заводим строку основной
        # ссылки лениво, не перезаписывая уже изменённые параметры.
        sub_link_meta_ensure "$user" "$token" 1 "" owner
    fi
    printf '%s' "$token"
}
sub_token_remove() { sed -i "/^${1}:/d" "$SUBTOKENS_DB" 2>/dev/null; }

# ---- Параметры ссылки: devices, tg_id, kind --------------------------------
# Строка «user|token|devices|tg_id|kind|ts». Файл отдельный от subtokens.db:
# формат «user:token» читают все ноды, Web API и Caddy-сниппет, и добавлять в
# него поля значило бы чинить полтора десятка разборов ради одной фичи.
#
# devices — сколько устройств закреплено за ссылкой (1 по умолчанию). Это НЕ
# замена общему лимиту юзера: сумма по ссылкам не может превысить его. Так
# «одна ссылка = одно устройство» остаётся правилом по умолчанию, но семье
# можно выдать ссылку на два аппарата, не заводя вторую.
# tg_id — кому ссылка выдана (пусто — никому); kind — owner|device|family.
# ts — LWW для кластера; deleted — tombstone, чтобы снятая ссылка не воскресла
# из кэша соседа.

sub_link_meta_line() {   # user token -> строка или пусто
    [ -f "$SUBLINKS_FILE" ] || return 0
    awk -F'|' -v u="$1" -v t="$2" '($1 "")==(u "") && ($2 "")==(t ""){print; exit}' "$SUBLINKS_FILE" 2>/dev/null
}

# user token -> devices|tg_id|kind|ts (по умолчанию 1||device|0)
sub_link_meta_get() {
    local line d tg k ts
    line=$(sub_link_meta_line "$1" "$2")
    if [ -n "$line" ]; then
        IFS='|' read -r _ _ d tg k ts <<< "$line"
        printf '%s|%s|%s|%s' "${d:-1}" "${tg:-}" "${k:-device}" "${ts:-0}"
    else
        printf '1||device|0'
    fi
}

sub_link_devices() {
    local m; m=$(sub_link_meta_get "$1" "$2")
    IFS='|' read -r d _ <<< "$m"
    [[ "$d" =~ ^[0-9]+$ ]] && [ "$d" -ge 1 ] && printf '%s' "$d" || printf '1'
}

sub_link_tg_id() {
    local m; m=$(sub_link_meta_get "$1" "$2")
    IFS='|' read -r _ tg _ <<< "$m"
    printf '%s' "$tg"
}

sub_link_kind() {
    local m; m=$(sub_link_meta_get "$1" "$2")
    IFS='|' read -r _ _ k _ <<< "$m"
    printf '%s' "${k:-device}"
}

# Записать параметры. Пустой ts = наша правка (сейчас + публикация).
sub_link_meta_set() {   # user token devices tg_id kind [ts]
    local user="$1" token="$2" devices="$3" tg="$4" kind="$5" ts="${6:-}"
    [[ "$devices" =~ ^[0-9]+$ ]] && [ "$devices" -ge 1 ] || devices=1
    [[ "$tg" =~ ^[0-9]+$ ]] || tg=""
    case "$kind" in owner|device|family|deleted) ;; *) kind=device ;; esac
    [ -n "$token" ] || return 1
    if [ -z "$ts" ]; then
        ts=$(date +%s)
        # Не даём локальной правке проиграть более свежей записи пира при
        # расхождении часов: ts = max(сейчас, известный максимум+1).
        local max
        max=$( { [ -f "$SUBLINKS_FILE" ] && awk -F'|' -v u="$user" -v t="$token" \
                  '($1 "")==(u "") && ($2 "")==(t ""){print $6; exit}' "$SUBLINKS_FILE"
                [ -d "$PEERS_DIR" ] && awk -F'|' -v u="$user" -v t="$token" \
                  '($1 "")==(u "") && ($2 "")==(t ""){print $6; exit}' "$PEERS_DIR"/*.sublinks 2>/dev/null
              } | awk 'BEGIN{m=0} /^[0-9]+$/ && $1+0>m{m=$1+0} END{print m+0}' )
        [ "${max:-0}" -ge "$ts" ] 2>/dev/null && ts=$((max + 1))
    fi
    mkdir -p "$DATA_DIR" 2>/dev/null
    touch "$SUBLINKS_FILE" 2>/dev/null
    sed -i "/^${user}|${token}|/d" "$SUBLINKS_FILE" 2>/dev/null
    printf '%s|%s|%s|%s|%s|%s\n' "$user" "$token" "$devices" "$tg" "$kind" "$ts" >> "$SUBLINKS_FILE"
    chmod 600 "$SUBLINKS_FILE" 2>/dev/null || true
    [ -z "${6:-}" ] && declare -F publish_sublinks >/dev/null 2>&1 && publish_sublinks
    return 0
}

# Гарантировать строку параметров, не затирая уже существующую.
sub_link_meta_ensure() {   # user token [devices] [tg_id] [kind]
    [ -n "$(sub_link_meta_line "$1" "$2")" ] && return 0
    sub_link_meta_set "$1" "$2" "${3:-1}" "${4:-}" "${5:-device}"
}

sub_link_meta_del() {   # user token [ts]
    sub_link_meta_set "$1" "$2" 1 "" deleted "${3:-}"
}

# ---- Несколько ссылок подписки на юзера (по одной на устройство/человека) ----
# У юзера может быть несколько токенов (строк «user:token» в SUBTOKENS_DB) — все
# отдают один и тот же набор ключей. Разные токены нужны, чтобы раздать подписку
# нескольким людям и по логам Caddy видеть IP отдельно по каждой ссылке.

# Все ЛОКАЛЬНЫЕ токены юзера (первый — основной, созданный sub_token_for).
sub_tokens_all() { awk -F: -v u="$1" '($1 "")==(u ""){print $2}' "$SUBTOKENS_DB" 2>/dev/null; }

# Токены юзера ПО ВСЕМУ КЛАСТЕРУ (локальные + кэш пиров). Это список того, что
# нода ОБЯЗАНА обслуживать (подписки, пароли слотов, заголовки Caddy), а не
# список устройств: см. sub_links_used.
sub_tokens_cluster() {
    { sub_tokens_all "$1"
      [ -d "$PEERS_DIR" ] && awk -F: -v u="$1" '($1 "")==(u ""){print $2}' "$PEERS_DIR"/*.subtokens 2>/dev/null; } \
    | grep -v '^$' | sort -u
}

# Доп. токены ПИРОВ: в файле каждой ноды ПЕРВАЯ строка юзера — её собственный
# основной токен (свой основной заводит каждая нода, см. regen_user_subscription).
# Это копии одной и той же подписки, а не купленные ссылки, и считать их за
# устройства нельзя: в кластере из N нод человек терял бы N−1 оплаченных
# устройств и не мог бы добавить то, за что заплатил (P-101).
sub_peer_extra_tokens() {   # user
    [ -d "$PEERS_DIR" ] || return 0
    local f
    for f in "$PEERS_DIR"/*.subtokens; do
        [ -f "$f" ] || continue
        awk -F: -v u="$1" '($1 "")==(u "") && ++n > 1 {print $2}' "$f" 2>/dev/null
    done
}

# Сколько ссылок-устройств у юзера занято: свои (основная + доп.) плюс доп.
# ссылки, выданные другими нодами.
sub_links_used() {   # user
    local tok n=0
    while IFS= read -r tok; do
        [ -n "$tok" ] || continue
        [ "$(sub_link_kind "$1" "$tok")" = "deleted" ] && continue
        n=$((n + 1))
    done < <({ sub_tokens_all "$1"; sub_peer_extra_tokens "$1"; })
    echo "$n"
}

# Персональный лимит юзера как он записан (0 = «нет персонального»).
sub_links_quota() { local d; d=$(get_user_devices "$1"); echo "${d:-1}"; }

# Эффективный лимит ссылок: персональный, а при 0 — глобальный POOL_LIMIT
# (если задан) и жёсткий потолок. Без потолка devices=0 означал бы «создавай
# токены без конца».
sub_links_allowed() {   # user
    local d pool hard
    d=$(sub_links_quota "$1")
    hard="${SUB_LINKS_HARD_MAX:-20}"
    if [ "${d:-0}" -gt 0 ] 2>/dev/null; then echo "$d"; return; fi
    pool=0
    declare -F node_get >/dev/null 2>&1 && pool=$(node_get POOL_LIMIT 2>/dev/null)
    [[ "$pool" =~ ^[0-9]+$ ]] || pool=0
    if [ "$pool" -gt 0 ] 2>/dev/null && [ "$pool" -lt "$hard" ]; then echo "$pool"; else echo "$hard"; fi
}

# Сколько устройств закреплено за ссылками (сумма devices по своим и доп.
# ссылкам пиров). Основные токены пиров в счёт не идут — это копии подписки.
sub_links_allocated() {   # user
    local tok sum=0
    while IFS= read -r tok; do
        [ -n "$tok" ] || continue
        [ "$(sub_link_kind "$1" "$tok")" = "deleted" ] && continue
        sum=$((sum + $(sub_link_devices "$1" "$tok")))
    done < <({ sub_tokens_all "$1"; sub_peer_extra_tokens "$1"; } | sort -u)
    echo "$sum"
}

sub_links_family() {   # user -> сколько ссылок с участником/семейных
    local tok n=0 tg k
    while IFS= read -r tok; do
        [ -n "$tok" ] || continue
        k=$(sub_link_kind "$1" "$tok"); tg=$(sub_link_tg_id "$1" "$tok")
        [ "$k" = "family" ] || [ -n "$tg" ] && n=$((n + 1))
    done < <({ sub_tokens_all "$1"; sub_peer_extra_tokens "$1"; } | sort -u)
    echo "$n"
}

# Одна сводка для TUI, API и заголовков подписки:
#   used|quota|limit|allocated|free|family
# quota — как записано (0 = без персонального), limit — эффективный потолок.
sub_links_summary() {   # user
    local used quota limit allocated free family
    used=$(sub_links_used "$1")
    quota=$(sub_links_quota "$1")
    limit=$(sub_links_allowed "$1")
    allocated=$(sub_links_allocated "$1")
    free=$((limit - allocated)); [ "$free" -lt 0 ] && free=0
    family=$(sub_links_family "$1")
    printf '%s|%s|%s|%s|%s|%s' "$used" "$quota" "$limit" "$allocated" "$free" "$family"
}

# ---- Слоты: у каждой доп. ссылки свой пароль (docs/design/SLOTS) ----
# Устройство опознаётся по КРЕДУ, а не по адресу: за домашним NAT адрес один на
# всех, и продавать по нему устройства нельзя. Слот = токен подписки, пароль
# слота выводится из пароля юзера и самого токена.
#
# Почему так, а не «слот N по номеру»: номер пришлось бы хранить и держать
# одинаковым на всех нодах, а при добавлении ссылки — не сдвигать чужие. Токен
# уже уникален, уже синхронизируется по кластеру и не меняется, поэтому любая
# нода получает тот же пароль без единого нового поля в обмене.
#
# Основной (первый) токен остаётся на БАЗОВОМ пароле юзера: ровно его печатает
# меню «получить ссылку», и уже розданные ключи не должны протухнуть.
sub_token_password() {   # user token -> пароль слота ("" если нет базового)
    local user="$1" token="$2" base
    [ -n "$token" ] || return 1
    base=$(get_user_password "$user")
    [ -n "$base" ] || return 1
    printf '%s|%s' "$base" "$token" | sha256sum 2>/dev/null | cut -c1-32
}

# id слота для API Hysteria: «user.<8 hex>». Именно его печатает auth-скрипт, и
# по нему движок ведёт СЕССИИ отдельно для каждой ссылки — это единственный
# способ отличить два устройства за одним адресом (guide/SLOTS.md §6).
# Суффикс — хеш токена, а не сам токен: 8 hex-символов однозначно опознаются
# регуляркой при сворачивании id обратно в юзера, а имена юзеров точек не
# содержат вовсе. Базовый пароль слот-id НЕ получает — он остаётся просто
# именем юзера, поэтому накопленный трафик и история не рвутся.
sub_token_slotid() {   # user token -> «user.xxxxxxxx»
    local user="$1" token="$2" h
    [ -n "$token" ] || return 1
    h=$(printf '%s' "$token" | sha256sum 2>/dev/null | cut -c1-8)
    [ -n "$h" ] || return 1
    printf '%s.%s' "$user" "$h"
}

# Справочник паролей слотов для скрипта аутентификации:
#   «user|пароль|токен|id|max_sessions».
# Берём ВСЕ токены юзера по кластеру, включая свой основной: пароль слота обязан
# приниматься на ЛЮБОЙ ноде. В подписке слота лежат ключи всех нод, и если бы
# нода принимала только «свои» токены, устройство подключилось бы к одной ноде и
# получило отказ на остальных. Все ноды считают пароль из одних и тех же данных
# (пароль юзера + токен, оба синхронны), поэтому таблицы совпадают без обмена.
# max_sessions — сколько устройств закреплено за ссылкой; auth сравнивает с ним
# живые сессии, когда на ноде включён SLOT_REJECT. Пустое поле = 1.
write_slotpass_db() {
    local tmp="${SLOTPASS_DB}.tmp.$BASHPID" user token owner group maxs
    : > "$tmp" 2>/dev/null || return 0
    while IFS= read -r user; do
        [ -n "$user" ] || continue
        while IFS= read -r token; do
            [ -n "$token" ] || continue
            # Tombstone сильнее кэша subtokens соседа: снятая ссылка не должна
            # приниматься, даже если её токен ещё лежит в чужом файле.
            [ "$(sub_link_kind "$user" "$token")" = "deleted" ] && continue
            maxs=$(sub_link_devices "$user" "$token")
            printf '%s|%s|%s|%s|%s\n' "$user" "$(sub_token_password "$user" "$token")" \
                "$token" "$(sub_token_slotid "$user" "$token")" "${maxs:-1}" >> "$tmp"
        done < <(sub_tokens_cluster "$user")
    done < <(cut -d: -f1 "$USERS_DB" 2>/dev/null | grep -v '^$' | sort -u)
    mv "$tmp" "$SLOTPASS_DB" 2>/dev/null || { rm -f "$tmp"; return 0; }
    # Читает файл процесс hysteria (скрипт аутентификации) — права как у users.db.
    if declare -F service_identity >/dev/null 2>&1; then
        read -r owner group < <(service_identity)
        [ -n "$owner" ] && chown "${owner}:${group}" "$SLOTPASS_DB" 2>/dev/null
    fi
    chmod 640 "$SLOTPASS_DB" 2>/dev/null || true
}

# Создать новую доп. ссылку (токен). Печатает новый токен или пусто при отказе.
# devices — сколько устройств закрепить (по умолчанию 1); сумма по ссылкам не
# может превысить эффективный лимит юзера.
sub_link_add() {   # user [devices] [tg_id] [kind] -> token | ""
    local user="$1" devices="${2:-1}" tg="${3:-}" kind="${4:-device}"
    local allowed allocated token
    [[ "$devices" =~ ^[0-9]+$ ]] && [ "$devices" -ge 1 ] || devices=1
    [[ "$tg" =~ ^[0-9]+$ ]] || tg=""
    case "$kind" in owner|device|family) ;; *) kind=device ;; esac
    [ -n "$tg" ] && [ "$kind" = "device" ] && kind=family
    sub_token_for "$user" >/dev/null           # гарантируем основной токен
    allowed=$(sub_links_allowed "$user")
    allocated=$(sub_links_allocated "$user")
    if [ $((allocated + devices)) -gt "${allowed:-0}" ] 2>/dev/null; then
        return 1                               # нет свободных устройств
    fi
    token=$(pwgen -s 40 1)
    printf '%s:%s\n' "$user" "$token" >> "$SUBTOKENS_DB"
    secure_sub_files
    sub_link_meta_set "$user" "$token" "$devices" "$tg" "$kind"
    write_slotpass_db      # пароль новой ссылки должен работать сразу
    printf '%s' "$token"
}

# Изменить параметры существующей ссылки. Основную не удаляем, но её devices
# менять можно: это единственный способ отдать владельцу два своих аппарата.
sub_link_set_meta() {   # user token [devices] [tg_id] [kind]
    local user="$1" token="$2" devices="${3:-}" tg="${4:-}" kind="${5:-}"
    [ -n "$token" ] || return 2
    sub_tokens_all "$user" | grep -qxF "$token" || return 2
    local old m
    m=$(sub_link_meta_get "$user" "$token")
    IFS='|' read -r old _ _ _ <<< "$m"
    [ -n "$devices" ] || devices="$old"
    [[ "$devices" =~ ^[0-9]+$ ]] && [ "$devices" -ge 1 ] || return 1
    [ -n "$tg" ] || tg=$(sub_link_tg_id "$user" "$token")
    [ -n "$kind" ] || kind=$(sub_link_kind "$user" "$token")
    local allowed allocated
    allowed=$(sub_links_allowed "$user")
    allocated=$(sub_links_allocated "$user")
    if [ $((allocated - old + devices)) -gt "${allowed:-0}" ] 2>/dev/null; then
        return 1                               # не влезает в свободные устройства
    fi
    sub_link_meta_set "$user" "$token" "$devices" "$tg" "$kind"
    write_slotpass_db
    return 0
}

sub_link_set_devices() { sub_link_set_meta "$1" "$2" "$3" "" ""; }

# Удалить конкретную ссылку (токен) юзера. Основной (первый) токен не удаляем,
# чтобы у юзера всегда оставалась рабочая подписка.
sub_link_remove() {   # user token
    local user="$1" token="$2" primary
    valid_token "$token" 2>/dev/null || return 1
    primary=$(sub_token_for "$user")
    [ "$token" = "$primary" ] && return 2      # основной токен не трогаем
    sub_tokens_all "$user" | grep -qxF "$token" || return 1
    sed -i "/^${user}:${token}\$/d" "$SUBTOKENS_DB" 2>/dev/null
    sub_link_meta_del "$user" "$token"
    rm -f "$WEBROOT/sub/$token" 2>/dev/null
    secure_sub_files
    return 0
}

# Лимит устройств упал — лишние ссылки обязаны умереть вместе с ним (P-100).
# Ссылка проверяется на лимит ОДИН раз, при выдаче (sub_link_add), и дальше
# живёт сама по себе. Пока лимит не резал токены, проданное или отобранное
# устройство продолжало работать по уже розданной ссылке ровно столько, сколько
# человек её хранит: свой слот, свой пароль, никакой проверки после выдачи.
#
# Режем СВОИ доп. токены, начиная с самых новых: основной не трогаем никогда
# (человек остаётся без подписки), чужие принадлежат выдавшей их ноде — она
# подрежет их у себя, когда до неё дойдёт новый лимит (запись лимита кластерная).
sub_links_prune() {   # user -> сколько ссылок снято
    local user="$1" limit allocated tok primary devices excess changed=0 gone=0
    limit=$(sub_links_allowed "$user")
    [ "${limit:-0}" -gt 0 ] 2>/dev/null || { echo 0; return 0; }
    primary=$(sub_token_for "$user")
    allocated=$(sub_links_allocated "$user")
    # Сначала ужимаем devices у самых новых доп. ссылок: сохранить ссылку
    # (и семейную привязку) лучше, чем удалить её целиком.
    while [ "$allocated" -gt "$limit" ]; do
        excess=$((allocated - limit))
        tok=""
        while IFS= read -r t; do
            [ "$t" = "$primary" ] && continue
            devices=$(sub_link_devices "$user" "$t")
            if [ "$devices" -gt 1 ]; then
                local newd=$((devices - excess)); [ "$newd" -lt 1 ] && newd=1
                sub_link_set_devices "$user" "$t" "$newd" >/dev/null 2>&1 && { changed=1; break; }
            fi
        done < <(sub_tokens_all "$user" | tac 2>/dev/null || sub_tokens_all "$user")
        [ "$changed" = 1 ] && { allocated=$(sub_links_allocated "$user"); continue; }
        # Ужать нечего — снимаем самую новую доп. ссылку. Основную не трогаем.
        tok=$(sub_tokens_all "$user" | tail -n1)
        [ -n "$tok" ] && [ "$tok" != "$primary" ] || break
        sub_link_remove "$user" "$tok" || break
        gone=$((gone + 1)); changed=1
        allocated=$(sub_links_allocated "$user")
    done
    # Если осталась только основная и она больше лимита — ужимаем её.
    allocated=$(sub_links_allocated "$user")
    if [ "$allocated" -gt "$limit" ]; then
        devices=$(sub_link_devices "$user" "$primary")
        [ "$devices" -gt "$limit" ] && sub_link_set_devices "$user" "$primary" "$limit" >/dev/null 2>&1 && changed=1
    fi
    # Пароль слота обязан умереть вместе со ссылкой: файл подписки уже удалён,
    # но у устройства ключ давно сохранён локально, и пускает его именно этот
    # справочник. Ждать общего sub_refresh нельзя — это ещё минута доступа.
    if [ "$changed" = 1 ]; then
        write_slotpass_db
        declare -F publish_subtokens >/dev/null 2>&1 && publish_subtokens
        declare -F publish_sublinks >/dev/null 2>&1 && publish_sublinks
        declare -F sub_titles_refresh >/dev/null 2>&1 && sub_titles_refresh
        declare -F cluster_nudge_peers >/dev/null 2>&1 && cluster_nudge_peers
    fi
    echo "$gone"
}

# Фильтр протоколов для конкретного юзера (stdin → stdout). Демо-профилю — всё,
# кроме TUIC: его в конфиг sing-box не кладём (рестарт на каждое демо, нет
# пер-юзерного учёта трафика — см. _proto_skip_tuic_user). Остальное у демо как
# у всех: Hysteria читает users.db на каждом подключении, Xray меняет юзеров на
# лету. Без VLESS демо было бесполезно там, где Hysteria режут.
sub_filter_protocols() {   # user
    if declare -F demo_is >/dev/null 2>&1 && demo_is "$1"; then
        grep -v '^tuic://'
    else
        cat
    fi
}

# Единый порядок серверов во всей подписке: host → протокол → порт. Без него
# каждая нода собирала список в своём порядке (свои ключи первыми, потом чужие
# манифесты как лёг глоб), и один и тот же юзер видел РАЗНЫЙ порядок серверов в
# зависимости от того, к какой ноде его подсоединил клиент. «Сервер по
# умолчанию» — это первая строка подписки (см. sub_prefer_sort), поэтому
# нестабильный порядок выглядел как неработающий выбор.
# Сортировка ДО sub_prefer_sort: выбранный ключ всё равно поднимается наверх,
# а остальные идут одинаково на всех нодах. Схемы одного хоста различаются
# рангом, чтобы HY2/VLESS/Trojan/SS/TUIC не перемешивались портом.
sub_order_links() {   # stdin → stdout
    awk '
        {
          scheme = tolower(substr($0, 1, index($0, "://") - 1))
          s = $0
          sub(/^[^\/]*\/\//, "", s)
          sub(/[\/?#].*/, "", s)          # убрать путь/квери/фрагмент
          n = split(s, p, "@"); hp = p[n] # host:port — после ПОСЛЕДНЕГО @
          host = hp; port = ""
          if (host ~ /^\[/) {             # IPv6-литерал [::1]:443
            i = index(host, "]")
            if (i) { port = substr(host, i + 1); sub(/^:/, "", port); host = substr(host, 1, i) }
          } else if (host ~ /:/) {
            port = host; sub(/^.*:/, "", port); sub(/:.*/, "", host)
          }
          if (port !~ /^[0-9]+$/) port = 0
          rank = 9
          if      (scheme == "hysteria2") rank = 1
          else if (scheme == "vless")     rank = 2
          else if (scheme == "trojan")    rank = 3
          else if (scheme == "ss")        rank = 4
          else if (scheme == "tuic")      rank = 5
          printf "%s\x1f%02d\x1f%05d\x1f%s\n", tolower(host), rank, port, $0
        }' | LC_ALL=C sort -t $'\x1f' -k1,1 -k2,2 -k3,3 | cut -d $'\x1f' -f4-
}

# Предпочитаемый ключ юзера — первой строкой (stdin → stdout, остальной порядок
# сохраняется). Клиент выбирает сервер позицией в подписке, а не в приложении:
# часть клиентов (проверено на Happ) при каждом включении берёт верхний ключ и
# выбор пользователя не помнит (P-76). Совпадение — по «host/схема»: host это то,
# по чему кабинет и так группирует ключи по серверам (parse_direct_link в
# webapi/wa_dispatch.py), а схема отличает VLESS от Hysteria2 на одной ноде.
# Предпочтения нет или ключ исчез (нода отвалилась, протокол выключен) — список
# идёт как собрался, без ошибки.
sub_prefer_sort() {   # user
    local pref=""
    declare -F get_user_prefer >/dev/null 2>&1 && pref=$(get_user_prefer "$1")
    [ -n "$pref" ] || { cat; return 0; }
    awk -v pref="$pref" '
        {
          scheme = tolower(substr($0, 1, index($0, "://") - 1))
          s = $0
          sub(/^[^/]*\/\//, "", s)     # убрать схему
          sub(/[/?#].*/, "", s)        # оставить user:pass@host:port
          n = split(s, p, "@"); hp = p[n]   # host:port — после ПОСЛЕДНЕГО @
          sub(/:.*/, "", hp)           # порт не различает ключи одного сервера
          if (!hit && (hp "/" scheme) == pref) hit = $0; else rest[++k] = $0
        }
        END { if (hit) print hit; for (i = 1; i <= k; i++) print rest[i] }'
}

# Полный перевыпуск доступа: новая ссылка + новые ключи ВСЕХ протоколов на ВСЕХ
# нодах. Жмут при утечке, поэтому убиваем ВСЕ токены юзера (включая доп. ссылки —
# розданное считаем скомпрометированным). Печатает новую ссылку.
reset_subscription() {   # user -> url
    local user="$1" tok
    sub_enabled || return 1
    db_user_exists "$user" || is_user_disabled "$user" || return 1
    while IFS= read -r tok; do
        [ -n "$tok" ] && rm -f "$WEBROOT/sub/$tok" 2>/dev/null
    done < <(sub_tokens_all "$user")
    sub_token_remove "$user"
    sub_token_for "$user" >/dev/null                    # новый основной токен
    # Ключи всех протоколов производны от пароля (proto_uuid/proto_upsk), так что
    # ротация пароля инвалидирует их разом; внутри — кик и sub_refresh.
    change_user_password "$user" >/dev/null || return 1
    declare -F pwreset_mark >/dev/null 2>&1 && pwreset_mark "$user"
    subscription_url "$user"
}

# Готовая ссылка-подписка для юзера.
subscription_url() {
    local user="$1"
    sub_enabled || return 1
    printf 'https://%s/sub/%s\n' "$(node_host)" "$(sub_token_for "$user")"
}

# Публикует манифест ЭТОЙ ноды: «user<TAB>uri» по всем локальным юзерам. Его
# забирают другие ноды (за заголовком X-Cluster-Auth) и подмешивают в подписку.
publish_manifest() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/cluster"
    # {online} в шаблоне подписи — обновляем онлайн ЭТОЙ ноды (CACHED_ONLINE),
    # его печём в свои ключи. Онлайн чужих нод приходит уже испечённым в их
    # манифестах (их обновляет cluster_online_sync).
    _tag_needs_online && refresh_online
    local tmp="$WEBROOT/cluster/manifest.tmp.$BASHPID" u p node ip port obfs sni
    node=$(node_name)
    # Параметры сервера считаем один раз (get_ip дёргает сеть) и переиспользуем.
    ip=$(link_host); port=$(get_port); obfs=$(get_obfs_pass); sni=$(get_sni)
    : > "$tmp"
    local _proto_on=0
    declare -F proto_any_enabled >/dev/null 2>&1 && proto_any_enabled && _proto_on=1
    while IFS=: read -r u p; do
        [ -n "$u" ] || continue
        printf '%s\t%s\n' "$u" "$(build_user_link "$u" "$p" "$ip" "$port" "$obfs" "$sni" "$(render_tag "$u")")" >> "$tmp"
        # Доп. протоколы (VLESS/SS2022/TUIC) — по строке на протокол, тем же
        # форматом «user<TAB>uri», чтобы пиры подмешали их в подписку так же, как
        # hysteria2://. Адрес/подпись — те же, что у основного ключа.
        if [ "$_proto_on" = 1 ]; then
            local _puri
            while IFS= read -r _puri; do
                [ -n "$_puri" ] || continue
                printf '%s\t%s\n' "$u" "$_puri" >> "$tmp"
            done < <(proto_user_uris "$u" "$p" "$ip" "$(render_tag "$u")")
            if declare -F net_proxy_sub_links >/dev/null 2>&1; then
                while IFS= read -r _puri; do
                    [ -n "$_puri" ] || continue
                    printf '%s\t%s\n' "$u" "$_puri" >> "$tmp"
                done < <(net_proxy_sub_links "$u" "$p" "$ip" "$(render_tag "$u")")
            fi
        fi
    done < "$USERS_DB"
    mv "$tmp" "$WEBROOT/cluster/manifest"
    secure_web_files
}

# Пересобирает файлы подписки для всех известных юзеров: локальные ключи +
# ключи из кэшированных манифестов пиров. Дедуп по host:port.
# Все юзеры, которым положена подписка: наши + пришедшие из манифестов пиров.
sub_all_users() {
    {
        cut -d: -f1 "$USERS_DB" 2>/dev/null
        [ -d "$PEERS_DIR" ] && awk -F'\t' '{print $1}' "$PEERS_DIR"/*.manifest 2>/dev/null
    } | grep -v '^$' | sort -u
}

# Пересобрать подписку ОДНОГО юзера. Вынесено из regen_subscriptions: полный
# проход по всем юзерам стоит десятки секунд (на 15 юзерах замерено 44 с), а
# добавление или снятие ссылки-устройства из мини-аппа должно отвечать сразу.
# ip/port/obfs/sni можно передать (общий проход их уже посчитал), иначе берём из
# конфига сами.
regen_user_subscription() {   # user [ip port obfs sni]
    local user="$1"
    local ip="${2:-$(link_host)}" port="${3:-$(get_port)}"
    local obfs="${4:-$(get_obfs_pass)}" sni="${5:-$(get_sni)}"
    local lp content tok toks cst primary locals tokpass tokcontent self _mf _ph
    [ -n "$user" ] || return 0
    self=$(node_host)
    # Точка правды: для удалённого/отключённого по кластеру отдаём ПУСТУЮ
    # подписку (клиент остаётся без серверов), даже если он ещё «висит» в кэше
    # манифеста пира. Так отключение/удаление действует сразу, не дожидаясь
    # пиров. Важно перезаписать токены пустым, а не пропустить — иначе остался
    # бы старый файл подписки с рабочими ключами.
    cst=""
    declare -F cstate_get >/dev/null 2>&1 && cst=$(cstate_get "$user")
    if [ "$cst" = "deleted" ] || [ "$cst" = "disabled" ]; then
        content=""
    else
        lp=$(get_user_password "$user")
        content=$(
            {
                [ -n "$lp" ] && { build_user_link "$user" "$lp" "$ip" "$port" "$obfs" "$sni" "$(render_tag "$user")" | awk -v h="$self" '{print h"\t"$0}'; }
                # Локальные ссылки доп. протоколов этого юзера (VLESS/SS2022/TUIC).
                [ -n "$lp" ] && declare -F proto_user_uris >/dev/null 2>&1 && \
                    proto_user_uris "$user" "$lp" "$ip" "$(render_tag "$user")" \
                    | awk -v h="$self" '{print h"\t"$0}'
                # Дополнительные ключи via-прокси (отдельный email + «> proxy»).
                [ -n "$lp" ] && declare -F net_proxy_sub_links >/dev/null 2>&1 && \
                    net_proxy_sub_links "$user" "$lp" "$ip" "$(render_tag "$user")" \
                    | awk -v h="$self" '{print h"\t"$0}'
                if [ -d "$PEERS_DIR" ]; then
                    [ -d "$PEERS_DIR" ] && for _mf in "$PEERS_DIR"/*.manifest; do
                        [ -f "$_mf" ] || continue
                        _ph=$(basename "$_mf" .manifest)
                        awk -F'\t' -v u="$user" -v h="$_ph" '($1 "")==(u ""){print h"\t"$2}' "$_mf"
                    done
                fi
                declare -F net_proxy_direct_keys >/dev/null 2>&1 && net_proxy_direct_keys "$user"
            } | awk -F'\t' 'NF>=2 && $2!=""' | sub_network_filter "$user" | sub_filter_protocols "$user" | grep -v '^$' | awk -v sd="$(_sub_desc_flag)" '
                {
                  # Хвост Happ (?serverDescription=) Hiddify показывает как имя
                  # сервера. Вырезаем из ЛЮБОЙ ссылки: и своей, и пришедшей из
                  # манифеста пира (там фрагмент уже испечён). См. sub_frag.
                  if (!sd) sub(/[?&]serverDescription=[^#]*$/,"")
                  # Санитайз: старые ноды кластера не умеют подставлять
                  # {protocol} и присылают его литералом. Символы {} в
                  # #фрагменте ломают парсер клиента, и такие ключи (а с
                  # ними и вся нода) пропадают из подписки. Заменяем на метку
                  # по схеме URI, пока пиры не обновятся.
                  if (index($0,"{protocol}")>0) {
                    lbl="KEY"
                    if      ($0 ~ /^hysteria2:\/\//) lbl="HY2"
                    else if ($0 ~ /^vless:\/\//)     lbl="VLESS"
                    else if ($0 ~ /^ss:\/\//)        lbl="SS22"
                    else if ($0 ~ /^tuic:\/\//)      lbl="TUIC"
                    else if ($0 ~ /^trojan:\/\//)    lbl="TROJAN"
                    gsub(/\{protocol\}/, lbl)
                  }
                  s=$0
                  sub(/^[^/]*\/\//,"",s)   # убрать схему hysteria2://
                  sub(/\/.*/,"",s)          # убрать путь/квери/фрагмент -> user:pass@host:port
                  n=split(s,p,"@"); hp=p[n]  # host:port = после ПОСЛЕДНЕГО @ (пароль может содержать @)
                  if (!seen[hp]++) print $0
                }' | sub_prefer_sort "$user"
        )
    fi
    # ВАЖНО: пишем подписку под ВСЕ токены юзера (наш + токены пиров). Так
    # уже розданная ссылка НИКОГДА не ломается, даже если на другой ноде у
    # юзера свой токен. Свой токен обязателен — создаём, если нет. Для
    # УДАЛЁННОГО свой токен НЕ создаём (иначе воскреснет) — только перезапишем
    # пустым уже существующие токены пиров.
    if [ "$cst" = "deleted" ]; then
        toks=$( [ -d "$PEERS_DIR" ] && awk -F: -v u="$user" '($1 "")==(u ""){print $2}' "$PEERS_DIR"/*.subtokens 2>/dev/null )
    else
        toks=$(
            sub_token_for "$user" >/dev/null    # гарантируем основной токен
            sub_tokens_all "$user"              # ВСЕ локальные токены (доп. ссылки)
            [ -d "$PEERS_DIR" ] && awk -F: -v u="$user" '($1 "")==(u ""){print $2}' "$PEERS_DIR"/*.subtokens 2>/dev/null
        )
    fi
    toks=$(printf '%s\n' "$toks" | grep -v '^$' | sort -u)
    # Каждая ссылка — свой слот со своим паролем Hysteria (docs/design/SLOTS).
    # Основной токен отдаёт базовый пароль (см. sub_token_password), остальные —
    # производный: подменяем userinfo в hysteria2:// уже готовых строк, включая
    # ключи ПИРОВ из манифестов. Пиры считают тот же пароль из тех же данных,
    # поэтому менять формат обмена не понадобилось.
    # Доп. протоколы (Xray/TUIC) слотов не получают: их движки всё равно не
    # умеют отказать на занятом слоте (guide/DEVICE-LIMITS.md §5), а
    # пер-слотовые креды размножили бы юзеров в конфигах и сломали бы учёт
    # трафика, который ведётся по имени.
    # Пароль слота подставляем ТОЛЬКО в свои доп. токены (их заводит
    # sub_link_add — это и есть «ссылка на устройство»). Основной токен и
    # токены, выданные другими нодами, отдают базовый пароль как раньше:
    # чужой токен у нас «доп.», а у той ноды — основной, и подсунь мы туда
    # свой пароль слота, устройство пришло бы к ней с кредом, которого она
    # для этого токена не ждёт. Слот живёт на ноде, которая его выдала.
    primary=$(awk -F: -v u="$user" '($1 "")==(u ""){print $2; exit}' "$SUBTOKENS_DB" 2>/dev/null)
    locals=$(sub_tokens_all "$user")
    while IFS= read -r tok; do
        # Токен становится именем файла, а часть списка — из кэша пиров. Вход
        # в кэш уже отсеял негодное (peer_pull), это вторая линия (P-138).
        valid_token "$tok" || continue
        tokpass=""
        [ -n "$content" ] && [ "$tok" != "$primary" ] \
            && printf '%s\n' "$locals" | grep -qxF "$tok" \
            && tokpass=$(sub_token_password "$user" "$tok")
        if [ -n "$tokpass" ]; then
            tokcontent=$(printf '%s\n' "$content" | awk -v u="$user" -v p="$tokpass" \
                '/^hysteria2:\/\// { sub(/^hysteria2:\/\/[^@]*@/, "hysteria2://" u ":" p "@") } {print}' | base64 -w0)
        else
            tokcontent=$(printf '%s\n' "$content" | grep -v '^$' | base64 -w0)
        fi
        printf '%s' "$tokcontent" > "$WEBROOT/sub/$tok"
    done <<< "$toks"
}

# Изменилось ли хоть что-то, из чего собираются манифест и подписки?
# Полный перевыпуск на полутора десятках юзеров стоит около 13 с CPU, а крон
# --online-sync зовёт его КАЖДУЮ минуту — только ради плейсхолдера {online} в
# подписи ключа. В остальном входы статичны: пароли, токены, порты, ключи
# протоколов. Считаем дешёвую подпись входов (один md5sum) и, если она та же,
# пропускаем перевыпуск. Страховка от «вход забыли внести в подпись» —
# безусловный перевыпуск в cluster_sync (раз в 5 минут).
_subs_inputs_changed() {
    local sig prev=""
    sig=$( { node_online_count
             cat "$USERS_DB" "$DISABLED_FILE" "$NODE_CONF" "${PROTO_CONF:-/dev/null}" \
                 "$SUBTOKENS_DB" "$SUBLINKS_FILE" "$CLUSTER_STATE_FILE" "$DEMOS_DB" \
                 "$USERLIMITS_FILE" "$NETACCESS_FILE" "$NETPROFILE_FILE" \
                 "$NETSLOTS_FILE" "$NETPROXY_FILE" "$NETPROXY_DIRECT_FILE" \
                 "$NETORDER_FILE" "$SERVER_ACCESS_FILE" 2>/dev/null
             cat "$PEERS_DIR"/*.manifest "$PEERS_DIR"/*.subtokens "$PEERS_DIR"/*.sublinks 2>/dev/null
             cat "$PEERS_DIR"/*.netaccess "$PEERS_DIR"/*.netprofile \
                 "$PEERS_DIR"/*.netslots "$PEERS_DIR"/*.netproxy \
                 "$PEERS_DIR"/*.netproxydirect "$PEERS_DIR"/*.netorder \
                 "$PEERS_DIR"/*.serveraccess 2>/dev/null
           } | md5sum 2>/dev/null | cut -d' ' -f1 )
    [ -n "$sig" ] || return 0                  # не смогли посчитать — не рискуем
    [ -f "$SUBS_SIG_FILE" ] && IFS= read -r prev < "$SUBS_SIG_FILE"
    [ "$sig" = "$prev" ] && return 1
    printf '%s\n' "$sig" > "$SUBS_SIG_FILE"
    return 0
}

regen_subscriptions() {
    sub_enabled || return 0
    mkdir -p "$WEBROOT/sub"
    secure_sub_files
    # {online} в шаблоне подписи/названия — обновляем онлайн ЭТОЙ ноды
    # (CACHED_ONLINE), его печём в свои ключи. Онлайн чужих нод приходит уже
    # испечённым в их манифестах (их обновляет cluster_online_sync).
    { _tag_needs_online || _title_needs_online; } && refresh_online

    local users
    users=$(sub_all_users)

    local user lp node ip port obfs sni content tok toks cst
    node=$(node_name)
    ip=$(link_host); port=$(get_port); obfs=$(get_obfs_pass); sni=$(get_sni)
    while IFS= read -r user; do
        [ -n "$user" ] || continue
        regen_user_subscription "$user" "$ip" "$port" "$obfs" "$sni"
    done <<< "$users"

    # Справочник паролей слотов — рядом с подписками: скрипт аутентификации
    # обязан принимать ровно то, что мы только что раздали.
    write_slotpass_db

    # Чистим ТОЛЬКО действительно осиротевшие токены: которых нет ни в нашей базе,
    # ни в кэше токенов пиров (т.е. юзер удалён везде). Иначе бы ломали чужие ссылки.
    if [ -d "$WEBROOT/sub" ]; then
        local valid bn
        valid=$(
            cut -d: -f2 "$SUBTOKENS_DB" 2>/dev/null
            [ -d "$PEERS_DIR" ] && awk -F: '{print $2}' "$PEERS_DIR"/*.subtokens 2>/dev/null
        )
        valid=$(printf '%s\n' "$valid" | grep -v '^$' | sort -u)
        for f in "$WEBROOT/sub"/*; do
            [ -f "$f" ] || continue
            bn=$(basename "$f")
            printf '%s\n' "$valid" | grep -qxF "$bn" || rm -f "$f"
        done
    fi
    secure_web_files

    # Название профиля с плейсхолдерами живёт в map «токен → название»: состав
    # токенов только что мог поменяться. Перечитываем Caddy ТОЛЬКО если сниппет
    # реально изменился — regen вызывается по крону, лишний reload ни к чему.
    if write_sub_titles && [ -f "$CADDYFILE" ]; then
        systemctl reload caddy 2>/dev/null || true
    fi
}

# Публикует токены подписки для остальных нод (за X-Cluster-Auth).
publish_subtokens() {
    # В тестах/частичных наборах sub_enabled может быть не объявлен — тогда не
    # отказываем: файлы всё равно нужны вызывающему. В бою выключенная
    # подписка означает «ничего не публикуем».
    if declare -F sub_enabled >/dev/null 2>&1 && ! sub_enabled; then return 0; fi
    mkdir -p "$WEBROOT/cluster"
    cp -f "$SUBTOKENS_DB" "$WEBROOT/cluster/subtokens" 2>/dev/null || true
    # Параметры ссылок (devices/tg_id/kind) едут рядом: без них сосед не знает,
    # сколько устройств закреплено за ссылкой и кому она выдана.
    publish_sublinks
    secure_web_files
}

# Публикует параметры ссылок. Отдельный раздел, чтобы сосед не пересобирал
# подписки из-за смены одного tg_id, но видел per-link лимиты.
publish_sublinks() {
    if declare -F sub_enabled >/dev/null 2>&1 && ! sub_enabled; then return 0; fi
    mkdir -p "$WEBROOT/cluster"
    [ -f "$SUBLINKS_FILE" ] || : > "$SUBLINKS_FILE"
    chmod 600 "$SUBLINKS_FILE" 2>/dev/null || true
    cp -f "$SUBLINKS_FILE" "$WEBROOT/cluster/sublinks" 2>/dev/null || : > "$WEBROOT/cluster/sublinks"
    chmod 640 "$WEBROOT/cluster/sublinks" 2>/dev/null || true
    secure_web_files
}

# Хук «состав или ключи изменились» — два режима.
#
# sub_refresh           — полный перевыпуск: манифест для пиров, подписки ВСЕХ
#                         профилей, заголовки. Десятки секунд на слабом ядре
#                         (P-119), поэтому зовётся из крона и там, где правка
#                         касается всех (шаблон подписи, набор протоколов).
# sub_refresh <профиль> — правка ОДНОГО профиля (завели, отключили, удалили,
#                         сменили ключ, выдали ссылку). Сразу делается только то,
#                         без чего правка не действует: ядра протоколов узнают
#                         нового/снятого, подписка этого профиля перевыпускается,
#                         справочник слотов обновляется. Всё остальное — манифест
#                         для пиров, заголовки, чистка сирот — уходит в фоновый
#                         полный перевыпуск. Раньше каждое такое действие в меню,
#                         боте и Web API ждало полного прохода по всем профилям.
#                         Цена: заголовки подписки (название, расход) у этого
#                         профиля и его ключи у соседей догоняют до минуты —
#                         соседи и так забирают манифест раз в пять минут.
sub_refresh() {   # [профиль]
    sub_enabled || return 0
    # Ядра доп. протоколов — ПЕРВЫМИ, до подписки: новые ключи должны начать
    # работать не позже, чем клиент их получит.
    declare -F proto_sync_users >/dev/null 2>&1 && proto_sync_users
    if [ -n "${1:-}" ]; then
        mkdir -p "$WEBROOT/sub"
        regen_user_subscription "$1"
        write_slotpass_db
        publish_sublinks
        secure_web_files
        sub_refresh_bg
        return 0
    fi
    publish_manifest
    publish_subtokens
    publish_stats
    regen_subscriptions
}

# Полный перевыпуск отдельным процессом с низким приоритетом. Просьбы
# склеиваются флагом: сколько бы правок ни пришло за время прохода, после него
# будет ещё ровно один (см. ветку --sub-refresh в hy2-manager.sh).
# ponytail: правка, пришедшая между последней проверкой флага и снятием замка,
# ждёт следующего --cluster-sync (до 5 мин) — он подхватывает оставшийся флаг.
sub_refresh_bg() {
    local mgr="${SCRIPT_DIR:-/opt/hy2-manager}/hy2-manager.sh"
    # Песочница (тесты, HY2M_DATA_DIR): дочерний процесс её путей не унаследует
    # и пошёл бы в боевые каталоги — там полный перевыпуск делаем на месте.
    if [ -n "${HY2M_DATA_DIR:-}" ] || [ ! -f "$mgr" ]; then
        publish_manifest; publish_subtokens; publish_stats; regen_subscriptions
        return 0
    fi
    touch "$SUB_DIRTY_FILE" 2>/dev/null
    ( setsid nice -n 10 /bin/bash "$mgr" --sub-refresh </dev/null >/dev/null 2>&1 & ) 2>/dev/null
    return 0
}

# ---- Заголовки подписки: что клиент показывает поверх списка ключей ----
# Клиенты (Happ, v2RayTun, Hiddify, Streisand…) читают из ответа подписки не
# только ключи: название профиля, строку расхода/срока, текст анонса, кнопки
# ссылок. Полный список параметров и что их понимает — docs/guide/SUB-HEADERS.md.
#
# Персональные заголовки (у каждого юзера своё значение) отдаются через
# «map {path}» по токену подписки: /sub/* раздаёт статику сам Caddy, и другого
# способа привязать заголовок к юзеру без своего HTTP-демона нет.

# «Без лимита трафика» отдаём заведомо огромным числом, а не нулём. total=0
# клиенты трактуют по-разному: Hiddify подставляет вместо нуля свой синтетический
# «безлимит», и в сборках до 2.5.7 он был ~857 ГиБ — шкала расхода рисовалась
# почти полной, а у кого расход перевалил за неё, показывалось «Квота исчерпана»
# при живом безлимитном доступе. Порог «показать ∞» у Hiddify — 10 ТиБ, так что
# 1000 ТиБ читается как безлимит и там, и у остальных клиентов.
SUB_UNLIMITED_BYTES=1099511627776000

# Строка subscription-userinfo для юзера: расход и срок ЭТОГО доступа. Расход
# кладём целиком в download (клиент показывает сумму upload+download), срок
# пропускаем, когда его нет: нулевой expire часть клиентов рисует как
# «просрочено».
sub_userinfo_line() {   # user -> строка заголовка
    local kind exp used total out
    IFS='|' read -r kind exp used total <<< "$(user_plan_facts "$1")"
    # Округляем вниз до мегабайта: сниппет заголовков живёт в конфиге Caddy, и
    # любое изменение цифры стоит reload. Молчащий (но подключённый) клиент
    # набирает килобайты — с округлением он не дёргает reload каждые 5 минут.
    used=$(( ${used:-0} / 1048576 * 1048576 ))
    [ "${total:-0}" -gt 0 ] 2>/dev/null || total=$SUB_UNLIMITED_BYTES
    out="upload=0; download=${used}; total=${total}"
    [ "${exp:-0}" -gt 0 ] 2>/dev/null && out="${out}; expire=${exp}"
    printf '%s' "$out"
}

# Текст анонса для юзера: шаблон под его план (демо / бесплатный / платный),
# с подставленными плейсхолдерами. Пусто — анонс этому юзеру не отдаём.
sub_announce_for() {   # user -> текст
    local user="$1" kind exp used total tmpl
    IFS='|' read -r kind exp used total <<< "$(user_plan_facts "$user")"
    case "$kind" in
        demo) tmpl=$(sub_ann_demo) ;;
        free) tmpl=$(sub_ann_free) ;;
        *)    [ "${exp:-0}" -gt 0 ] 2>/dev/null && tmpl=$(sub_ann_paid) || tmpl=$(sub_ann_paid noexp) ;;
    esac
    [ -n "$tmpl" ] || return 0
    plan_apply_ph "$(_render_ph "$tmpl" "$user")" "$user"
}

_sub_b64() { printf '%s' "$1" | base64 -w0 2>/dev/null; }

# Пишет сниппет заголовков /sub/* (его импортирует Caddyfile): profile-title,
# subscription-userinfo, announce. Название без плейсхолдеров одно на всех —
# хватает статического заголовка; всё остальное персонально и идёт через map по
# токену (default — значение для чужого/протухшего токена).
# Печатает ничего; код возврата: 0 — файл изменился (нужен reload caddy), 1 — нет.
write_sub_titles() {
    local tmp; tmp=$(mktemp) || return 1
    mkdir -p "$(dirname "$CADDY_SUBTITLES")"
    local m_title m_info m_ann static_title=0
    m_title=$(mktemp) || return 1; m_info=$(mktemp) || return 1; m_ann=$(mktemp) || return 1
    _title_has_ph || static_title=1

    # Один проход по юзерам: факты плана считаются на юзера один раз (кэш в
    # user_plan_facts), а не на каждый заголовок и каждый токен.
    local user tok title info ann title_b64 ann_b64
    while IFS= read -r user; do
        [ -n "$user" ] || continue
        # {online} в названии — тот же онлайн ЭТОЙ ноды, что и в подписи ключа.
        [ "$static_title" = 1 ] || title=$(render_title "$user")
        info=$(sub_userinfo_line "$user")
        ann=$(sub_announce_for "$user")
        # base64 названия и анонса считаем ОДИН раз на юзера, а не на каждый его
        # токен: оба зависят только от юзера, а токенов у него столько, сколько
        # нод в кластере ×  доп. ссылок. Внутри цикла это было по два лишних
        # форка на токен (P-119).
        [ "$static_title" = 1 ] || title_b64=$(_sub_b64 "$title")
        [ -n "$ann" ] && ann_b64=$(_sub_b64 "$ann")
        while IFS= read -r tok; do
            [ -n "$tok" ] || continue
            [ "$static_title" = 1 ] || printf '\t\t/sub/%s "base64:%s"\n' "$tok" "$title_b64" >> "$m_title"
            [ -n "$info" ] && printf '\t\t/sub/%s "%s"\n' "$tok" "$info" >> "$m_info"
            [ -n "$ann" ]  && printf '\t\t/sub/%s "base64:%s"\n' "$tok" "$ann_b64" >> "$m_ann"
        done <<< "$(sub_tokens_cluster "$user")"
    done <<< "$(sub_all_users)"

    {
        rublock_sub_headers
        if [ "$static_title" = 1 ]; then
            printf '\theader profile-title "base64:%s"\n' "$(_sub_b64 "$(sub_title)")"
        else
            printf '\tmap {path} {sub_title} {\n'
            cat "$m_title"
            printf '\t\tdefault "base64:%s"\n' "$(_sub_b64 "$(render_title '')")"
            printf '\t}\n\theader profile-title "{sub_title}"\n'
        fi
        # Заголовок без значения клиенты трактуют по-разному, поэтому map с
        # default "" не годится: пустой блок просто не пишем.
        if [ -s "$m_info" ]; then
            printf '\tmap {path} {sub_info} {\n'; cat "$m_info"
            printf '\t\tdefault "upload=0; download=0; total=%s"\n\t}\n' "$SUB_UNLIMITED_BYTES"
            printf '\theader subscription-userinfo "{sub_info}"\n'
        fi
        if [ -s "$m_ann" ]; then
            printf '\tmap {path} {sub_ann} {\n'; cat "$m_ann"
            # default — для чужого токена: файла подписки под ним всё равно нет
            # (404), поэтому анонса там быть не должно.
            printf '\t\tdefault ""\n\t}\n'
            printf '\theader announce "{sub_ann}"\n'
        fi
    } > "$tmp"
    rm -f "$m_title" "$m_info" "$m_ann"
    if [ -f "$CADDY_SUBTITLES" ] && cmp -s "$tmp" "$CADDY_SUBTITLES"; then
        rm -f "$tmp"; return 1
    fi
    cat "$tmp" > "$CADDY_SUBTITLES"; chmod 644 "$CADDY_SUBTITLES" 2>/dev/null
    rm -f "$tmp"; return 0
}

# Пересобрать сниппет заголовков и перечитать Caddy, только если он изменился.
# Одна функция на все места: link-add/link-del/set-limits/prune — иначе
# какая-нибудь ручка снова забудет reload, и счётчики в подписке останутся
# старыми (P-202).
sub_titles_refresh() {
    write_sub_titles >/dev/null 2>&1 || return 0
    [ -f "$CADDYFILE" ] && systemctl reload caddy 2>/dev/null || true
    return 0
}

