#!/bin/bash
#
# clear_browsing_history.sh — Linux analogue of create_clear_browsing_history.bat
#
# Truncates the collected output log to save disk space.  The collector keeps a
# separate state file with per-profile watermarks, so clearing the log does NOT
# cause re-collection and does NOT lose new visits — exactly like the Windows
# "ClearBrowsingHistory" scheduled task.
#
# Safe under Wazuh logcollector: we truncate in place (not unlink+create) so the
# agent keeps the same inode, and we do it atomically-ish with a locked copy.
#
# Usage:
#   sudo ./clear_browsing_history.sh            # truncate now
#   sudo ./clear_browsing_history.sh --keep-lines 1000   # keep last N lines
#   sudo ./clear_browsing_history.sh --install  # add daily systemd timer/cron
#
set -u
OUTPUT_FILE="${SIC_OUTPUT:-/var/log/systeminfocollect.json}"
STATE_FILE="${SIC_STATE:-/var/lib/systeminfocollect/state.json}"
KEEP=0
ACTION="now"
for a in "$@"; do
  case "$a" in
    --keep-lines) shift; KEEP="${1:-0}" ;;
    --install) ACTION="install" ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
  esac
done
[ "$(id -u)" -eq 0 ] || { echo "run as root"; exit 1; }

truncate_log() {
  [ -f "$OUTPUT_FILE" ] || { echo "no output file ($OUTPUT_FILE)"; return 0; }
  if [ "$KEEP" -gt 0 ] 2>/dev/null; then
    tmp="$(mktemp)"
    tail -n "$KEEP" "$OUTPUT_FILE" > "$tmp" 2>/dev/null || true
    cat "$tmp" > "$OUTPUT_FILE"       # in-place rewrite, same inode
    rm -f "$tmp"
  else
    : > "$OUTPUT_FILE"                # truncate in place, same inode
  fi
  echo "cleared: $OUTPUT_FILE (kept lines: $KEEP). state untouched: $STATE_FILE"
}

install_schedule() {
  echo "installing daily cleanup (03:30)..."
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    cat > /etc/systemd/system/systeminfocollect-clear.service <<EOF
[Unit]
Description=Rotate browser-history output log (state is preserved)
[Service]
Type=oneshot
ExecStart=/bin/sh -c ': > ${OUTPUT_FILE}'
EOF
    cat > /etc/systemd/system/systeminfocollect-clear.timer <<EOF
[Unit]
Description=Daily browser-history log rotation
[Timer]
OnCalendar=*-*-* 03:30:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now systeminfocollect-clear.timer
    echo "timer installed: systeminfocollect-clear.timer"
  elif command -v crontab >/dev/null 2>&1; then
    # Remove only previous *clear* jobs.  Never match on
    # "systeminfocollect.json" alone: the collector job line itself contains
    # SIC_OUTPUT=/var/log/systeminfocollect.json and would be wiped out.
    ( crontab -l 2>/dev/null \
        | grep -v "# sic-clear" \
        | grep -vF ": > ${OUTPUT_FILE}"
      echo "30 3 * * * : > ${OUTPUT_FILE} # sic-clear" ) | crontab -
    echo "cron job installed (daily 03:30)."
  else
    echo "neither systemd nor cron available; run '$0' manually or via your scheduler."
    exit 1
  fi
}

case "$ACTION" in
  install) install_schedule ;;
  *) truncate_log ;;
esac
