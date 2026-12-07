#!/bin/bash
#
# install_all.sh — единый неинтерактивный установщик сбора истории браузинга
# (Linux). Запускать от root, без TTY:  sudo ./install_all.sh
#
# Что делает:
#   1) удаляет предыдущую (в т.ч. нерабочую оригинальную) установку, если есть;
#   2) ставит зависимости (python3 + sqlite3) для текущего дистрибутива;
#   3) устанавливает коллектор и systemd-timer (или cron, если systemd нет);
#   4) делает первый сбор и печатает сводку.
#
# Переменные окружения (все необязательны):
#   SIC_KEEP_DATA=1     — не удалять /var/log/systeminfocollect.json при очистке
#   SIC_NO_CLEAN=1      — не удалять прежнюю установку перед новой
#   SIC_ALLOW_PYTHON_BUILD=1 — разрешить сборку Python из исходников (крайний случай)
#   SIC_MAX_ROWS=50000  — лимит записей на одну БД
#
# Код возврата: 0 — успех, иначе — ошибка (см. сообщения).
#
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="/var/log"
LOG_FILE="$LOG_DIR/browsing_history_install.log"
OUTPUT_FILE="$LOG_DIR/systeminfocollect.json"

GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; NC='\033[0m'
info(){ echo -e "${GREEN}[INFO]${NC} $*" | tee -a "$LOG_FILE"; }
warn(){ echo -e "${YELLOW}[WARN]${NC} $*" | tee -a "$LOG_FILE"; }
error(){ echo -e "${RED}[ERROR]${NC} $*" | tee -a "$LOG_FILE"; }

need_root(){ [ "$(id -u)" -eq 0 ] || { error "Запуск только от root"; exit 1; }; }

main(){
    need_root
    mkdir -p "$LOG_DIR"; : > "$LOG_FILE"
    info "=== Установка сбора истории браузинга (Linux) $(date -u +%FT%TZ) ==="
    if [ -r /etc/os-release ]; then . /etc/os-release; info "OS: ${PRETTY_NAME:-unknown}"; fi

    # 1) очистка прежней установки (idempotent)
    if [ "${SIC_NO_CLEAN:-0}" != "1" ] && [ -x "$SCRIPT_DIR/remove_browser_history_linux.sh" ]; then
        info "Шаг 1/4: удаление прежней установки (если была)..."
        SIC_KEEP_DATA="${SIC_KEEP_DATA:-0}" bash "$SCRIPT_DIR/remove_browser_history_linux.sh" \
            $([ "${SIC_KEEP_DATA:-0}" = "1" ] && echo --keep-data) >>"$LOG_FILE" 2>&1 \
            && info "Очистка выполнена." || warn "Очистка завершилась с замечаниями (продолжаем)."
    else
        info "Шаг 1/4: очистка пропущена (SIC_NO_CLEAN=1 или нет скрипта)."
    fi

    # 2) зависимости
    info "Шаг 2/4: установка зависимостей..."
    if ! bash "$SCRIPT_DIR/install_dependencies.sh" >>"$LOG_FILE" 2>&1; then
        error "Не удалось установить зависимости. См. $LOG_FILE"
        exit 2
    fi
    info "Зависимости установлены."

    # 3) служба
    info "Шаг 3/4: установка коллектора и таймера/крона..."
    if ! bash "$SCRIPT_DIR/install_browser_history_service.sh" >>"$LOG_FILE" 2>&1; then
        error "Не удалось установить службу. См. $LOG_FILE"
        exit 3
    fi
    info "Служба установлена."

    # 4) первый сбор
    info "Шаг 4/4: первый сбор истории..."
    local py
    py="$(command -v python3 || true)"
    if [ -n "$py" ]; then
        "$py" /opt/systeminfocollect/systeminfocollect.py >>"$LOG_FILE" 2>&1 || true
    fi

    local lines=0
    [ -f "$OUTPUT_FILE" ] && lines=$(wc -l < "$OUTPUT_FILE" 2>/dev/null || echo 0)
    info "Готово. Собрано строк: ${lines}. Файл: $OUTPUT_FILE"
    info "Проверка службы: systemctl status systeminfocollect.timer  (или: crontab -l)"
    info "Лог установки: $LOG_FILE"
    echo "INSTALL_OK lines=${lines}"
}

main "$@"
