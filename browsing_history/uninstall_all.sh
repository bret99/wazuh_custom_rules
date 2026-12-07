#!/bin/bash
#
# uninstall_all.sh — неинтерактивное удаление сбора истории браузинга (Linux).
#
# Удаляет:
#   * systemd-юниты systeminfocollect.service / .timer
#   * cron-записи с systeminfocollect.py (root и всех пользователей)
#   * /opt/systeminfocollect
#   * (по умолчанию) /var/log/systeminfocollect.json и .log
#
# НЕ трогает: базы истории браузеров и сам Wazuh.
#
# Запуск: sudo ./uninstall_all.sh [--keep-data] [--dry-run]
#
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ "$(id -u)" -eq 0 ] || { echo "Запуск только от root"; exit 1; }

exec bash "$SCRIPT_DIR/remove_browser_history_linux.sh" "$@"
