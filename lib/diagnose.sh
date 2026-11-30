#!/bin/bash
# ================================================
# Диагностика: полная проверка подписки и отладка конкретного пользователя.
# DNS → порты → Caddy → сертификат → пиры → содержимое подписки.
# ================================================

# Полная диагностика подписки: DNS→сервер, порты, Caddy, сертификат, пиры и
# содержимое подписки. Печатает отчёт с ✅/❌ и подсказками.
subscription_diagnose() {
    local host myip ips
    echo "  ══ Диагностика подписки ══════════════════════════════"
    if ! sub_enabled; then
        echo "  ⚪ Подписка не настроена (Настройки → Подписка → 1)."
        return 0
    fi
    autoset_node_ip 2>/dev/null || true
    host=$(node_host); myip=$(node_ip)
    local alllocal; alllocal=$(list_local_ips | tr '\n' ' ')
    echo "  Нода «$(node_name)» · домен $host"
    echo "  IP ноды (Caddy): $myip   ·   Все IP сервера: ${alllocal:-?}"
    echo ""

    # 1. DNS — принимаем ЛЮБОЙ локальный IP (у сервера их может быть несколько).
    ips=$(resolve_domain "$host")
    if [ -z "$ips" ]; then
        echo "  ❌ DNS: $host не резолвится. Нужна A-запись $host → один из: ${alllocal}"
    elif domain_points_here "$host"; then
        echo "  ✅ DNS: $host → $(printf '%s' "$ips" | tr '\n' ' ')(этот сервер)"
    else
        echo "  ❌ DNS: $host → $(printf '%s' "$ips" | tr '\n' ' ')(НЕ этот сервер)"
        echo "        Локальные IP сервера: ${alllocal}"
        echo "        Нужна ПРЯМАЯ A-запись на один из них, без CDN/прокси (Akamai/Cloudflare)."
    fi

    # 2. Caddy: проверяем, при необходимости включаем/запускаем, объясняем сбой.
    echo "  ── Caddy ──"
    caddy_start_report

    # 3. Порты — проверяем ИМЕННО на IP ноды (на другом IP может сидеть nginx — это ок).
    echo "  ── Порты (на IP ноды $myip) ──"
    local p
    for p in 80 443; do
        if port_listening "$p" "$myip"; then
            local h proc unit
            h=$(port_holder "$p" "$myip"); proc=${h%%|*}; unit=${h##*|}
            if printf '%s' "$proc" | grep -qi caddy; then
                echo "  ✅ Порт ${myip}:$p слушает Caddy"
            else
                echo "  ⚠️  Порт ${myip}:$p занят НЕ Caddy: ${proc:-неизвестно}${unit:+ (сервис $unit)}"
            fi
        else
            echo "  ⚠️  Порт ${myip}:$p никто не слушает$( [ "$p" = 80 ] && echo " (нужен для выпуска сертификата)" )"
        fi
    done

    # 4. Сертификат
    if cert_ready "$host"; then
        echo "  ✅ Сертификат валиден (до $(cert_expiry "$host")) — Caddy продлевает сам"
    else
        echo "  ❌ Сертификат не подтверждён — HTTPS-подписка не работает."
        echo "        Причины: DNS не на этот сервер; закрыт 80/tcp; Caddy лёг; DNS не распространился."
    fi

    # 5. Наш кластерный эндпоинт — ровно так, как его видят пиры: по имени из
    # DNS, без --resolve. Сертификат выше проверяется с --resolve на IP ноды и
    # потому НЕ ловит случай «Caddy слушает другой IP»: на deu1 HTTPS по домену
    # отдавал nginx, а Caddy жил на втором адресе, и Германия пропала из подписок
    # всех соседей при зелёном отчёте (P-192).
    echo "  ── Кластерный эндпоинт (как его видят пиры) ──"
    local myver
    myver=$(cluster_call "$host" "/cluster/version" 6 2>/dev/null)
    if [ -n "$myver" ]; then
        echo "  ✅ https://${host}/cluster/version отвечает ($myver)"
    else
        echo "  ❌ https://${host}/cluster/version НЕ отвечает — пиры не заберут наши ключи."
        echo "     Caddy может быть запущен, но слушать не тот IP: проверьте «Порты» и IP ноды."
    fi

    # 6. Пиры
    echo "  ── Пиры кластера ──"
    local total=0 okp=0 ph pn
    while IFS='|' read -r pn ph; do
        [ -n "$ph" ] || continue
        [ "$ph" = "$host" ] && continue
        total=$((total + 1))
        if cluster_call "$ph" "/cluster/manifest" >/dev/null 2>&1; then
            echo "  ✅ $pn ($ph) — на связи"; okp=$((okp + 1))
        else
            echo "  ❌ $pn ($ph) — недоступен (DNS/сертификат/секрет/файрвол пира)"
        fi
    done < "$CLUSTER_CONF"
    [ "$total" -eq 0 ] && echo "  ℹ️  Пиров нет (одиночная нода)." \
        || echo "  Итого пиров: $okp из $total на связи"

    # 6. Содержимое подписки (на примере первого юзера)
    local u tok keys
    u=$(head -1 "$USERS_DB" 2>/dev/null | cut -d: -f1)
    if [ -n "$u" ]; then
        tok=$(sub_token_for "$u")
        echo "  ── Подписка юзера «$u» ──"
        if [ -f "$WEBROOT/sub/$tok" ]; then
            keys=$(base64 -d < "$WEBROOT/sub/$tok" 2>/dev/null | grep -c '^hysteria2')
            echo "  Ключей в подписке (со всех нод): ${keys:-0}"
            echo "  Ссылка: $(subscription_url "$u")"
            if [ "$total" -gt 0 ] && [ "${keys:-0}" -le 1 ]; then
                echo "  ⚠️  В подписке только свой ключ при наличии пиров — ключи пиров не подтянулись."
                echo "       Обычно из-за недоступных пиров выше. Почините их и нажмите «Синхронизировать»."
            fi
        else
            echo "  ⚠️  Файл подписки ещё не сгенерирован — нажмите «Синхронизировать»."
        fi
    fi
    echo "  ══════════════════════════════════════════════════════"
}

# ================================================================
# ОБЩАЯ ДИАГНОСТИКА ноды: «почему не работает» при установке с нуля.
#
# Проверяет то, что подписка НЕ проверяет: живое состояние самого сервера,
# доступность портов извне, сервис Hysteria, конфигурацию QUIC/обфускации,
# файрвол, системные ресурсы (CPU/RAM/файловые дескрипторы), и внешнюю
# связь. Помогает понять, почему ключ получен, но клиент не подключается.
# ================================================================
general_diagnose() {
    local host myip ips
    echo "  ══ Общая диагностика ноды «$(node_name)» ═════════════════════════════════"
    host=$(node_host); myip=$(node_ip)
    local alllocal; alllocal=$(list_local_ips | tr '\n' ' ')
    echo "  Домен: ${host:-не задан}   ·   IP ноды: $myip   ·   Все IP: ${alllocal:-?}"
    echo ""

    # 1. Сервис Hysteria
    echo "  ── Сервис Hysteria ──"
    if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
        echo "  💚 $SERVICE активен"
    else
        echo "  🔴 $SERVICE НЕ запущен — ключи не работают, пока не поднимете сервис."
        echo "     systemctl start $SERVICE · journalctl -u $SERVICE -e"
    fi
    if systemctl is-enabled --quiet "$SERVICE" 2>/dev/null; then
        echo "  💚 Автозапуск включён"
    else
        echo "  ⚪ Автозапуск выключен — после ребута Hysteria не поднимется."
    fi

    # 2. Порт и слушает ли Hysteria на нём
    echo ""
    echo "  ── Порт прослушивания ──"
    local port; port=$(get_port)
    local listen_raw; listen_raw=$(hy_listen_raw 2>/dev/null)
    echo "  listen в config.yaml: ${listen_raw:-не задан}"
    if [ -n "$listen_raw" ]; then
        local ln lport
        ln="${listen_raw##*:}"
        lport="${listen_raw#*:}"
        if [ "$ln" = "$lport" ]; then lport="$ln"; fi
        if ss -lun 2>/dev/null | grep -q ":$lport "; then
            echo "  💚 Порт $lport/UDP слушается"
        else
            echo "  🔴 Порт $lport/UDP НЕ слушается — Hysteria не слушает на нужном порту."
        fi
    fi

    # 3. Доступность извне. Hysteria — UDP, поэтому её порт проверяем по
    # UDP-сокетам, а не TCP: иначе диагностика честно писала «закрыт» про
    # рабочий порт и путала админа.
    echo ""
    echo "  ── Доступность извне ──"
    for p in 80 443; do
        if port_listening "$p" "$myip" 2>/dev/null; then
            echo "  💚 Порт $p/TCP открыт на $myip"
        else
            echo "  🔴 Порт $p/TCP закрыт на $myip"
        fi
    done
    if ss -lun 2>/dev/null | grep -q ":$port "; then
        echo "  💚 Порт $port/UDP слушается (Hysteria)"
    else
        echo "  🔴 Порт $port/UDP НЕ слушается"
    fi
    echo ""
    if command -v dig >/dev/null 2>&1; then
        local resolvers
        resolvers="8.8.8.8 1.1.1.1 77.88.8.8"
        for r in $resolvers; do
            if timeout 3 dig +short @$r "$host" >/dev/null 2>&1; then
                echo "  💚 DNS резолвит $host через $r"
                break
            fi
        done || echo "  🔴 DNS резолвинг $host через публичные резолверы не работает"
    fi

    # 4. Конфигурация Hysteria (обфускация, маскарад, сертификат)
    echo ""
    echo "  ── Конфигурация Hysteria ──"
    hy_obfs_on 2>/dev/null && echo "  💚 Обфускация salamander включена" || echo "  ⚠️  Обфускация выключена (ключи узнаваемы)"
    rublock_enabled && echo "  💚 Блокировка РФ-сервисов включена" || echo "  ⚪ Блокировка РФ-сервисов выключена"
    local cert; cert=$(hy_cert_path 2>/dev/null)
    [ -n "$cert" ] && echo "  🔑 Сертификат: $cert $( [ -r "$cert" ] && echo '(читается)' || echo '(НЕ читается!)' )"
    local bw_up bw_down icb
    bw_up=$(bw_up_get 2>/dev/null); bw_down=$(bw_down_get 2>/dev/null); icb=$(icbw_get 2>/dev/null)
    echo "  📊 Bandwidth: ↓${bw_down:-∞} ↑${bw_up:-∞} · режим перегрузки: $([ "$icb" = true ] && echo BBR || echo Brutal)"

    # 5. QUIC-окна
    echo ""
    echo "  ── QUIC ──"
    echo "     idle=$(quic_get maxIdleTimeout 2>/dev/null) · keepalive=$(quic_get keepAlivePeriod 2>/dev/null)"
    echo "     stream=$(format_bytes "$(quic_get initStreamReceiveWindow 2>/dev/null)")/$(format_bytes "$(quic_get maxStreamReceiveWindow 2>/dev/null)")"
    echo "     conn=$(format_bytes "$(quic_get initConnReceiveWindow 2>/dev/null)")/$(format_bytes "$(quic_get maxConnReceiveWindow 2>/dev/null)")"

    # 6. Системные ресурсы
    echo ""
    echo "  ── Системные ресурсы ──"
    local cpuload mem_free mem_total fd_max fd_used
    cpuload=$(uptime 2>/dev/null | grep -oP 'load average: [\d.]+' | grep -oP '[\d.]+' | head -1 | cut -d. -f1)
    [ -z "$cpuload" ] && cpuload=0
    mem_total=$(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null)
    mem_free=$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null)
    fd_max=$(ulimit -n 2>/dev/null); [[ "$fd_max" =~ ^[0-9]+$ ]] || fd_max=?
    fd_used=$(ls /proc/*/fd 2>/dev/null | wc -l)
    echo "  CPU load (1 мин): $cpuload   ·   RAM: $(( mem_free / 1024 )) MiB свободно из $(( mem_total / 1024 )) MiB"
    echo "  Дескрипторы файлов: $fd_used открыто (лимит процесса $fd_max)"
    [ "$cpuload" -ge 4 ] 2>/dev/null && echo "  ⚠️  Высокая нагрузка CPU — возможно нехватка ядер для QUIC."

    # 7. Файрвол
    echo ""
    echo "  ── Файрвол ──"
    if command -v ufw >/dev/null 2>&1; then
        echo "  UFW: $(ufw status 2>/dev/null | head -1 | awk '{print $2}')"
        if ufw status numbered 2>/dev/null | grep -q "$port"; then
            echo "  💚 Порт $port/UDP есть в правилах UFW"
        else
            echo "  ⚠️  Порт $port/UDP не найден в правилах UFW"
        fi
    fi

    # 8. Сетевые лимиты ядра (QUIC/UDP)
    echo ""
    echo "  ── Сетевые лимиты ──"
    local rmem_default rmem_max wmem_default wmem_max netdev_max_backlog
    rmem_default=$(sysctl -n net.core.rmem_default 2>/dev/null)
    rmem_max=$(sysctl -n net.core.rmem_max 2>/dev/null)
    wmem_default=$(sysctl -n net.core.wmem_default 2>/dev/null)
    wmem_max=$(sysctl -n net.core.wmem_max 2>/dev/null)
    netdev_max_backlog=$(sysctl -n net.core.netdev_max_backlog 2>/dev/null)
    echo "  rmem_default=$rmem_default rmem_max=$rmem_max"
    echo "  wmem_default=$wmem_default wmem_max=$wmem_max"
    echo "  netdev_max_backlog=$netdev_max_backlog"
    [ "${rmem_max:-0}" -lt 7340032 ] 2>/dev/null && echo "  ⚠️  rmem_max маловат для QUIC — рекомендуется ≥ 7340032."
    [ "${netdev_max_backlog:-0}" -lt 5000 ] 2>/dev/null && echo "  ⚠️  netdev_max_backlog маловат — рекомендуется ≥ 5000."

    # 9. Подписка (кратко)
    echo ""
    echo "  ── Подписка ──"
    if sub_enabled; then
        echo "  💚 Подписка настроена, домен $host"
    else
        echo "  ⚪ Подписка не настроена (Настройки → Подписка → 1)"
    fi
    echo ""
    echo "  ═══════════════════════════════════════════════════════════════════════════════"
}

# Диагностика КОНКРЕТНОГО профиля по кластеру: где есть, онлайн по нодам, токены,
# срок, доступность пиров. Помогает понять, почему профиль где-то не работает.
user_debug() {
    local user="$1"
    echo "  🩺 Диагностика профиля «$user»"
    echo "  ──────────────────────────────────────────────────────"
    if db_user_exists "$user"; then
        echo "  ✅ На этой ноде ($(node_name)): активен"
    elif is_user_disabled "$user"; then
        echo "  ⏸  На этой ноде: ОТКЛЮЧЁН"
    else
        echo "  ❌ На этой ноде: отсутствует"
    fi
    if sub_enabled && is_cluster_user "$user"; then
        echo "  🌐 Тип: кластерный (должен быть на всех нодах)"
    else
        echo "  🔒 Тип: локальный (только эта нода)"
    fi
    local e; e=$(get_user_expiry "$user")
    if [ -n "$e" ]; then echo "  ⏰ Срок: $e ($(format_remaining "$e"))"; else echo "  ⏰ Срок: не задан"; fi

    if ! sub_enabled; then echo "  ⚪ Подписка не настроена."; return 0; fi

    echo "  🔗 Ссылка-подписка: $(subscription_url "$user")"
    local toks
    toks=$( { awk -F: -v u="$user" '($1 "")==(u ""){print $2}' "$SUBTOKENS_DB" 2>/dev/null
              [ -d "$PEERS_DIR" ] && awk -F: -v u="$user" '($1 "")==(u ""){print $2}' "$PEERS_DIR"/*.subtokens 2>/dev/null; } \
            | grep -v '^$' | sort -u )
    echo "  🎫 Токенов в кластере: $(printf '%s\n' "$toks" | grep -c .) (любой работает на любой ноде)"

    echo "  📡 По нодам (онлайн · трафик):"
    local bn bo btx brx
    while IFS=$'\t' read -r bn bo btx brx _ _; do
        echo "     • $bn: онлайн ${bo:-0} · ↑$(format_bytes "$btx")/↓$(format_bytes "$brx")"
    done < <(cluster_user_breakdown "$user")

    if cert_ready "$(node_host)"; then
        echo "  ✅ HTTPS этой ноды работает (сертификат валиден)"
    else
        echo "  ❌ HTTPS этой ноды НЕ работает — подписка по этой ссылке не отдаётся!"
        echo "     Запустите общую Диагностику (Подписка → 8)."
    fi
    local pn ph total=0 bad=0
    while IFS='|' read -r pn ph; do
        [ -n "$ph" ] || continue; [ "$ph" = "$(node_host)" ] && continue
        total=$((total+1))
        if ! cluster_call "$ph" "/cluster/manifest" 3 >/dev/null 2>&1; then
            echo "  ⚠️  Пир «$pn» ($ph) недоступен — его ключ может не попасть в подписку."
            bad=$((bad+1))
        fi
    done < "$CLUSTER_CONF"
    [ "$total" -gt 0 ] && [ "$bad" -eq 0 ] && echo "  ✅ Все пиры на связи."
    [ "$total" -eq 0 ] && echo "  ℹ️  Пиров нет (одиночная нода)."
}

