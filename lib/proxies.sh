#!/bin/bash
# ================================================
# Выход через внешние прокси (upstream).
#
# Зачем: нода может стоять там, откуда нужные клиенту сайты недоступны или
# видят «не тот» адрес. Прокси-цепочка позволяет выпускать трафик протоколов
# через один или несколько HTTP/SOCKS5-прокси, не меняя клиентские ключи.
#
# Формат хранения — $DATA_DIR/proxies.conf, по строке на прокси:
#   name|type|host|port|user|pass|enabled
# type: socks5 | http. Пустые user/pass — прокси без авторизации.
# Ввод в меню — «host:port:login:password» (как в задаче) или с префиксом
# socks5:// / http://; тип по умолчанию — socks5.
#
# ВАЖНО: Hysteria2 не умеет исходящий прокси (в его конфиге такого нет).
# Через прокси идут Xray (VLESS/SS/Trojan) и sing-box (TUIC). Это ограничение
# движка, а не менеджера, и оно честно пишется в экране.
# ================================================

PROXIES_CONF="${PROXIES_CONF:-$DATA_DIR/proxies.conf}"
PROXY_ROUTE_FILE="${PROXY_ROUTE_FILE:-$DATA_DIR/proxy_route}"

_proxy_valid_name() { [[ "$1" =~ ^[A-Za-z0-9_-]{1,32}$ ]]; }
_proxy_valid_host() { [[ "$1" =~ ^[A-Za-z0-9._-]{1,253}$ ]]; }
_proxy_valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

proxy_route_enabled() { [ "$(cat "$PROXY_ROUTE_FILE" 2>/dev/null)" = "1" ]; }
proxy_route_set() {   # 0|1
    mkdir -p "$DATA_DIR"
    printf '%s\n' "$1" > "$PROXY_ROUTE_FILE"
    chmod 600 "$PROXY_ROUTE_FILE" 2>/dev/null
}

proxy_rows() { grep -vE '^\s*(#|$)' "$PROXIES_CONF" 2>/dev/null; }
proxy_count() { proxy_rows | grep -c . || true; }

# Все включённые прокси: name|type|host|port|user|pass
proxy_enabled_rows() { proxy_rows | awk -F'|' '$7=="1" && $3!="" && $4!=""'; }

proxy_get_row() {   # name
    proxy_rows | awk -F'|' -v n="$1" '($1 "")==(n ""){print; exit}'
}

proxy_name_free() {   # базовое имя -> свободное
    local base="${1:-proxy}" n=1 name
    name="$base"
    while [ -n "$(proxy_get_row "$name")" ]; do n=$((n+1)); name="${base}${n}"; done
    printf '%s' "$name"
}

# Разобрать «[socks5://|http://]host:port:login:password» и добавить.
# Печатает имя добавленного прокси. Код 1 — формат не подошёл.
proxy_add_spec() {   # spec [name]
    local spec="$1" name="${2:-}" type="socks5" host port user pass rest
    case "$spec" in
        socks5://*) type="socks5"; spec="${spec#socks5://}" ;;
        socks://*)  type="socks5"; spec="${spec#socks://}" ;;
        http://*)   type="http";   spec="${spec#http://}" ;;
        https://*)  type="http";   spec="${spec#https://}" ;;
    esac
    # host:port:user:pass — пароль может содержать ':', поэтому режем три
    # первых поля, остаток считаем паролем.
    host="${spec%%:*}"; rest="${spec#*:}"
    [ "$rest" != "$spec" ] || return 1
    port="${rest%%:*}"; rest="${rest#*:}"
    [ "$rest" != "$port" ] || { user=""; pass=""; rest=""; }
    if [ -n "$rest" ]; then
        user="${rest%%:*}"; pass="${rest#*:}"
        [ "$pass" = "$user" ] && pass=""
    else
        user=""; pass=""
    fi
    _proxy_valid_host "$host" || return 1
    _proxy_valid_port "$port" || return 1
    case "$user$pass" in *'|'*) return 1 ;; esac
    [ -n "$name" ] || name=$(proxy_name_free proxy)
    _proxy_valid_name "$name" || return 1
    proxy_del "$name" >/dev/null 2>&1
    mkdir -p "$DATA_DIR"; touch "$PROXIES_CONF"
    printf '%s|%s|%s|%s|%s|%s|1\n' "$name" "$type" "$host" "$port" "$user" "$pass" >> "$PROXIES_CONF"
    chmod 600 "$PROXIES_CONF" 2>/dev/null
    printf '%s' "$name"
}

