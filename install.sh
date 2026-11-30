#!/bin/bash
# ================================================
# Hysteria 2 — полная установка с нуля (curl|bash)
# Устанавливает Hysteria 2, генерирует конфиг,
# сертификаты, firewall и менеджер пользователей
# ================================================

set -euo pipefail

# === РЕПОЗИТОРИЙ ИСХОДНИКОВ ===
# Откуда скачиваются файлы менеджера. Можно переопределить:
#   REPO_URL=https://raw.githubusercontent.com/USER/REPO/BRANCH bash <(curl ...)
REPO_URL="${REPO_URL:-https://raw.githubusercontent.com/CABi-Code/Hysteria2-manager/main}"

# === ВЕРСИЯ МЕНЕДЖЕРА ===
# Единый источник версии — файл VERSION в репозитории. Тянем его отдельно,
# чтобы показать актуальный номер в баннере установки и не хардкодить версию.
MANAGER_VERSION="$(curl -fsSL --max-time 15 "$REPO_URL/VERSION" 2>/dev/null | head -1 | tr -d '[:space:]')"
MANAGER_VERSION="${MANAGER_VERSION:-unknown}"

# === ЦВЕТА ===
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC} $1"; }
ok()    { echo -e "${GREEN}[OK]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; }
die()   { error "$1"; exit 1; }

# === ПРОВЕРКА ROOT ===
if [ "$EUID" -ne 0 ]; then
    die "Запустите скрипт от root: sudo bash <(curl -fsSL ...)"
fi

# === ПРОВЕРКА: интерактивный TTY (нужен для read) ===
# Если запущено через `curl|bash`, stdin занят пайпом — read не сработает.
# В режиме HY2M_MANAGER_ONLY ничего не спрашиваем, и терминала быть не должно:
# сюда приходят из systemd-юнита, крона и кластерного крючка, где /dev/tty нет
# вовсе. Требование терминала обрывало такое обновление на первой же строке.
if [ "${HY2M_MANAGER_ONLY:-}" != 1 ] && [ ! -t 0 ]; then
    if [ -e /dev/tty ]; then
        exec </dev/tty
    else
        die "Нет интерактивного терминала. Используйте: bash <(curl -fsSL ...) вместо curl|bash"
    fi
fi

echo ""
# Ширину рамки держим по исходной раскладке (9 пробелов слева, 18 справа для
# версии из 3 символов). Правый отступ считаем ТОЛЬКО по длине ASCII-версии,
# чтобы не зависеть от локали при подсчёте ширины кириллицы в заголовке.
_rpad=$(( 21 - ${#MANAGER_VERSION} )); [ "$_rpad" -lt 1 ] && _rpad=1
echo "╔══════════════════════════════════════════════════════════════╗"
printf "║         Установка Hysteria 2 + Manager v%s%*s║\n" "$MANAGER_VERSION" "$_rpad" ""
echo "╚══════════════════════════════════════════════════════════════╝"
unset _rpad
echo ""

# === ОБЩИЕ КОНСТАНТЫ ===
INSTALL_DIR="/opt/hy2-manager"
DATA_DIR="/etc/hysteria/manager"
CONFIG="/etc/hysteria/config.yaml"
CERT_DIR="/etc/hysteria/certs"
LOG_DIR="/var/log/hy2-manager"
SERVICE="hysteria-server.service"
# ВАЖНО: держать список в синхроне с _required_libs в hy2-manager.sh — иначе после
# обновления менеджер упадёт с «Модуль не найден» (файл не скачался).
MANAGER_LIBS=(config deps api traffic ip_tracking online expiry limits users cron migration node sub_links netprofile caddy diagnose devlimits publish rublock proxies protocols antiabuse perf cluster update tgbot tariffs yoomoney tgbot_client tgbot_admin tgbot_daemon tgbot_menu notify webapi freeplan demo report ruprobe health ui ui_users ui_devices ui_perf ui_protocols ui_network ui_settings ui_subscription)

# Файлы lib/, которые не модули bash: их нет в _required_libs.
MANAGER_LIB_FILES="iphash.py"
# Web API. Основной список — манифест webapi/FILES в репозитории; это fallback,
# если манифест не скачался (старый тег/сеть). Новый файл добавлять в оба места.
MANAGER_WEBAPI_FILES="hy2-webapi.py wa_core.py wa_dispatch.py wa_footprint.py wa_online.py wa_payload.py wa_users.py dispatch.sh"

# === УТИЛИТА: скачивание файлов менеджера ===
download_file() {
    local src="$1" dst="$2"
    if ! curl -fsSL --max-time 30 "$src" -o "$dst.tmp"; then
        die "Не удалось скачать $src"
    fi
    if [ ! -s "$dst.tmp" ]; then
        rm -f "$dst.tmp"
        die "Скачанный $src пустой"
    fi
    mv "$dst.tmp" "$dst"
}

install_manager_files() {
    info "Скачиваю менеджер из $REPO_URL ..."
    local stage bak libs parsed=1 f base webapi_list
    stage=$(mktemp -d "${INSTALL_DIR}.new.XXXXXX") || die "Не удалось создать временный каталог"
    # shellcheck disable=SC2064
    trap "rm -rf '$stage' 2>/dev/null" EXIT

    # 1) Сначала скачать ВСЁ во временный каталог. Пока сеть не отдала
    # последний файл, рабочая установка не тронута: раньше обрыв на середине
    # оставлял ноду с новым hy2-manager.sh и старыми модулями (P-195).
    download_file "$REPO_URL/hy2-manager.sh" "$stage/hy2-manager.sh"
    download_file "$REPO_URL/VERSION" "$stage/VERSION"

    # Список модулей берём ИЗ скачанного hy2-manager.sh (единый источник правды),
    # чтобы install.sh не рассинхронился при добавлении новых модулей. Fallback —
    # MANAGER_LIBS (если парсинг не удался).
    libs=$(grep -oP '_required_libs=\(\K[^)]*' "$stage/hy2-manager.sh" 2>/dev/null || true)
    [ -n "$libs" ] || { libs="${MANAGER_LIBS[*]}"; parsed=0; }
    mkdir -p "$stage/lib"
    for f in $libs; do
        download_file "$REPO_URL/lib/${f}.sh" "$stage/lib/${f}.sh"
    done
    # Не-bash файлы lib/ список модулей не покрывает. Хэшер адресов не доезжал до
    # нод, обновлённых установщиком, и обёртка журнала роняла движки (P-177).
    for f in $MANAGER_LIB_FILES; do
        download_file "$REPO_URL/lib/${f}" "$stage/lib/${f}"
    done

    # 2) Web API. Раньше install.sh его не качал вовсе: на новой ноде каталог
    # webapi/ оставался от старой версии или отсутствовал, и кабинет/бот
    # работали со старым API. Список файлов — манифест webapi/FILES (новый файл
    # не требует правки установщика); fallback — встроенный список.
    mkdir -p "$stage/webapi"
    if curl -fsSL --max-time 20 "$REPO_URL/webapi/FILES" -o "$stage/webapi/FILES" 2>/dev/null \
       && [ -s "$stage/webapi/FILES" ]; then
        webapi_list=$(grep -E '^[A-Za-z0-9._-]+$' "$stage/webapi/FILES" 2>/dev/null || true)
        [ -n "$webapi_list" ] || webapi_list="$MANAGER_WEBAPI_FILES"
    else
        webapi_list="$MANAGER_WEBAPI_FILES"
        rm -f "$stage/webapi/FILES"
    fi
    for f in $webapi_list; do
        download_file "$REPO_URL/webapi/${f}" "$stage/webapi/${f}"
    done

    # 3) Контрольные суммы. Файл необязательный (старые теги его не знают), но
    # если он есть — проверяем ВСЁ и падаем до замены файлов: битая закачка или
    # подменённый по дороге файл не должны доехать до рабочей ноды.
    if curl -fsSL --max-time 20 "$REPO_URL/SHA256SUMS" -o "$stage/SHA256SUMS" 2>/dev/null \
       && [ -s "$stage/SHA256SUMS" ]; then
        ( cd "$stage" && sha256sum -c --quiet SHA256SUMS ) \
            || die "Контрольные суммы не совпали — обновление отменено, установка не тронута"
    else
        rm -f "$stage/SHA256SUMS"
        warn "SHA256SUMS в репозитории нет — целостность проверена только синтаксисом"
    fi

    # 4) Синтаксис ДО замены: сломанный модуль не должен попасть на ноду.
    for f in "$stage"/lib/*.sh "$stage/hy2-manager.sh"; do
        bash -n "$f" || die "Синтаксическая ошибка в $(basename "$f") — обновление отменено"
    done
    if [ -d "$stage/webapi" ]; then
        python3 -m py_compile "$stage"/webapi/*.py 2>/dev/null \
            || die "Синтаксическая ошибка в webapi/*.py — обновление отменено"
        rm -rf "$stage/webapi/__pycache__"
    fi

    # 5) Замена. Бэкап — на случай сбоя посреди копирования (диск, права).
    # Каталог целиком не подменяем: на этой машине в /opt/hy2-manager лежит ещё
    # и git-репозиторий с docs/tests, их терять нельзя.
    bak=$(mktemp -d "${INSTALL_DIR}.bak.XXXXXX") || die "Не удалось создать бэкап"
    cp -a "$INSTALL_DIR/." "$bak/" 2>/dev/null || true
    if ! { mkdir -p "$INSTALL_DIR/lib" "$INSTALL_DIR/webapi" \
           && cp -a "$stage"/lib/. "$INSTALL_DIR/lib/" \
           && cp -a "$stage"/webapi/. "$INSTALL_DIR/webapi/" \
           && cp -a "$stage/hy2-manager.sh" "$INSTALL_DIR/hy2-manager.sh"; }; then
        cp -a "$bak/." "$INSTALL_DIR/" 2>/dev/null || true
        rm -rf "$bak"
        die "Не удалось записать файлы менеджера — восстановлен прежний комплект"
    fi
    rm -rf "$bak"

    # Модуль, выпавший из списка (разбит на части, удалён при рефакторинге),
    # на ноде оставался НАВСЕГДА: качаем только то, что в списке, и ничего не
    # удаляем. Такой мёртвый двойник потом дорого стоит — правки в него не дают
    # эффекта, он ведь даже не подключается. Чистим только когда список реально
    # разобран из скачанного hy2-manager.sh: fallback-список может отстать.
    if [ "$parsed" = 1 ]; then
        for f in "$INSTALL_DIR/lib"/*.sh; do
            [ -f "$f" ] || continue
            base=$(basename "$f" .sh)
            case " $libs " in *" $base "*) continue ;; esac
            info "Удаляю модуль, выбывший из состава: lib/${base}.sh"
            rm -f "$f"
        done
    fi

    # 6) VERSION — ПОСЛЕДНЕЙ. Пока она старая, соседи и крон видят прежнюю
    # версию и не считают обновление завершённым.
    cp -a "$stage/VERSION" "$INSTALL_DIR/VERSION"
    chmod +x "$INSTALL_DIR/hy2-manager.sh"
    ln -sf "$INSTALL_DIR/hy2-manager.sh" /usr/local/bin/hy2-manager
    trap - EXIT
    rm -rf "$stage"
}

setup_log_dir() {
    mkdir -p "$LOG_DIR"
    touch "$LOG_DIR/error.log"
    chmod 750 "$LOG_DIR"
    chmod 640 "$LOG_DIR/error.log"
    # Ротация: stderr менеджера уходит в error.log без ограничений (см. LOG_FILE
    # в hy2-manager.sh). Один зациклившийся варнинг за пару дней надувал файл до
    # 154 МБ. copytruncate — потому что демон бота держит fd открытым и после
    # обычного rename писал бы в переименованный файл.
    if [ -d /etc/logrotate.d ]; then
        cat > /etc/logrotate.d/hy2-manager <<EOF
${LOG_DIR}/*.log {
    weekly
    rotate 4
    size 20M
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
EOF
    fi
}

# === ОПРЕДЕЛЕНИЕ ТЕКУЩЕГО СОСТОЯНИЯ ===
HYSTERIA_PRESENT=0
if command -v hysteria &>/dev/null || \
   [ -f "$CONFIG" ] || \
   systemctl list-unit-files 2>/dev/null | grep -q '^hysteria-server\.service'; then
    HYSTERIA_PRESENT=1
fi

# === ВЫБОР РЕЖИМА (если уже установлено) ===
MODE="fresh"
if [ "$HYSTERIA_PRESENT" = 1 ]; then
    # Неинтерактивный режим для обновления по кластерному крючку и из крона.
    # Разрешён ТОЛЬКО manager_only, и это не экономия на флаге, а граница:
    # полная переустановка стирает пользователей, конфиг и сертификаты, поэтому
    # запустить её без человека за клавиатурой нельзя ни одним значением
    # переменной. Хочешь переустановить — заходи руками.
    if [ "${HY2M_MANAGER_ONLY:-}" = 1 ]; then
        MODE="manager_only"
        echo "🔍 Неинтерактивное обновление: только менеджер."
    else
    echo "🔍 Обнаружена существующая установка Hysteria 2."
    echo ""
    echo "  1) 🔄 Обновить ТОЛЬКО менеджер"
    echo "     (Hysteria, конфиг, сертификаты, пользователи — остаются нетронутыми)"
    echo ""
    echo "  2) 💣 ПОЛНАЯ переустановка с нуля"
    echo "     (удаляются: Hysteria, конфиг, сертификаты, ВСЕ пользователи, статистика)"
    echo ""
    echo "  0) ❌ Отмена"
    echo ""
    read -p "  Выберите [1/2/0]: " choice
    case "${choice:-}" in
        1) MODE="manager_only" ;;
        2) MODE="full_reinstall" ;;
        0|"") echo "Отменено."; exit 0 ;;
        *) die "Неверный выбор" ;;
    esac
    fi
fi

# ================================================================
# РЕЖИМ: ОБНОВЛЕНИЕ ТОЛЬКО МЕНЕДЖЕРА
# ================================================================
if [ "$MODE" = "manager_only" ]; then
    info "Режим: обновление менеджера (без переустановки Hysteria)"

    # Минимальные зависимости для работы менеджера
    export DEBIAN_FRONTEND=noninteractive
    apt update -qq >/dev/null 2>&1 || true
    # iproute2 (tc) — для kernel-лимита скорости через шейпинг без потерь пакетов.
    apt install -y -qq curl jq pwgen iproute2 >/dev/null 2>&1 || true

    # Каталоги
    setup_log_dir
    mkdir -p "$DATA_DIR"
    for f in stats.dat ips.dat expiry.dat disabled.dat speed.dat; do
        [ -f "$DATA_DIR/$f" ] || touch "$DATA_DIR/$f"
    done

    install_manager_files

    ok "Менеджер обновлён."
    if systemctl is-active --quiet "$SERVICE"; then
        ok "Hysteria 2 продолжает работать"
    else
        warn "Сервис $SERVICE не активен — проверьте: systemctl status $SERVICE"
    fi
    echo ""
    echo "📌 Запуск: hy2-manager"
    echo "📋 Логи менеджера: $LOG_DIR/error.log"
    exit 0
fi

# ================================================================
# РЕЖИМ: ПОЛНАЯ ПЕРЕУСТАНОВКА — ОЧИСТКА ПЕРЕД СВЕЖЕЙ УСТАНОВКОЙ
# ================================================================
if [ "$MODE" = "full_reinstall" ]; then
    echo ""
    warn "ВНИМАНИЕ: будут БЕЗВОЗВРАТНО удалены:"
    echo "    - бинарник Hysteria 2 и systemd-юнит"
    echo "    - $CONFIG (все пользователи и пароли)"
    echo "    - $CERT_DIR (сертификаты)"
    echo "    - $DATA_DIR (статистика, IP, сроки)"
    echo "    - $INSTALL_DIR (менеджер)"
    echo "    - $LOG_DIR (логи)"
    echo ""
    read -p "  Введите 'yes' для подтверждения: " confirm
    [ "${confirm:-}" != "yes" ] && { echo "Отменено."; exit 0; }

    info "Останавливаю и удаляю Hysteria 2..."
    systemctl stop "$SERVICE" 2>/dev/null || true
    systemctl disable "$SERVICE" 2>/dev/null || true

    # Официальный установщик умеет удалять через --remove
    local_uninstall=$(mktemp)
    if curl -fsSL --max-time 30 "https://get.hy2.sh/" -o "$local_uninstall"; then
        bash "$local_uninstall" --remove 2>/dev/null || true
    fi
    rm -f "$local_uninstall"

    # На случай, если официальный uninstaller что-то оставил
    rm -f /usr/local/bin/hysteria /usr/bin/hysteria
    rm -f /etc/systemd/system/hysteria-server.service
    rm -f /etc/systemd/system/multi-user.target.wants/hysteria-server.service
    systemctl daemon-reload 2>/dev/null || true

    info "Удаляю конфиги, сертификаты и данные менеджера..."
    # Сервисы менеджера (бот, kernel-лимит) и системный тюнинг Hysteria
    systemctl disable --now hy2-bot.service 2>/dev/null || true
    systemctl disable --now hy2-limit.service 2>/dev/null || true
    rm -f /etc/systemd/system/hy2-bot.service /etc/systemd/system/hy2-limit.service
    rm -rf /etc/systemd/system/hysteria-server.service.d
    rm -f /etc/sysctl.d/99-hy2-quic.conf
    nft delete table inet hy2limit 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
    rm -rf /etc/hysteria
    rm -rf "$INSTALL_DIR"
    rm -rf "$LOG_DIR"
    rm -f /usr/local/bin/hy2-manager

    # Чистим cron-задачи менеджера
    if command -v crontab &>/dev/null; then
        (crontab -l 2>/dev/null | grep -v "hy2-manager" || true) | crontab - 2>/dev/null || true
    fi

    ok "Старая установка удалена. Продолжаю свежей установкой..."
    echo ""
    HYSTERIA_PRESENT=0
fi

# ================================================================
# 1. СИСТЕМНЫЕ ПАКЕТЫ
# ================================================================
info "Обновление системы и установка пакетов..."
export DEBIAN_FRONTEND=noninteractive
apt update -qq
apt install -y -qq curl wget unzip sudo ufw openssl pwgen jq ca-certificates cron python3
ok "Пакеты установлены"

# ================================================================
# 2. BBR (ускорение TCP) + UDP-буферы для QUIC
# ================================================================
if ! sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
    info "Включаю BBR..."
    grep -q "net.core.default_qdisc=fq" /etc/sysctl.conf || echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
    grep -q "net.ipv4.tcp_congestion_control=bbr" /etc/sysctl.conf || echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
    sysctl -p >/dev/null 2>&1 || true
    ok "BBR включён"
else
    ok "BBR уже активен"
fi

# quic-go требует большие UDP-буферы (иначе warning «failed to set receive
# buffer size» в журнале и потери пакетов на бурстах).
cat > /etc/sysctl.d/99-hy2-quic.conf <<'EOF'
# hy2-manager: буферы UDP для QUIC (Hysteria 2)
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
sysctl -p /etc/sysctl.d/99-hy2-quic.conf >/dev/null 2>&1 || true
ok "UDP-буферы для QUIC настроены (rmem/wmem 16 МБ)"

# ================================================================
# 3. ПАРАМЕТРЫ УСТАНОВКИ (интерактивно)
# ================================================================
echo ""
info "Настройка параметров..."
echo ""

# Порт
DEFAULT_PORT=$(( RANDOM % 55000 + 10000 ))
read -p "  Порт Hysteria 2 [$DEFAULT_PORT]: " HY_PORT
HY_PORT=${HY_PORT:-$DEFAULT_PORT}
if ! [[ "$HY_PORT" =~ ^[0-9]+$ ]] || [ "$HY_PORT" -lt 1 ] || [ "$HY_PORT" -gt 65535 ]; then
    die "Порт должен быть целым числом 1-65535"
fi

# SNI / маскировка
read -p "  Домен для маскировки [www.twitch.tv]: " HY_SNI
HY_SNI=${HY_SNI:-www.twitch.tv}

# OBFS пароль (генерируется только из [A-Za-z0-9] для URL-safe)
DEFAULT_OBFS=$(pwgen -s 32 1)
read -p "  OBFS-пароль (Salamander) [$DEFAULT_OBFS]: " HY_OBFS
HY_OBFS=${HY_OBFS:-$DEFAULT_OBFS}
# защита от спецсимволов в YAML/URL — разрешаем только [A-Za-z0-9_-]
if [[ ! "$HY_OBFS" =~ ^[A-Za-z0-9_-]+$ ]]; then
    die "OBFS-пароль должен содержать только латиницу/цифры/_/-"
fi

# Первый пользователь
read -p "  Имя первого пользователя [admin]: " FIRST_USER
FIRST_USER=${FIRST_USER:-admin}
if [[ ! "$FIRST_USER" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    die "Имя пользователя должно быть из латиницы/цифр/_/-"
fi
case "$FIRST_USER" in
    type|userpass|password|proxy|url|listen|tls|cert|key|auth|masquerade|obfs|salamander|quic|trafficStats|secret)
        die "Имя '$FIRST_USER' зарезервировано (конфликт с YAML-ключами)"
        ;;
esac
FIRST_PASS=$(pwgen -s 64 1)

# trafficStats секрет (alphanumeric → безопасен в YAML без кавычек)
API_SECRET=$(pwgen -s 32 1)

# Автозапуск Hysteria при загрузке системы
read -p "  Запускать Hysteria автоматически при загрузке системы? [Y/n]: " HY_AUTOSTART
HY_AUTOSTART=${HY_AUTOSTART:-Y}
if [[ "$HY_AUTOSTART" =~ ^[Yy]$ ]]; then
    HY_AUTOSTART_ENABLED=1
else
    HY_AUTOSTART_ENABLED=0
fi

echo ""
info "Конфигурация:"
echo "  Порт:       $HY_PORT"
echo "  SNI:        $HY_SNI"
echo "  OBFS:       ${HY_OBFS:0:20}..."
echo "  Пользователь: $FIRST_USER"
if [ "$HY_AUTOSTART_ENABLED" = 1 ]; then
    echo "  Автозапуск:  ✅ включён"
else
    echo "  Автозапуск:  ❌ отключён"
fi
echo ""
read -p "  Продолжить установку? [Y/n]: " CONFIRM
CONFIRM=${CONFIRM:-Y}
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "Отменено."
    exit 0
fi

# ================================================================
# 4. FIREWALL
# ================================================================
info "Настройка firewall..."

# Если есть ufw и он включён — добавляем правило, не отключая.
if command -v ufw &>/dev/null; then
    if ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${HY_PORT}/udp" >/dev/null 2>&1 || true
        ok "ufw: разрешён ${HY_PORT}/udp"
        # 80/443 TCP — для HTTPS-подписки (Caddy + ACME). Откроем заранее,
        # чтобы при включении подписки сертификат выпустился без правок firewall.
        ufw allow 80/tcp  >/dev/null 2>&1 || true
        ufw allow 443/tcp >/dev/null 2>&1 || true
        ok "ufw: разрешены 80/tcp и 443/tcp (подписка)"
    else
        ok "ufw неактивен — пропускаю"
    fi
fi

# nftables: добавляем правило корректно (создаём таблицу/цепочку при необходимости)
if command -v nft &>/dev/null; then
    # Проверяем наличие таблицы inet filter
    if ! nft list table inet filter &>/dev/null; then
        nft add table inet filter 2>/dev/null || true
    fi
    # Проверяем наличие цепочки input
    if ! nft list chain inet filter input &>/dev/null; then
        nft 'add chain inet filter input { type filter hook input priority 0 ; policy accept; }' 2>/dev/null || true
    fi
    # Добавляем правило (idempotent: проверяем, нет ли его уже)
    if ! nft list chain inet filter input 2>/dev/null | grep -q "udp dport ${HY_PORT} accept"; then
        nft add rule inet filter input udp dport "$HY_PORT" accept 2>/dev/null || true
    fi
    ok "nftables: ${HY_PORT}/udp разрешён"
fi

# ================================================================
# 5. УСТАНОВКА HYSTERIA 2
# ================================================================
install_hysteria() {
    local tmpfile
    tmpfile=$(mktemp)
    info "Скачиваю официальный установщик Hysteria 2..."
    if ! curl -fsSL --max-time 60 "https://get.hy2.sh/" -o "$tmpfile"; then
        rm -f "$tmpfile"
        die "Не удалось скачать https://get.hy2.sh/ (проверьте сеть)"
    fi
    if [ ! -s "$tmpfile" ]; then
        rm -f "$tmpfile"
        die "Скачанный установщик Hysteria 2 пустой"
    fi
    bash "$tmpfile"
    rm -f "$tmpfile"
}

if ! command -v hysteria &>/dev/null; then
    install_hysteria
else
    ok "Hysteria 2 уже установлен: $(hysteria version 2>/dev/null | head -1)"
fi

# Проверяем что бинарник реально появился
if ! command -v hysteria &>/dev/null; then
    die "Hysteria 2 не установился. Проверьте логи выше."
fi
ok "Hysteria 2 установлен: $(hysteria version 2>/dev/null | head -1)"

# Проверяем что пользователь hysteria создан официальным установщиком.
# Если нет — создаём вручную (иначе chown ниже не сработает и сервис не прочитает private.key).
if ! id -u hysteria &>/dev/null; then
    warn "Пользователь hysteria не создан официальным установщиком, создаю..."
    useradd --system --no-create-home --shell /usr/sbin/nologin hysteria || \
        die "Не удалось создать пользователя hysteria"
fi

# ================================================================
# 6. СЕРТИФИКАТЫ (самоподписанные, 10 лет)
# ================================================================
mkdir -p "$CERT_DIR"

GENERATE_CERT=true
if [ -f "$CERT_DIR/cert.crt" ] && [ -f "$CERT_DIR/private.key" ]; then
    ok "Сертификаты уже существуют: $CERT_DIR"
    read -p "  Перегенерировать? [y/N]: " REGEN_CERT
    [[ ! "${REGEN_CERT:-}" =~ ^[Yy]$ ]] && GENERATE_CERT=false
fi

if $GENERATE_CERT; then
    info "Генерирую самоподписанный сертификат (10 лет)..."
    # subjectAltName обязателен: серт только с CN Go-клиенты отвергают с
    # «relies on legacy Common Name field» ещё до проверки цепочки. На ноде с
    # доменом его всё равно заменит настоящий серт Caddy (proto_sync_certs).
    openssl req -x509 -nodes -newkey ec:<(openssl ecparam -name prime256v1) \
        -keyout "$CERT_DIR/private.key" \
        -out "$CERT_DIR/cert.crt" \
        -subj "/CN=$HY_SNI" -addext "subjectAltName=DNS:$HY_SNI" -days 3650 2>/dev/null
    ok "Сертификат создан: $CERT_DIR"
fi

# Права: hysteria должна читать оба файла. Проверяем явно.
chown -R hysteria:hysteria "$CERT_DIR" || die "chown на $CERT_DIR не удался"
chmod 600 "$CERT_DIR/private.key"
chmod 644 "$CERT_DIR/cert.crt"

# Sanity-check: hysteria может прочитать private.key?
if ! sudo -u hysteria test -r "$CERT_DIR/private.key"; then
    die "Пользователь hysteria не может прочитать $CERT_DIR/private.key — проверьте права"
fi
ok "Права на сертификаты выставлены корректно"

# ================================================================
# 7. КОНФИГ HYSTERIA 2
# ================================================================
info "Создаю конфиг: $CONFIG"

# Бэкап старого конфига если есть
if [ -f "$CONFIG" ]; then
    cp -a "$CONFIG" "${CONFIG}.bak.$(date +%s)"
    # Держим 5 последних: переустановка/обновление плодит бэкап каждый раз.
    ls -1t "${CONFIG}".bak.* 2>/dev/null | tail -n +6 | xargs -r rm -f
fi

cat > "$CONFIG" << EOF
listen: :${HY_PORT}

tls:
  cert: ${CERT_DIR}/cert.crt
  key: ${CERT_DIR}/private.key

auth:
  type: userpass
  userpass:
    ${FIRST_USER}: "${FIRST_PASS}"

masquerade:
  type: proxy
  proxy:
    url: https://${HY_SNI}/
    rewriteHost: true

obfs:
  type: salamander
  salamander:
    password: "${HY_OBFS}"

# QUIC recv-окна: большие, но ОГРАНИЧЕННЫЕ сверху (раньше max был 1 GiB —
# пара быстрых клиентов могла раздуть память процесса на всю ОЗУ).
# Профили «Слабый/Обычный сервер» меняются в менеджере: Настройки → 3.
quic:
  initStreamReceiveWindow: 8388608
  maxStreamReceiveWindow: 33554432
  initConnReceiveWindow: 20971520
  maxConnReceiveWindow: 67108864
  maxIdleTimeout: 30s
  keepAlivePeriod: 10s

trafficStats:
  listen: 127.0.0.1:25580
  secret: ${API_SECRET}
EOF

# Конфиг содержит секреты — закрываем от чужих, но даём прочитать hysteria
chown root:hysteria "$CONFIG"
chmod 640 "$CONFIG"
ok "Конфиг создан"

# ================================================================
# 8. ДАННЫЕ МЕНЕДЖЕРА И ЛОГИ
# ================================================================
mkdir -p "$DATA_DIR"
echo "$API_SECRET" > "$DATA_DIR/api_secret"
chmod 600 "$DATA_DIR/api_secret"
for f in stats.dat ips.dat expiry.dat disabled.dat speed.dat; do
    [ -f "$DATA_DIR/$f" ] || touch "$DATA_DIR/$f"
done
ok "Директория менеджера: $DATA_DIR"

setup_log_dir
ok "Лог-каталог: $LOG_DIR/error.log"

# ================================================================
# 9. УСТАНОВКА МЕНЕДЖЕРА (скачиваем из REPO_URL)
# ================================================================
install_manager_files
ok "Менеджер установлен в $INSTALL_DIR"

# ================================================================
# 10. ЗАПУСК СЕРВИСА
# ================================================================
info "Запускаю Hysteria 2..."
systemctl daemon-reload 2>/dev/null || true
if [ "$HY_AUTOSTART_ENABLED" = 1 ]; then
    systemctl enable hysteria-server.service 2>/dev/null || true
    ok "Автозапуск Hysteria включён"
else
    systemctl disable hysteria-server.service 2>/dev/null || true
    warn "Автозапуск Hysteria отключён (можно включить в Настройках менеджера)"
fi
systemctl restart hysteria-server.service
sleep 3

if systemctl is-active --quiet hysteria-server.service; then
    ok "Сервис запущен и работает"
else
    error "Сервис НЕ запустился! Последние строки лога:"
    journalctl -u hysteria-server.service -n 30 --no-pager 2>/dev/null || true
    die "Установка прервана: hysteria-server не запущен"
fi

# Проверяем, что порт реально слушается
if command -v ss &>/dev/null; then
    if ss -unlp 2>/dev/null | grep -q ":${HY_PORT} "; then
        ok "UDP-порт ${HY_PORT} прослушивается"
    else
        warn "UDP-порт ${HY_PORT} не виден в ss (возможно, всё ок, но проверьте вручную)"
    fi
fi

# ================================================================
# 11. ИТОГ
# ================================================================
SERVER_IP=$(curl -4s --max-time 5 https://ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')
LINK="hysteria2://${FIRST_USER}:${FIRST_PASS}@${SERVER_IP}:${HY_PORT}/?obfs=salamander&obfs-password=${HY_OBFS}&sni=${HY_SNI}&insecure=1#${FIRST_USER}"

echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║              Установка завершена!                           ║"
echo "╠══════════════════════════════════════════════════════════════╣"
echo "║ IP сервера      : $SERVER_IP"
echo "║ Порт            : $HY_PORT"
echo "║ SNI             : $HY_SNI"
echo "║ OBFS-пароль     : ${HY_OBFS:0:20}..."
echo "║ Пользователь    : $FIRST_USER"
echo "╠══════════════════════════════════════════════════════════════╣"
echo "║ Менеджер        : hy2-manager"
echo "║ Конфиг          : $CONFIG"
echo "║ Сертификаты     : $CERT_DIR"
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""
echo "🔗 ССЫЛКА ДЛЯ КЛИЕНТА:"
echo "$LINK"
echo ""
echo "💡 Вставьте в Hiddify, Nekobox, Streisand и т.д."
echo ""
echo "📌 Управление пользователями: hy2-manager"
echo ""
