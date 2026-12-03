#!/usr/bin/env bash
# =============================================================================
# ops.sh — Điểm vào của bộ công cụ vận hành Happy Recipe
#
# Chạy không tham số → menu tương tác.
# Chạy kèm lệnh con → gọi thẳng công cụ (dùng cho script/timer):
#     ops.sh health [-n]           ops.sh backup [-L]
#     ops.sh restore -l            ops.sh deploy -t nginx -s file.conf
#     ops.sh rotate -f FILE -k 5
# =============================================================================
set -euo pipefail

SELF="$(readlink -f "$0")"
BIN="$(dirname "$SELF")/bin"
# shellcheck source=lib/common.sh
source "$(dirname "$SELF")/lib/common.sh"

usage() {
    cat <<EOF
Cách dùng: $(basename "$0")                     # menu tương tác
           $(basename "$0") LỆNH [tham số...]    # gọi thẳng một công cụ

Bộ công cụ vận hành Happy Recipe (web-vm).

Lệnh:
  health   Kiểm tra sức khỏe hệ thống        (bin/healthcheck.sh)
  backup   Sao lưu CSDL + web, rsync backup-vm (bin/backup.sh)
  restore  Khôi phục từ bản sao lưu          (bin/restore.sh)
  deploy   Triển khai an toàn có rollback     (bin/deploy.sh)
  rotate   Xoay vòng một file log             (bin/logrotate.sh)

Mỗi lệnh có --help riêng, ví dụ: $(basename "$0") backup --help
EOF
}

# Hầu hết công cụ cần root → tự chạy lại bằng sudo (giữ nguyên tham số).
# Gọi được `ops ...` không cần gõ sudo; lưu ý `sudo ops` KHÔNG chạy được trên
# CentOS vì secure_path của sudo không chứa /usr/local/bin.
if (( EUID != 0 )) && [[ "${1:-}" != "-h" && "${1:-}" != "--help" && "${1:-}" != "help" ]]; then
    exec sudo -- "$SELF" "$@"
fi

# ----- Script sao lưu của nhóm (tùy chọn, cấu hình trong ops.conf) ------------
# run_ext SCRIPT [tham số...] — chạy script ngoài dưới user EXT_RUN_AS.
#   sudo -H: đặt HOME của user đó, để mysqldump đọc đúng ~/.my.cnf và ssh dùng
#   đúng khóa ~/.ssh của user đó.
run_ext() {
    local script="$1"; shift
    [[ -r "$script" ]] || die "Không đọc được script: $script" 2
    if [[ -n "${EXT_RUN_AS:-}" ]]; then
        sudo -H -u "$EXT_RUN_AS" -- bash "$script" "$@"
    else
        bash "$script" "$@"
    fi
}

# ext_backup — gọi script sao lưu của nhóm; output vừa hiện ra màn hình vừa
#   ghi vào cùng log mà cron dùng (health-check đọc log đó).
#   pipefail: mã lỗi của script không bị `tee` che mất.
ext_backup() {
    info "Gọi script sao lưu của nhóm: $EXT_BACKUP_CMD (user ${EXT_RUN_AS:-root})"
    if [[ -n "${BACKUP_STATUS_LOG:-}" ]]; then
        run_ext "$EXT_BACKUP_CMD" "$@" 2>&1 | tee -a "$BACKUP_STATUS_LOG"
    else
        run_ext "$EXT_BACKUP_CMD" "$@"
    fi
}

# ext_list — liệt kê bản sao lưu trên backup-vm (dùng khóa SSH của EXT_RUN_AS).
ext_list() {
    local cmd="ls -lht '$REMOTE_DIR' | head -n 15"
    echo "Các bản sao lưu trên $REMOTE_USER@$REMOTE_HOST:$REMOTE_DIR (mới nhất trước):"
    if [[ -n "${EXT_RUN_AS:-}" ]]; then
        sudo -H -u "$EXT_RUN_AS" -- ssh -o BatchMode=yes -o ConnectTimeout=10 "$REMOTE_USER@$REMOTE_HOST" "$cmd"
    else
        ssh -o BatchMode=yes -o ConnectTimeout=10 "$REMOTE_USER@$REMOTE_HOST" "$cmd"
    fi
}

