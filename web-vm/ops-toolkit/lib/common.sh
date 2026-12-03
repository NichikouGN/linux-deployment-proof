#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# lib/common.sh — Thư viện dùng chung cho bộ công cụ vận hành Happy Recipe
#
# Mọi script trong bin/ đều `source` file này để dùng chung:
#   - nạp cấu hình (conf/ops.conf)
#   - ghi log thống nhất: file log + stderr + journald (logger)
#   - bẫy lỗi: trap ERR (ghi rõ dòng/lệnh lỗi) và trap EXIT (dọn dẹp, báo kết quả)
#   - khóa chống chạy chồng (flock)
#   - gửi cảnh báo email qua msmtp (hoặc lệnh mail), có thời gian chờ (cooldown)
#     để không spam hộp thư khi một lỗi kéo dài
#
# File này KHÔNG tự bật `set -euo pipefail`; mỗi script tự bật ở đầu file để
# người đọc thấy ngay chế độ chạy của script đó.
# =============================================================================

# Chặn việc source hai lần.
[[ -n "${_OPS_COMMON_LOADED:-}" ]] && return 0
_OPS_COMMON_LOADED=1

# Thư mục gốc của bộ công cụ (thư mục cha của lib/).
OPS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# File cấu hình: ưu tiên biến OPS_CONF / cờ -c, sau đó /etc/ops-toolkit/ops.conf
# (bản do install.sh cài, sửa ở đây), cuối cùng là bản mẫu trong thư mục mã.
if [[ -z "${OPS_CONF:-}" ]]; then
    if [[ -r /etc/ops-toolkit/ops.conf ]]; then
        OPS_CONF=/etc/ops-toolkit/ops.conf
    else
        OPS_CONF="$OPS_ROOT/conf/ops.conf"
    fi
fi
# Tên công cụ đang chạy, dùng làm nhãn trong log (vd: "backup").
OPS_TOOL="$(basename "$0" .sh)"

# Danh sách đường dẫn tạm sẽ bị xóa khi script kết thúc (xem on_exit).
OPS_TMP_PATHS=()
# Tên các hàm sẽ được gọi khi script thoát (đăng ký bằng add_exit_hook).
OPS_EXIT_HOOKS=()
# Script có thể đặt lý do kết thúc khác 0 mà KHÔNG phải lỗi của script
# (vd: health-check đã làm đúng việc là phát hiện sự cố).
OPS_EXIT_REASON=""
# Đặt =1 trong script nếu muốn tự gửi cảnh báo khi script kết thúc với lỗi.
OPS_ALERT_ON_FAILURE=0
# Có thể đặt =1 (cờ -n) để chỉ ghi cảnh báo ra log, không gửi email thật.
OPS_ALERT_DRY_RUN="${OPS_ALERT_DRY_RUN:-0}"

# ---------------------------------------------------------------------------
# Ghi log
# ---------------------------------------------------------------------------

# log LEVEL message...
#   Ghi một dòng có thời gian, mức độ và tên công cụ vào:
#     1) stderr (người đang chạy thấy ngay)
#     2) file log của bộ công cụ ($LOG_DIR/ops.log)
#     3) journald qua `logger` (xem bằng: journalctl -t ops-toolkit)
log() {
    local level="$1"; shift
    local msg="$*"
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [$level] [$OPS_TOOL] $msg"

    printf '%s\n' "$line" >&2

    if [[ -n "${OPS_LOG_FILE:-}" ]]; then
        # `|| true`: không để lỗi ghi file log làm script dừng.
        printf '%s\n' "$line" >>"$OPS_LOG_FILE" 2>/dev/null || true
    fi

    if command -v logger >/dev/null 2>&1; then
        local prio="user.info"
        case "$level" in
            WARN)  prio="user.warning" ;;
            ERROR) prio="user.err" ;;
            ALERT) prio="user.crit" ;;
        esac
        logger -t ops-toolkit -p "$prio" -- "[$OPS_TOOL] $msg" 2>/dev/null || true
    fi
}

info() { log INFO "$@"; }
warn() { log WARN "$@"; }
error() { log ERROR "$@"; }

# die message [exit_code] — ghi lỗi rồi thoát.
die() {
    error "$1"
    exit "${2:-1}"
}

# ---------------------------------------------------------------------------
# Bẫy lỗi
# ---------------------------------------------------------------------------

# Được gọi bởi trap ERR. Bash đã truyền vào: mã lỗi, số dòng, lệnh gây lỗi.
on_err() {
    local rc="$1" line="$2" cmd="$3"
    error "Lệnh thất bại (mã $rc) tại ${BASH_SOURCE[1]:-?}:$line → $cmd"
}

