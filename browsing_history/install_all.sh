#!/bin/bash
#
# install_all.sh — единый неинтерактивный установщик сбора истории браузинга.
# Запуск от root:   sudo ./install_all.sh   (или: bash ./install_all.sh)
#
# Устанавливает сборщик "с нуля":
#   1) зависимости (python3 + модуль sqlite3 + sqlite3 CLI);
#   2) инкрементальный коллектор в /opt/systeminfocollect;
#   3) systemd timer (или cron, если systemd нет);
#   4) ежедневную очистку лога (state/watermark сохраняется);
#   5) выполняет первый сбор.
#
# Повторный запуск поверх уже установленного сборщика безопасен:
# state.json, /var/log/systeminfocollect.json и лог не удаляются,
# обновляются только файлы коллектора и systemd-юниты.
#
# Файлы для установки должны лежать рядом со скриптом:
#   install_dependencies.sh, install_browser_history_service.sh,
#   systeminfocollect.py, clear_browsing_history.sh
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

for f in install_dependencies.sh install_browser_history_service.sh systeminfocollect.py; do
    [ -f "$D/$f" ] || { echo "ERROR: missing required file: $D/$f"; exit 1; }
done

mkdir -p /var/log
: > "$LOG"
info "=== install browsing history $(date -u +%FT%TZ) ==="
[ -r /etc/os-release ] && { . /etc/os-release; info "OS: ${PRETTY_NAME:-unknown}"; }

info "step 1/5: installing dependencies..."
bash "$D/install_dependencies.sh" >>"$LOG" 2>&1 || { err "dependencies failed; see $LOG"; exit 2; }

info "step 2/5: installing collector + scheduler..."
bash "$D/install_browser_history_service.sh" >>"$LOG" 2>&1 || { err "service install failed; see $LOG"; exit 3; }

info "step 3/5: enabling daily log cleanup (state preserved)..."
if [ -f "$D/clear_browsing_history.sh" ]; then
    bash "$D/clear_browsing_history.sh" --install >>"$LOG" 2>&1 || warn "daily cleanup install failed"
else
    warn "clear_browsing_history.sh not found; daily cleanup skipped"
fi

info "step 4/5: checking installed files..."
ls -l /opt/systeminfocollect/systeminfocollect.py >>"$LOG" 2>&1 || true

info "step 5/5: first collection..."
PY="$(sed -n 's/^interpreter=//p' /opt/systeminfocollect/VERSION 2>/dev/null | head -n 1)"
[ -n "$PY" ] && [ -x "$PY" ] || PY="$(command -v python3 || true)"
if [ -n "$PY" ]; then
    "$PY" /opt/systeminfocollect/systeminfocollect.py >>"$LOG" 2>&1 || true
fi
L=0; [ -f "$OUT" ] && L=$(wc -l < "$OUT" 2>/dev/null || echo 0)
info "done. collected lines: $L ; output: $OUT ; state: /var/lib/systeminfocollect/state.json"
info "check: systemctl status systeminfocollect.timer  (or crontab -l)"
info "uninstall later: bash /opt/systeminfocollect/uninstall_all.sh"
echo "INSTALL_OK lines=$L"