# ----- Chế độ gọi thẳng -------------------------------------------------------
if (( $# > 0 )); then
    cmd="$1"; shift
    if [[ "$cmd" == backup || "$cmd" == restore ]]; then
        load_config
        if [[ -n "${EXT_BACKUP_CMD:-}" ]]; then
            setup_traps
            OPS_TOOL="$cmd"
            if [[ "$cmd" == backup ]]; then
                OPS_ALERT_ON_FAILURE=1      # sao lưu thất bại → gửi email
                ext_backup "$@"
            else
                ext_list || warn "Không liệt kê được bản sao lưu trên backup-vm."
                run_ext "$EXT_RESTORE_CMD" "$@"
            fi
            exit 0
        fi
    fi
    case "$cmd" in
        -h|--help|help) usage; exit 0 ;;
        health)  exec "$BIN/healthcheck.sh" "$@" ;;
        backup)  exec "$BIN/backup.sh" "$@" ;;
        restore) exec "$BIN/restore.sh" "$@" ;;
        deploy)  exec "$BIN/deploy.sh" "$@" ;;
        rotate)  exec "$BIN/logrotate.sh" "$@" ;;
        *) echo "Lệnh không hợp lệ: $cmd" >&2; usage >&2; exit 2 ;;
    esac
fi

# ----- Chế độ menu ------------------------------------------------------------
load_config
setup_traps

# run_tool lệnh... — chạy một công cụ con; công cụ lỗi KHÔNG làm menu thoát.
run_tool() {
    echo "────────────────────────────────────────────────────────────"
    local rc=0
    "$@" || rc=$?
    echo "────────────────────────────────────────────────────────────"
    if (( rc == 0 )); then
        echo "✔ Hoàn tất."
    else
        echo "✘ Công cụ kết thúc với mã $rc (xem log ở trên)."
    fi
}

# ask "câu hỏi" [mặc_định] — đọc một dòng; EOF (Ctrl+D) thì thoát menu.
ask() {
    local prompt="$1" def="${2:-}" ans
    if [[ -n "$def" ]]; then prompt+=" [$def]"; fi
    if ! read -r -p "$prompt: " ans; then
        echo; echo "Tạm biệt."; exit 0
    fi
    REPLY="${ans:-$def}"
}

pause() {
    read -r -p "Nhấn Enter để quay lại menu..." _ || exit 0
}

menu_health() {
    local args=()
    ask "Gửi email cảnh báo thật nếu có lỗi? (y/n)" "y"
    [[ "$REPLY" =~ ^[nN] ]] && args+=(-n)
    run_tool "$BIN/healthcheck.sh" "${args[@]}"
}

menu_backup() {
    if [[ -n "${EXT_BACKUP_CMD:-}" ]]; then
        echo "Sao lưu bằng script của nhóm: $EXT_BACKUP_CMD"
        run_tool ext_backup
        return 0
    fi
    local args=()
    ask "Đồng bộ sang backup-vm sau khi sao lưu? (y/n)" "y"
    [[ "$REPLY" =~ ^[nN] ]] && args+=(-L)
    run_tool "$BIN/backup.sh" "${args[@]}"
}

menu_restore() {
    if [[ -n "${EXT_RESTORE_CMD:-}" ]]; then
        run_tool ext_list
        echo "Khôi phục bằng script của nhóm: $EXT_RESTORE_CMD (lấy bản mới nhất, hỏi xác nhận)"
        run_tool run_ext "$EXT_RESTORE_CMD"
        return 0
    fi
    local args=()
    ask "Lấy bản sao lưu từ backup-vm thay vì cục bộ? (y/n)" "n"
    [[ "$REPLY" =~ ^[yY] ]] && args+=(-R)
    run_tool "$BIN/restore.sh" -l "${args[@]}"
    ask "Tên bản sao lưu (Enter = mới nhất)" "latest"
    local target="$REPLY"
    while true; do
        ask "Khôi phục phần nào? (db/web/all)" "all"
        case "$REPLY" in
            db|web|all) break ;;
            *) echo "Chỉ nhập db, web hoặc all." ;;
        esac
    done
    run_tool "$BIN/restore.sh" -f "$target" -p "$REPLY" "${args[@]}"
}

