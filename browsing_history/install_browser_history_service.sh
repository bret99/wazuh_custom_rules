#!/bin/bash
#
# install_browser_history_service.sh (fixed)
#
# Installs systeminfocollect.py as a systemd oneshot+timer (preferred) or, when
# systemd is absent (containers, WSL, sysvinit), an hourly cron job.
#
# Fixes vs the original:
#   * resolves the python3 interpreter instead of hard-coding /usr/bin/python3
#     (ALT Linux, some Fedora, /usr/local installs);
#   * does NOT require install_dependencies.sh in the current directory (the
#     orchestrator may have run it already); it checks and offers to run it;
#   * installs the fixed collector from the script's own directory and version
#     stamps it;
#   * writes to /var/log with correct SELinux context where applicable;
#   * supports uninstall (SIC_UNINSTALL=1 or '--uninstall');
#   * idempotent: re-running upgrades the timer/unit in place.

set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COLLECTOR="$SCRIPT_DIR/systeminfocollect.py"
DEPS_SCRIPT="$SCRIPT_DIR/install_dependencies.sh"

INSTALL_DIR="/opt/systeminfocollect"
OUTPUT_FILE="/var/log/systeminfocollect.json"
LOG_FILE="/var/log/systeminfocollect.log"
SERVICE_NAME="systeminfocollect"
UNIT_DIR="/etc/systemd/system"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info(){ echo -e "${GREEN}[INFO]${NC} $*"; }
warn(){ echo -e "${YELLOW}[WARN]${NC} $*"; }
error(){ echo -e "${RED}[ERROR]${NC} $*"; }
have(){ command -v "$1" >/dev/null 2>&1; }

# --------------------------------------------------------------------------- #
uninstall() {
    info "Uninstalling System Information Collector..."
    if have systemctl; then
        systemctl disable --now "${SERVICE_NAME}.timer" 2>/dev/null || true
        systemctl stop "${SERVICE_NAME}.service" 2>/dev/null || true
        rm -f "$UNIT_DIR/${SERVICE_NAME}.service" "$UNIT_DIR/${SERVICE_NAME}.timer"
        systemctl daemon-reload 2>/dev/null || true
        systemctl reset-failed "${SERVICE_NAME}.service" 2>/dev/null || true
    fi
    if have crontab; then
        ( crontab -l 2>/dev/null | grep -v "$INSTALL_DIR/systeminfocollect.py" ) | crontab - 2>/dev/null || true
    fi
    if have restorecon; then restorecon -v "$OUTPUT_FILE" "$LOG_FILE" 2>/dev/null || true; fi
    rm -rf "$INSTALL_DIR"
    if [ "${SIC_KEEP_DATA:-0}" = "1" ]; then
        info "Service removed; collected data kept at: $OUTPUT_FILE"
    else
        rm -f "$OUTPUT_FILE" "$LOG_FILE"
        info "Service, installed files and collected data removed."
    fi
}

[ "${1:-}" = "--uninstall" ] && { [ "$(id -u)" -ne 0 ] && { error "run as root"; exit 1; }; uninstall; exit 0; }
[ "${SIC_UNINSTALL:-0}" = "1" ] && { [ "$(id -u)" -ne 0 ] && { error "run as root"; exit 1; }; uninstall; exit 0; }

# --------------------------------------------------------------------------- #
resolve_python() {
    for p in python3 /usr/bin/python3 /usr/local/bin/python3 /usr/libexec/platform-python; do
        if command -v "$p" >/dev/null 2>&1 && "$p" -c "import sqlite3" >/dev/null 2>&1; then
            command -v "$p"; return 0
        fi
    done
    return 1
}