proxy_del() {   # name
    [ -f "$PROXIES_CONF" ] || return 0
    local tmp; tmp=$(mktemp) || return 1
    awk -F'|' -v n="$1" '($1 "")!=(n "")' "$PROXIES_CONF" > "$tmp" && cat "$tmp" > "$PROXIES_CONF"
    rm -f "$tmp"
}

proxy_set_enabled() {   # name 0|1
    [ -f "$PROXIES_CONF" ] || return 1
    local tmp; tmp=$(mktemp) || return 1
    awk -F'|' -v n="$1" -v e="$2" 'BEGIN{OFS="|"}
        ($1 "")==(n "") { $7=e }
        { print }' "$PROXIES_CONF" > "$tmp" && cat "$tmp" > "$PROXIES_CONF"
    rm -f "$tmp"
}

# Проверка одного прокси: реально ли через него ходит HTTPS. Печатает
# «ok <внешний_ip>» или «fail <причина>». Прокси с логином/паролем — в URL;
# curl не показывает URL в ps, если он в --config, но здесь URL короткий и
# секрет уже в конфиге; для проверки это допустимо (ручной запуск).
proxy_test() {   # name
    local row type host port user pass url ip
    row=$(proxy_get_row "$1") || return 1
    IFS='|' read -r _ type host port user pass _ <<<"$row"
    if [ -n "$user" ]; then
        url="${type}://${user}:${pass}@${host}:${port}"
    else
        url="${type}://${host}:${port}"
    fi
    ip=$(curl -fsS --max-time 8 --proxy "$url" https://api.ipify.org 2>/dev/null | tr -d '[:space:]')
    if is_ipv4 "$ip"; then
        printf 'ok %s' "$ip"
    else
        printf 'fail нет ответа'
        return 1
    fi
}

# ---- генерация конфигов ----
# Xray: outbounds на каждый включённый прокси + balancer, и правило, которое
# отправляет ВЕСЬ клиентский трафик в этот balancer. api и rublock-правила
# остаются выше: служебный API и российские сайты не должны уходить в прокси.
proxy_xray_outbounds() {   # -> ",{...},{...}" или пусто
    proxy_route_enabled || return 0
    local name type host port user pass out="" tag
    while IFS='|' read -r name type host port user pass _; do
        [ -n "$name" ] || continue
        tag="proxy-${name}"
        if [ "$type" = "http" ]; then
            if [ -n "$user" ]; then
                out+=$(printf ',{"protocol":"http","tag":"%s","settings":{"servers":[{"address":"%s","port":%s,"users":[{"user":"%s","pass":"%s"}]}]}}' \
                    "$tag" "$host" "$port" "$user" "$pass")
            else
                out+=$(printf ',{"protocol":"http","tag":"%s","settings":{"servers":[{"address":"%s","port":%s}]}}' \
                    "$tag" "$host" "$port")
            fi
        else
            if [ -n "$user" ]; then
                out+=$(printf ',{"protocol":"socks","tag":"%s","settings":{"servers":[{"address":"%s","port":%s,"users":[{"user":"%s","pass":"%s"}]}]}}' \
                    "$tag" "$host" "$port" "$user" "$pass")
            else
                out+=$(printf ',{"protocol":"socks","tag":"%s","settings":{"servers":[{"address":"%s","port":%s}]}}' \
                    "$tag" "$host" "$port")
            fi
        fi
    done < <(proxy_enabled_rows)
    printf '%s' "$out"
}

proxy_xray_balancer() {   # -> ",{...}" или пусто
    proxy_route_enabled || return 0
    local tags="" name
    while IFS='|' read -r name _; do
        [ -n "$name" ] || continue
        tags+="${tags:+,}\"proxy-${name}\""
    done < <(proxy_enabled_rows)
    [ -n "$tags" ] || return 0
    printf ',{"tag":"upstream","selector":[%s],"strategy":{"type":"random"}}' "$tags"
}

proxy_xray_rule() {   # -> ",{...}" или пусто
    proxy_route_enabled || return 0
    proxy_enabled_rows | grep -q . || return 0
    # TCP и UDP: socks-прокси умеет UDP associate, http — только TCP; для http
    # UDP-трафик просто не пройдёт (Xray вернёт ошибку), это осознанно: лучше
    # явный отказ, чем утечка напрямую.
    printf ',{"type":"field","network":"tcp,udp","balancerTag":"upstream"}'
}

# sing-box: outbounds на прокси + urltest, route.final = upstream.
proxy_singbox_outbounds() {   # -> ",{...}" или пусто
    proxy_route_enabled || return 0
    local name type host port user pass out="" tags="" extra
    while IFS='|' read -r name type host port user pass _; do
        [ -n "$name" ] || continue
        if [ "$type" = "http" ]; then
            extra=$(printf '"type":"http","tag":"proxy-%s","server":"%s","server_port":%s' "$name" "$host" "$port")
        else
            extra=$(printf '"type":"socks","tag":"proxy-%s","server":"%s","server_port":%s,"version":"5"' "$name" "$host" "$port")
        fi
        [ -n "$user" ] && extra+=$(printf ',"username":"%s","password":"%s"' "$user" "$pass")
        out+=",{${extra}}"
        tags+="${tags:+,}\"proxy-${name}\""
    done < <(proxy_enabled_rows)
    [ -n "$tags" ] || return 0
    out+=",{\"type\":\"urltest\",\"tag\":\"upstream\",\"outbounds\":[${tags}],\"url\":\"https://api.ipify.org\",\"interval\":\"3m\",\"tolerance\":50}"
    printf '%s' "$out"
}

proxy_singbox_final() {   # -> "upstream" или пусто
    proxy_route_enabled || return 0
    proxy_enabled_rows | grep -q . || return 0
    printf 'upstream'
}

# Применить изменения: пересобрать конфиги движков и перезапустить их.
# Пользователи и ключи не меняются, поэтому подписку не трогаем.
proxy_apply() {
    local changed=0
    if declare -F proto_write_xray_config >/dev/null 2>&1 && proto_xray_needed; then
        proto_write_xray_config && changed=1
    fi
    if declare -F proto_write_singbox_config >/dev/null 2>&1 && proto_tuic_enabled; then
        proto_write_singbox_config && changed=1
    fi
    if [ "$changed" = 0 ]; then
        echo "  ⚪ Нет включённых протоколов, которым нужен прокси."
        return 0
    fi
    # Проверка конфигов до рестарта: сломанный JSON оставил бы ноду без связи.
    if declare -F proto_xray_needed >/dev/null 2>&1 && proto_xray_needed; then
        "$XRAY_BIN" run -test -config "$XRAY_CONFIG" >/dev/null 2>&1 \
            || { echo "  ❌ Xray не принял конфиг с прокси — откатываю."; proxy_route_set 0; proto_write_xray_config; return 1; }
    fi
    systemctl restart "$XRAY_SERVICE" >/dev/null 2>&1 || true
    systemctl restart "$SINGBOX_SERVICE" >/dev/null 2>&1 || true
    echo "  ✅ Прокси применены к Xray/sing-box."
    return 0
}

proxy_status_line() {
    local n on
    n=$(proxy_count); on=$(proxy_enabled_rows | grep -c . || true)
    if [ "$n" = 0 ]; then echo "⚪ прокси не заданы"; return; fi
    if proxy_route_enabled; then echo "💚 ${on}/${n} включено, трафик через прокси"; else echo "⚪ ${on}/${n} задано, выход напрямую"; fi
}