menu_deploy() {
    echo "  a) Cấu hình Nginx (.conf)"
    echo "  b) Backend (thư mục mã nguồn)"
    echo "  c) Frontend tĩnh (thư mục dist/)"
    echo "  d) Rollback backend về release trước"
    echo "  e) Rollback frontend về release trước"
    echo "  f) Liệt kê release backend/frontend"
    ask "Chọn" ""
    case "$REPLY" in
        a|b|c)
            local type
            case "$REPLY" in a) type=nginx ;; b) type=app ;; c) type=site ;; esac
            ask "Đường dẫn nguồn" ""
            if [[ -z "$REPLY" || ! -e "$REPLY" ]]; then
                echo "Không tồn tại: '${REPLY}'"
                return 0
            fi
            run_tool "$BIN/deploy.sh" -t "$type" -s "$REPLY"
            ;;
        d) run_tool "$BIN/deploy.sh" -t app -B ;;
        e) run_tool "$BIN/deploy.sh" -t site -B ;;
        f) run_tool "$BIN/deploy.sh" -t app -l; run_tool "$BIN/deploy.sh" -t site -l ;;
        *) echo "Lựa chọn không hợp lệ: '${REPLY}'" ;;
    esac
}

menu_rotate() {
    ask "File log cần xoay vòng" "${LOG_DIR}/ops.log"
    local file="$REPLY"
    if [[ ! -f "$file" ]]; then
        echo "Không phải file: '$file'"
        return 0
    fi
    while true; do
        ask "Giữ bao nhiêu thế hệ?" "${LOGROTATE_KEEP:-5}"
        [[ "$REPLY" =~ ^[1-9][0-9]*$ ]] && break
        echo "Cần một số nguyên ≥ 1."
    done
    run_tool "$BIN/logrotate.sh" -f "$file" -k "$REPLY"
}

menu_logs() {
    if [[ -n "${OPS_LOG_FILE:-}" && -f "$OPS_LOG_FILE" ]]; then
        tail -n 30 -- "$OPS_LOG_FILE"
    else
        journalctl -t ops-toolkit -n 30 --no-pager || true
    fi
}

menu_status() {
    systemctl --no-pager --lines=0 status "${WEB_SERVICE:-nginx}" "${APP_SERVICE:-happy-recipe}" "${DB_SERVICE:-mysqld}" || true
    echo
    systemctl --no-pager list-timers 'ops-*' || true
}

while true; do
    cat <<EOF

╔══════════════════════════════════════════════════╗
║   Happy Recipe — Bộ công cụ vận hành ($(hostname -s))
╠══════════════════════════════════════════════════╣
║  1) Health-check                                 ║
║  2) Sao lưu (backup)                             ║
║  3) Khôi phục (restore)                          ║
║  4) Triển khai (deploy / rollback)               ║
║  5) Xoay vòng log                                ║
║  6) Xem log bộ công cụ                           ║
║  7) Trạng thái dịch vụ & lịch chạy               ║
║  0) Thoát                                        ║
╚══════════════════════════════════════════════════╝
EOF
    ask "Chọn" ""
    case "$REPLY" in
        1) menu_health ;;
        2) menu_backup ;;
        3) menu_restore ;;
        4) menu_deploy ;;
        5) menu_rotate ;;
        6) menu_logs ;;
        7) menu_status ;;
        0|q|Q) echo "Tạm biệt."; exit 0 ;;
        "") continue ;;
        *) echo "Lựa chọn không hợp lệ: '$REPLY' — hãy nhập số từ 0 đến 7." ; continue ;;
    esac
    pause
done
