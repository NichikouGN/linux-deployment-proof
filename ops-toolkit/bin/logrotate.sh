#!/usr/bin/env bash
# =============================================================================
# logrotate.sh — Xoay vòng một file log: nén, giữ N thế hệ, xóa thế hệ cũ hơn
#
#   app.log      → app.log.1.gz → app.log.2.gz → ... → app.log.N.gz → (xóa)
#
# Hai chế độ:
#   copytruncate (mặc định): chép nội dung sang .1 rồi cắt file gốc về 0 byte.
#       + Tiến trình đang ghi log KHÔNG cần biết gì (vẫn giữ file descriptor cũ).
#       - Có thể mất vài dòng ghi vào đúng khoảnh khắc giữa lúc chép và lúc cắt.
#   move: đổi tên file gốc thành .1 rồi tạo file rỗng mới cùng chủ/quyền.
#       + Không mất dòng nào.
#       - Tiến trình đang ghi vẫn ghi vào file cũ (.1) cho tới khi được báo mở
#         lại file (vd: nginx -s reopen) → dùng -x để chạy lệnh đó.
# =============================================================================
set -euo pipefail

# shellcheck source=../lib/common.sh
source "$(dirname "$(readlink -f "$0")")/../lib/common.sh"

usage() {
    cat <<EOF
Cách dùng: $(basename "$0") -f FILE_LOG [-k N] [-m copytruncate|move] [-s KÍCH_THƯỚC] [-x LỆNH]

Xoay vòng và nén một file log, giữ N thế hệ, xóa các thế hệ cũ hơn.

  -f FILE   File log cần xoay vòng (bắt buộc)
  -k N      Số thế hệ giữ lại (mặc định: LOGROTATE_KEEP trong cấu hình)
  -m CHẾ_ĐỘ copytruncate (mặc định) hoặc move
  -s SIZE   Chỉ xoay khi file lớn hơn SIZE (vd: 100K, 10M); mặc định: luôn xoay
  -x LỆNH   Lệnh chạy sau khi xoay (vd: "nginx -s reopen") — hữu ích với -m move
  -c FILE   Dùng file cấu hình khác (mặc định: $OPS_CONF)
  -h        Hiện trợ giúp này

Ví dụ:
  sudo $(basename "$0") -f /var/log/ops-toolkit/ops.log -k 5
  sudo $(basename "$0") -f /var/log/nginx/access.log -m move -x "nginx -s reopen" -k 7
EOF
}

LOGFILE=""
KEEP=""
MODE="copytruncate"
MIN_SIZE=""
POST_CMD=""
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts ":f:k:m:s:x:c:h" opt; do
    case "$opt" in
        f) LOGFILE="$OPTARG" ;;
        k) KEEP="$OPTARG" ;;
        m) MODE="$OPTARG" ;;
        s) MIN_SIZE="$OPTARG" ;;
        x) POST_CMD="$OPTARG" ;;
        c) OPS_CONF="$OPTARG" ;;
        h) usage; exit 0 ;;
        :) echo "Thiếu giá trị cho -$OPTARG" >&2; usage >&2; exit 2 ;;
        \?) echo "Tùy chọn không hợp lệ: -$OPTARG" >&2; usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

[[ -n "$LOGFILE" ]] || { echo "Thiếu -f FILE_LOG." >&2; usage >&2; exit 2; }
case "$MODE" in
    copytruncate|move) ;;
    *) echo "Chế độ không hợp lệ: $MODE" >&2; exit 2 ;;
esac

load_config
setup_traps
require_cmd gzip numfmt

KEEP="${KEEP:-${LOGROTATE_KEEP:-5}}"
[[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || die "Số thế hệ không hợp lệ: $KEEP (cần số nguyên ≥ 1)" 2
[[ -f "$LOGFILE" && ! -L "$LOGFILE" ]] || die "Không phải file thường: $LOGFILE" 2
[[ -w "$LOGFILE" && -w "$(dirname "$LOGFILE")" ]] || die "Không có quyền ghi $LOGFILE (thử sudo)." 2

acquire_lock "logrotate-$(basename "$LOGFILE")"

size="$(stat -c %s "$LOGFILE")"
if [[ -n "$MIN_SIZE" ]]; then
    min_bytes="$(numfmt --from=iec "$MIN_SIZE")" || die "Kích thước không hợp lệ: $MIN_SIZE" 2
    if (( size < min_bytes )); then
        info "$LOGFILE ($(human_size "$size")) nhỏ hơn $MIN_SIZE — chưa cần xoay."
        exit 0
    fi
fi

info "Xoay vòng $LOGFILE ($(human_size "$size")), chế độ $MODE, giữ $KEEP thế hệ."

# 1. Xóa các thế hệ ≥ KEEP (gồm cả thế hệ thừa nếu trước đây KEEP lớn hơn).
#    Thế hệ KEEP sẽ bị đẩy thành KEEP+1 → vượt giới hạn → xóa trước khi dời.
for old in "$LOGFILE".*.gz; do
    [[ -e "$old" ]] || continue
    n="${old#"$LOGFILE".}"; n="${n%.gz}"
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    if (( n >= KEEP )); then
        rm -f -- "$old"
        info "Xóa thế hệ cũ: $(basename "$old")"
    fi
done

# 2. Dời các thế hệ: .(KEEP-1).gz → .KEEP.gz, ..., .1.gz → .2.gz (từ cao xuống thấp
#    để không ghi đè lên nhau).
for (( i = KEEP - 1; i >= 1; i-- )); do
    if [[ -e "$LOGFILE.$i.gz" ]]; then
        mv -f -- "$LOGFILE.$i.gz" "$LOGFILE.$((i + 1)).gz"
    fi
done

# 3. Tạo thế hệ .1 từ file hiện tại.
if [[ "$MODE" == "copytruncate" ]]; then
    cp -p -- "$LOGFILE" "$LOGFILE.1"     # -p: giữ chủ sở hữu, quyền, thời gian
    : >"$LOGFILE"                        # cắt về 0 byte, inode giữ nguyên
else
    mv -- "$LOGFILE" "$LOGFILE.1"
    touch -- "$LOGFILE"
    chown --reference="$LOGFILE.1" -- "$LOGFILE"
    chmod --reference="$LOGFILE.1" -- "$LOGFILE"
    if command -v restorecon >/dev/null 2>&1; then restorecon -- "$LOGFILE" || true; fi
fi

# 4. Chạy lệnh sau xoay (vd: báo dịch vụ mở lại file log).
if [[ -n "$POST_CMD" ]]; then
    info "Chạy lệnh sau xoay: $POST_CMD"
    bash -c "$POST_CMD"
fi

# 5. Nén thế hệ .1 (nén SAU lệnh -x: với chế độ move, dịch vụ đã thôi ghi vào .1).
gzip -f -- "$LOGFILE.1"

info "Hoàn tất. Các thế hệ hiện có:"
for (( i = 1; i <= KEEP; i++ )); do
    if [[ -e "$LOGFILE.$i.gz" ]]; then
        info "  $(basename "$LOGFILE").$i.gz  $(human_size "$(stat -c %s "$LOGFILE.$i.gz")")"
    fi
done
