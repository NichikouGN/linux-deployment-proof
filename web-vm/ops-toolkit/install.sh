#!/usr/bin/env bash
# =============================================================================
# install.sh — Cài bộ công cụ vào /opt/ops-toolkit trên web-vm
#
#   - chép mã vào /opt/ops-toolkit (root:root, 755) — chạy lại để cập nhật
#   - cài cấu hình vào /etc/ops-toolkit/ops.conf (KHÔNG ghi đè nếu đã có)
#   - tạo thư mục log/state/backup
#   - tạo khóa SSH riêng cho việc sao lưu (nếu chưa có)
#   - cài systemd timer: backup 02:00, health-check 5 phút, xoay log hằng tuần
#   - tạo lệnh tắt /usr/local/bin/ops
# =============================================================================
set -euo pipefail

SRC="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
DEST=/opt/ops-toolkit
ETC=/etc/ops-toolkit

usage() {
    cat <<EOF
Cách dùng: sudo $(basename "$0") [-n] [-h|--help]

Cài (hoặc cập nhật) bộ công cụ vận hành vào $DEST.

  -n   Không enable systemd timer (chỉ chép file)
  -h   Hiện trợ giúp này
EOF
}

log() { printf '%s [install] %s\n' "$(date '+%F %T')" "$*" >&2; }
trap 'log "LỖI (mã $?) tại dòng $LINENO: $BASH_COMMAND"' ERR

ENABLE_TIMERS=1
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts ":nh" opt; do
    case "$opt" in
        n) ENABLE_TIMERS=0 ;;
        h) usage; exit 0 ;;
        \?) echo "Tùy chọn không hợp lệ: -$OPTARG" >&2; usage >&2; exit 2 ;;
    esac
done

(( EUID == 0 )) || { echo "Cần chạy bằng sudo." >&2; exit 2; }

# Lệnh cần có (trên CentOS Stream 9): msmtp nằm trong EPEL.
missing=()
for c in rsync tar gzip sha256sum flock curl ss mysqldump mysql msmtp; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
done
if (( ${#missing[@]} > 0 )); then
    log "CẢNH BÁO: chưa có lệnh: ${missing[*]}"
    log "  Gợi ý: sudo dnf install -y epel-release && sudo dnf install -y rsync msmtp"
fi

log "Chép mã vào $DEST"
mkdir -p "$DEST"
rsync -a --delete --exclude '.git' "$SRC/" "$DEST/"
chown -R root:root "$DEST"
chmod -R u=rwX,go=rX "$DEST"
chmod 0755 "$DEST/ops.sh" "$DEST/install.sh" "$DEST"/bin/*.sh

log "Cấu hình tại $ETC"
mkdir -p "$ETC"
chmod 0700 "$ETC"
if [[ -f "$ETC/ops.conf" ]]; then
    log "  $ETC/ops.conf đã có — giữ nguyên (so sánh với bản mẫu: diff $ETC/ops.conf $DEST/conf/ops.conf)"
else
    install -m 0600 "$DEST/conf/ops.conf" "$ETC/ops.conf"
    log "  Đã tạo $ETC/ops.conf — HÃY SỬA email, đường dẫn trước khi dùng."
fi

# shellcheck source=conf/ops.conf
source "$ETC/ops.conf"
mkdir -p "$LOG_DIR" "$STATE_DIR" "$BACKUP_DIR"
chmod 0750 "$LOG_DIR"
chmod 0700 "$STATE_DIR" "$BACKUP_DIR"

for f in "$DB_BACKUP_CNF" "$DB_RESTORE_CNF"; do
    if [[ ! -f "$f" ]]; then
        log "  Thiếu $f — xem mẫu trong $DEST/examples/, tạo xong nhớ: chmod 600 $f"
    fi
done

if [[ ! -f "$REMOTE_SSH_KEY" ]]; then
    log "Tạo khóa SSH cho sao lưu: $REMOTE_SSH_KEY"
    mkdir -p "$(dirname "$REMOTE_SSH_KEY")"
    chmod 0700 "$(dirname "$REMOTE_SSH_KEY")"
    ssh-keygen -q -t ed25519 -N '' -C "ops-backup@$(hostname -s)" -f "$REMOTE_SSH_KEY"
    log "  Gắn khóa này lên backup-vm (nhập mật khẩu $REMOTE_USER một lần):"
    log "    sudo ssh-copy-id -i $REMOTE_SSH_KEY.pub -p ${REMOTE_PORT:-22} $REMOTE_USER@$REMOTE_HOST"
    log "  (lệnh này cũng lưu khóa máy backup-vm vào known_hosts của root — backup.sh cần điều đó)"
fi

log "Cài systemd unit"
install -m 0644 "$DEST"/systemd/ops-*.service "$DEST"/systemd/ops-*.timer /etc/systemd/system/
systemctl daemon-reload
if (( ENABLE_TIMERS == 1 )); then
    timers=(ops-healthcheck.timer ops-logrotate.timer)
    if [[ -n "${EXT_BACKUP_CMD:-}" ]]; then
        # Sao lưu đã do script của nhóm + cron đảm nhận → không chạy trùng.
        systemctl disable --now ops-backup.timer 2>/dev/null || true
        log "Không bật ops-backup.timer: sao lưu do $EXT_BACKUP_CMD (cron) đảm nhận."
    else
        timers+=(ops-backup.timer)
    fi
    systemctl enable --now "${timers[@]}"
    log "Đã bật timer:"
    systemctl --no-pager list-timers 'ops-*' >&2 || true
fi

ln -sfn "$DEST/ops.sh" /usr/local/bin/ops
log "Xong. Chạy menu bằng lệnh: ops   (tự xin sudo; KHÔNG gõ \"sudo ops\" — sudo trên CentOS không tìm thấy /usr/local/bin)"