# Được gọi bởi trap EXIT, chạy cả khi thành công lẫn khi lỗi.
on_exit() {
    local rc=$?
    # Tắt trap ERR trong lúc dọn dẹp để tránh vòng lặp log.
    trap - ERR
    set +e

    # Chạy các hàm dọn dẹp đã đăng ký (vd: khởi động lại app sau khi restore),
    # theo thứ tự ngược với lúc đăng ký.
    local i
    for (( i = ${#OPS_EXIT_HOOKS[@]} - 1; i >= 0; i-- )); do
        "${OPS_EXIT_HOOKS[i]}" || error "Hàm dọn dẹp ${OPS_EXIT_HOOKS[i]} thất bại."
    done

    local p
    for p in "${OPS_TMP_PATHS[@]}"; do
        [[ -n "$p" && -e "$p" ]] && rm -rf -- "$p"
    done

    if (( rc == 0 )); then
        info "Kết thúc: thành công."
    elif [[ -n "$OPS_EXIT_REASON" ]]; then
        warn "Kết thúc: $OPS_EXIT_REASON (mã thoát $rc)."
    else
        error "Kết thúc: THẤT BẠI (mã thoát $rc)."
        if (( OPS_ALERT_ON_FAILURE == 1 )); then
            send_alert "${OPS_TOOL}-failed" \
                "[$(hostname -s)] $OPS_TOOL THẤT BẠI" \
                "Công cụ '$OPS_TOOL' trên $(hostname -s) kết thúc với mã $rc lúc $(date '+%F %T').
Xem chi tiết: ${OPS_LOG_FILE:-journalctl -t ops-toolkit}"
        fi
    fi
    exit "$rc"
}

# setup_traps — gắn bẫy ERR và EXIT.
#   -o errtrace (set -E) để trap ERR có hiệu lực cả bên trong hàm.
#   Dấu nháy đơn: các biến $? $LINENO $BASH_COMMAND được tính LÚC lỗi xảy ra,
#   không phải lúc gắn trap.
setup_traps() {
    set -o errtrace
    trap 'on_err "$?" "$LINENO" "$BASH_COMMAND"' ERR
    trap on_exit EXIT
}

# ---------------------------------------------------------------------------
# Cấu hình & tiện ích chung
# ---------------------------------------------------------------------------

# load_config — nạp file cấu hình rồi chuẩn bị thư mục log/state.
load_config() {
    [[ -r "$OPS_CONF" ]] || { echo "Không đọc được file cấu hình: $OPS_CONF" >&2; exit 2; }
    # shellcheck source=../conf/ops.conf
    source "$OPS_CONF"

    LOG_DIR="${LOG_DIR:-/var/log/ops-toolkit}"
    STATE_DIR="${STATE_DIR:-/var/lib/ops-toolkit}"
    mkdir -p "$LOG_DIR" "$STATE_DIR" 2>/dev/null || true
    if [[ -w "$LOG_DIR" ]]; then
        OPS_LOG_FILE="$LOG_DIR/ops.log"
    else
        OPS_LOG_FILE=""
    fi
}

# require_root — công cụ cần quyền root (đọc /etc, systemctl, ghi /backup...).
require_root() {
    if (( EUID != 0 )); then
        die "Công cụ '$OPS_TOOL' cần quyền root. Hãy chạy lại bằng sudo." 2
    fi
}

# require_cmd cmd... — dừng sớm nếu thiếu lệnh cần thiết.
require_cmd() {
    local c missing=()
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    if (( ${#missing[@]} > 0 )); then
        die "Thiếu lệnh: ${missing[*]}" 2
    fi
}

# acquire_lock name — chỉ cho một tiến trình cùng tên chạy tại một thời điểm.
#   Ví dụ: timer backup lúc 2h sáng trùng với lúc ai đó backup tay.
#   FD 9 giữ khóa đến khi script thoát (kernel tự nhả khóa).
acquire_lock() {
    local name="$1"
    local lock_dir="/run/lock"
    [[ -w "$lock_dir" ]] || lock_dir="$STATE_DIR"
    exec 9>"$lock_dir/ops-$name.lock"
    if ! flock -n 9; then
        die "Đã có một tiến trình '$name' khác đang chạy (khóa $lock_dir/ops-$name.lock)." 3
    fi
}

# make_tmp_dir [base] — tạo thư mục tạm, tự xóa khi script thoát.
#   Lưu ý: gọi trực tiếp (không qua $(...)) vì subshell sẽ không ghi được vào
#   mảng OPS_TMP_PATHS. Kết quả trả về trong biến OPS_TMP.
make_tmp_dir() {
    local base="${1:-${TMPDIR:-/tmp}}"
    OPS_TMP="$(mktemp -d "$base/.ops-$OPS_TOOL.XXXXXX")"
    OPS_TMP_PATHS+=("$OPS_TMP")
}

# add_exit_hook tên_hàm — đăng ký hàm chạy khi script thoát (kể cả khi lỗi).
add_exit_hook() {
    OPS_EXIT_HOOKS+=("$1")
}

# confirm "câu hỏi" — hỏi y/N; trả về 0 nếu người dùng gõ y/yes.
confirm() {
    local ans
    read -r -p "$1 [y/N] " ans || return 1
    [[ "$ans" =~ ^([yY]|[yY][eE][sS])$ ]]
}

# human_size bytes — đổi số byte sang dạng dễ đọc.
human_size() {
    numfmt --to=iec --suffix=B "$1" 2>/dev/null || printf '%sB' "$1"
}

# ---------------------------------------------------------------------------
# Cảnh báo
# ---------------------------------------------------------------------------

# _deliver_mail subject body — gửi email qua msmtp, nếu không có thì dùng `mail`.
#   Bọc trong `timeout`: nếu mạng tới máy chủ mail bị treo (vd: IPv6 hỏng),
#   script không được treo theo — health-check chạy mỗi 5 phút phải luôn kết thúc.
_deliver_mail() {
    local subject="$1" body="$2"
    local to="${ALERT_EMAIL_TO:-}"
    local from="${ALERT_EMAIL_FROM:-ops-toolkit@$(hostname -s)}"

    if [[ -z "$to" ]]; then
        warn "Chưa cấu hình ALERT_EMAIL_TO — bỏ qua gửi email."
        return 1
    fi

    if command -v msmtp >/dev/null 2>&1; then
        # Tiêu đề có tiếng Việt → mã hóa theo RFC 2047 (=?UTF-8?B?...?=)
        # để mọi trình đọc mail hiển thị đúng dấu.
        local enc_subject
        enc_subject="=?UTF-8?B?$(printf '%s' "$subject" | base64 -w0)?="
        # msmtp -t: đọc người nhận từ header "To:".
        printf 'From: %s\nTo: %s\nSubject: %s\nMIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n%s\n' \
            "$from" "$to" "$enc_subject" "$body" | timeout "${ALERT_SEND_TIMEOUT:-30}" msmtp -t
    elif command -v mail >/dev/null 2>&1; then
        printf '%s\n' "$body" | timeout "${ALERT_SEND_TIMEOUT:-30}" mail -s "$subject" "$to"
    else
        warn "Không có msmtp hoặc mail — không gửi được email."
        return 1
    fi
}

# send_alert key subject body
#   key   : định danh loại cảnh báo, dùng để tính cooldown
#   Cùng một key chỉ gửi email tối đa 1 lần mỗi ALERT_COOLDOWN giây.
#   Cảnh báo luôn được ghi vào log/journald dù có gửi email hay không.
send_alert() {
    local key="$1" subject="$2" body="$3"
    local cooldown="${ALERT_COOLDOWN:-1800}"
    local stamp_file="$STATE_DIR/alert-${key//[^A-Za-z0-9_.-]/_}.last"
    local now last=0

    log ALERT "$subject"

    now="$(date +%s)"
    if [[ -r "$stamp_file" ]]; then
        last="$(<"$stamp_file")"
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
    fi
    if (( now - last < cooldown )); then
        info "Cảnh báo '$key' đã gửi $(( now - last ))s trước (cooldown ${cooldown}s) — không gửi lại."
        return 0
    fi

    if (( OPS_ALERT_DRY_RUN == 1 )); then
        info "[dry-run] Email lẽ ra được gửi tới ${ALERT_EMAIL_TO:-<chưa cấu hình>}: $subject"
        return 0
    fi

    if _deliver_mail "$subject" "$body"; then
        printf '%s\n' "$now" >"$stamp_file" 2>/dev/null || true
        info "Đã gửi email cảnh báo tới $ALERT_EMAIL_TO."
    else
        error "Gửi email cảnh báo thất bại (cảnh báo vẫn có trong log/journald)."
    fi
    return 0
}

# clear_alert key — xóa trạng thái cooldown khi sự cố đã hết,
#   để lần lỗi tiếp theo được báo ngay lập tức.
clear_alert() {
    local key="$1"
    rm -f -- "$STATE_DIR/alert-${key//[^A-Za-z0-9_.-]/_}.last"
}