# --------------------------------------------------------------------------- #
# Cron fallback helpers (for hosts without systemd: containers, WSL, ALT-mini).
# --------------------------------------------------------------------------- #
install_cron_daemon() {
    have crontab && return 0
    info "crontab missing, trying to install a cron daemon..."
    if have apt-get; then
        ( command -v timeout >/dev/null 2>&1 && timeout 600 apt-get update -q || apt-get update -q ) >/dev/null 2>&1 || true
        # Install candidates ONE AT A TIME: apt aborts the whole transaction if
        # any requested package is unknown, so never pass them together.
        # Debian/Ubuntu keep it in "cron"; ALT Linux in "vixie-cron".
        local pkg
        for pkg in cron vixie-cron crond cronie; do
            have crontab && break
            ( command -v timeout >/dev/null 2>&1 \
                && DEBIAN_FRONTEND=noninteractive timeout 600 apt-get install -y -q \
                   -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$pkg" \
                || DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
                   -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$pkg" \
              ) >/dev/null 2>&1 || true
        done
    fi
    if ! have crontab && have dnf; then
        dnf install -y cronie >/dev/null 2>&1 || true
    fi
    if ! have crontab && have yum; then
        yum install -y cronie >/dev/null 2>&1 || true
    fi
    if ! have crontab && have zypper; then
        zypper --non-interactive install cron >/dev/null 2>&1 || true
    fi
    if ! have crontab && have pacman; then
        pacman -S --noconfirm --needed cronie >/dev/null 2>&1 || true
    fi
    # last resort on ALT: query the package that owns /usr/bin/crontab
    if ! have crontab && have apt-get && [ -f /etc/altlinux-release ]; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y vixie-cron >/dev/null 2>&1 || true
    fi
}

start_cron_daemon() {
    # In a container there is usually no init that starts cron for us.
    for d in crond cron; do
        if have "$d"; then
            pgrep -x "$d" >/dev/null 2>&1 || "$d" >/dev/null 2>&1 || true
            return 0
        fi
    done
    if have service; then service cron start >/dev/null 2>&1 || service crond start >/dev/null 2>&1 || true; fi
}

main() {
    [ "$(id -u)" -ne 0 ] && { error "Please run as root"; exit 1; }
    info "Starting System Information Collector installation..."

    if [ ! -f "$COLLECTOR" ]; then
        error "systeminfocollect.py not found next to this installer ($COLLECTOR)"
        exit 1
    fi

    local PY
    if ! PY="$(resolve_python)"; then
        warn "python3 with the sqlite3 module was not found."
        if [ -f "$DEPS_SCRIPT" ]; then
            info "Running $DEPS_SCRIPT ..."
            bash "$DEPS_SCRIPT" || true
        fi
        if ! PY="$(resolve_python)"; then
            error "Still no usable python3. Aborting."
            exit 1
        fi
    fi
    info "Using interpreter: $PY ($("$PY" --version 2>&1))"

    install -d -m 0755 "$INSTALL_DIR"
    install -m 0755 "$COLLECTOR" "$INSTALL_DIR/systeminfocollect.py"
    [ -f "$DEPS_SCRIPT" ] && install -m 0755 "$DEPS_SCRIPT" "$INSTALL_DIR/install_dependencies.sh"
    printf 'installed=%s\nsource=%s\ninterpreter=%s\n' \
        "$(date -u +%FT%TZ)" "$COLLECTOR" "$PY" > "$INSTALL_DIR/VERSION"

    # output + log files
    touch "$OUTPUT_FILE" "$LOG_FILE"
    chmod 0644 "$OUTPUT_FILE" "$LOG_FILE"
    if have restorecon; then restorecon "$OUTPUT_FILE" "$LOG_FILE" 2>/dev/null || true; fi

    if have systemctl && [ -d /run/systemd/system ]; then
        info "systemd detected — installing oneshot service + hourly timer"
        cat > "$UNIT_DIR/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=System Information Collector (browser history)
After=network.target

[Service]
Type=oneshot
User=root
ExecStart=${PY} ${INSTALL_DIR}/systeminfocollect.py
Nice=10
IOSchedulingClass=idle
StandardOutput=journal
StandardError=journal
EOF
        cat > "$UNIT_DIR/${SERVICE_NAME}.timer" <<EOF
[Unit]
Description=Run System Information Collector hourly

[Timer]
OnBootSec=5min
OnCalendar=hourly
Persistent=true
RandomizedDelaySec=300

[Install]
WantedBy=timers.target
EOF
        systemctl daemon-reload
        systemctl enable --now "${SERVICE_NAME}.timer"
        info "Timer enabled. Next runs:"
        systemctl list-timers "${SERVICE_NAME}.timer" --no-pager 2>/dev/null | head -3 || true
    else
        warn "systemd not available — falling back to cron"
        install_cron_daemon
        if ! have crontab; then
            error "crontab not found and systemd absent; cannot schedule. Install cron and re-run."
            exit 1
        fi
        ( crontab -l 2>/dev/null | grep -v "$INSTALL_DIR/systeminfocollect.py"
          echo "17 * * * * ${PY} ${INSTALL_DIR}/systeminfocollect.py >/dev/null 2>&1" ) | crontab -
        info "Hourly cron job installed."
        start_cron_daemon
    fi

    info "Installation completed."
    info "  interpreter : $PY"
    info "  install dir : $INSTALL_DIR"
    info "  data file   : $OUTPUT_FILE"
    info "  log file    : $LOG_FILE"
    info "  uninstall   : $0 --uninstall"
}

main "$@"
