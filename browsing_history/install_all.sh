#!/bin/bash
#
# install_all.sh — единый неинтерактивный установщик сбора истории браузинга.
# Запуск от root, без TTY:   sudo ./install_all.sh
#
# 1) удаляет прежнюю установку (опционально);
# 2) ставит python3+sqlite3;
# 3) ставит инкрементальный коллектор + systemd-timer/cron;
# 4) включает ежедневную очистку лога (state сохраняется);
# 5) делает первый сбор.
#
# Переменные: SIC_KEEP_DATA=1, SIC_NO_CLEAN=1, SIC_STATE, SIC_OUTPUT.
#
set -u
D="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG=/var/log/browsing_history_install.log
OUT="${SIC_OUTPUT:-/var/log/systeminfocollect.json}"
R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'; N='\033[0m'
info(){ echo -e "${G}[INFO]${N} $*" | tee -a "$LOG"; }
warn(){ echo -e "${Y}[WARN]${N} $*" | tee -a "$LOG"; }
err(){ echo -e "${R}[ERROR]${N} $*" | tee -a "$LOG"; }
[ "$(id -u)" -eq 0 ] || { echo "run as root"; exit 1; }
mkdir -p /var/log; : > "$LOG"
info "=== install browsing history $(date -u +%FT%TZ) ==="
[ -r /etc/os-release ] && { . /etc/os-release; info "OS: ${PRETTY_NAME:-unknown}"; }

if [ "${SIC_NO_CLEAN:-0}" != "1" ] && [ -x "$D/remove_browser_history_linux.sh" ]; then
  info "step 1/5: removing previous installation..."
  bash "$D/remove_browser_history_linux.sh" $([ "${SIC_KEEP_DATA:-0}" = "1" ] && echo --keep-data) >>"$LOG" 2>&1 || true
else
  info "step 1/5: cleanup skipped"
fi

info "step 2/5: installing dependencies..."
bash "$D/install_dependencies.sh" >>"$LOG" 2>&1 || { err "dependencies failed; see $LOG"; exit 2; }

info "step 3/5: installing collector + scheduler..."
bash "$D/install_browser_history_service.sh" >>"$LOG" 2>&1 || { err "service install failed; see $LOG"; exit 3; }

info "step 4/5: enabling daily log cleanup (state preserved)..."
[ -x "$D/clear_browsing_history.sh" ] && bash "$D/clear_browsing_history.sh" --install >>"$LOG" 2>&1 || true

info "step 5/5: first collection..."
PY="$(command -v python3 || true)"
[ -n "$PY" ] && "$PY" /opt/systeminfocollect/systeminfocollect.py >>"$LOG" 2>&1 || true
L=0; [ -f "$OUT" ] && L=$(wc -l < "$OUT" 2>/dev/null || echo 0)
info "done. collected lines: $L ; output: $OUT ; state: /var/lib/systeminfocollect/state.json"
info "check: systemctl status systeminfocollect.timer  (или crontab -l)"
echo "INSTALL_OK lines=$L"
