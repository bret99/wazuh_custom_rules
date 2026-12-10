#!/bin/bash
# uninstall_all.sh — неинтерактивное удаление сбора истории браузинга.
#   sudo ./uninstall_all.sh [--keep-data] [--dry-run]
set -u
D="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ "$(id -u)" -eq 0 ] || { echo "run as root"; exit 1; }
exec bash "$D/remove_browser_history_linux.sh" "$@"
