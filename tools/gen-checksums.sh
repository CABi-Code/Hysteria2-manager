#!/bin/bash
# Пересобрать SHA256SUMS для файлов, которые install.sh скачивает на ноды.
# Запускать перед тегом/релизом: без файла установщик обновляется, но пишет
# предупреждение «целостность проверена только синтаксисом».
# Подпись (SHA256SUMS.sig) — отдельный шаг владельца ключа; установщик проверяет
# только суммы, потому что публичный ключ пока не зашит.
set -euo pipefail
cd "$(dirname "$0")/.."
{
    printf '%s\n' hy2-manager.sh VERSION
    find lib -maxdepth 1 -type f | sort
    find webapi -maxdepth 1 -type f ! -name FILES | sort
} | while IFS= read -r f; do sha256sum "$f"; done > SHA256SUMS
echo "SHA256SUMS: $(wc -l < SHA256SUMS) файлов"
