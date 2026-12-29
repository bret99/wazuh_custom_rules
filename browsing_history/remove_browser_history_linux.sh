#!/bin/bash
#
# remove_browser_history_linux.sh
#
# Removes a PREVIOUS (original, non-working) install of the Linux
# browsing-history collector, plus any state it created, so that the fixed
# version can be deployed on a clean host.
#
# What it removes:
#   * systemd units  systeminfocollect.service / systeminfocollect.timer
#   * cron entries that reference systeminfocollect.py
#   * /opt/systeminfocollect
#   * /var/log/systeminfocollect.json / .log   (data is optional: keep with -k)
#
# It DOES NOT touch browser history databases or Wazuh itself.
#
# Usage:
#   sudo ./remove_browser_history_linux.sh          # full removal
#   sudo ./remove_browser_history_linux.sh --keep-data   # keep the JSON/log
#   sudo ./remove_browser_history_linux.sh --dry-run     # show what would happen
#
set -u
INSTALL_DIR="/opt/systeminfocollect"
OUTPUT_FILE="/var/log/systeminfocollect.json"
LOG_FILE="/var/log/systeminfocollect.log"
SERVICE_NAME="systeminfocollect"
UNIT_DIR="/etc/systemd/system"

KEEP_DATA=0; DRY=0
for a in "$@"; do
  case "$a" in
    --keep-data) KEEP_DATA=1 ;;
    --dry-run)   DRY=1 ;;
    -h|--help)   sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown option: $a"; exit 2 ;;
  esac
done

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info(){ echo -e "${GREEN}[INFO]${NC} $*"; }
warn(){ echo -e "${YELLOW}[WARN]${NC} $*"; }
run(){ if [ "$DRY" = "1" ]; then echo "  DRY: $*"; else eval "$@"; fi; }

[ "$(id -u)" -ne 0 ] && { echo "Please run as root (sudo)"; exit 1; }

info "Removing previous Linux browsing-history collector install..."

# 1) systemd (remove unit files even if systemctl is unavailable)
info "systemd units"
if command -v systemctl >/dev/null 2>&1; then
  run "systemctl disable --now ${SERVICE_NAME}.timer 2>/dev/null || true"
  run "systemctl disable --now ${SERVICE_NAME}-clear.timer 2>/dev/null || true"
  run "systemctl stop ${SERVICE_NAME}.service 2>/dev/null || true"
fi
run "rm -f ${UNIT_DIR}/${SERVICE_NAME}.service"
run "rm -f ${UNIT_DIR}/${SERVICE_NAME}.timer"
run "rm -f ${UNIT_DIR}/${SERVICE_NAME}-clear.service"
run "rm -f ${UNIT_DIR}/${SERVICE_NAME}-clear.timer"
if command -v systemctl >/dev/null 2>&1; then
  run "systemctl daemon-reload 2>/dev/null || true"
  run "systemctl reset-failed ${SERVICE_NAME}.service ${SERVICE_NAME}.timer 2>/dev/null || true"
fi

# 2) cron (root + every user crontab)
if command -v crontab >/dev/null 2>&1; then
  info "cron entries"
    if crontab -l 2>/dev/null | grep -qE "systeminfocollect(\.py|\.json)|# sic-(clear|collect)"; then
      if [ "$DRY" = "1" ]; then
        echo "  DRY: crontab -l | grep -vE systeminfocollect | crontab -"
      else
        crontab -l 2>/dev/null \
          | grep -vE "systeminfocollect(\.py|\.json)|# sic-(clear|collect)" \
          | crontab - 2>/dev/null || true
      fi
    fi
  for u in $(cut -d: -f1 /etc/passwd 2>/dev/null); do
    if crontab -u "$u" -l 2>/dev/null | grep -q "systeminfocollect.py"; then
      run "crontab -u '$u' -l 2>/dev/null | grep -v systeminfocollect.py | crontab -u '$u' - 2>/dev/null || true"
    fi
  done
fi

# 2b) system-wide cron files (e.g. /etc/cron.d) left by some deployments
for f in /etc/cron.d/* /etc/cron.hourly/* /etc/cron.daily/*; do
  [ -f "$f" ] || continue
  if grep -qE "systeminfocollect(\.py|\.json)|# sic-(clear|collect)" "$f" 2>/dev/null; then
    run "rm -f '$f'"
  fi
done

# 3) files
info "installed files"
run "rm -rf ${INSTALL_DIR}"
if [ "$KEEP_DATA" = "1" ]; then
  warn "keeping data/log/state: $OUTPUT_FILE $LOG_FILE /var/lib/systeminfocollect"
else
  run "rm -f ${OUTPUT_FILE} ${LOG_FILE}"
  run "rm -rf /var/lib/systeminfocollect"
fi

# 4) systemd-journal entries for the unit (optional cleanup)
if command -v journalctl >/dev/null 2>&1; then
  info "journal (rotated automatically; use 'journalctl --vacuum-time' if desired)"
fi

info "Done."
[ "$KEEP_DATA" = "0" ] && info "Browser history databases and Wazuh itself were not touched."
