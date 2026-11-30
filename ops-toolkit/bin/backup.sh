#!/usr/bin/env bash
# =============================================================================
# backup.sh — Sao lưu CSDL + nội dung web, nén, gắn nhãn thời gian,
#             áp dụng chính sách lưu giữ và rsync sang backup-vm
#
# Quy trình:
#   1. Khóa (flock) để không chạy chồng; kiểm tra đĩa còn đủ chỗ
#   2. mysqldump CSDL (tài khoản CHỈ ĐỌC) → db.sql.gz
#      + đếm số dòng mỗi bảng → rowcounts.tsv (để restore tự kiểm tra toàn vẹn)
#   3. tar nội dung web → web.tar.gz
#   4. Ghi MANIFEST + SHA256SUMS, đóng gói thành 1 file
#        <prefix>_<host>_<YYYYmmdd-HHMMSS>.tar.gz  (+ file .sha256 đi kèm)
#      Ghi vào file .partial rồi mới đổi tên → không bao giờ có file dở dang
#   5. Kiểm tra lại file vừa tạo (gzip -t, tar -t)
#   6. Retention: xóa bản cũ hơn N ngày, nhưng LUÔN giữ bản mới nhất
#   7. rsync sang backup-vm, rồi áp retention bên đó
#
# Lỗi ở bất kỳ bước nào → script dừng (set -e), ghi log, gửi email cảnh báo.
# Lên lịch bằng systemd timer: ops-backup.timer (02:00 hằng ngày).
# =============================================================================
set -euo pipefail

# shellcheck source=../lib/common.sh
source "$(dirname "$(readlink -f "$0")")/../lib/common.sh"

usage() {
    cat <<EOF
Cách dùng: $(basename "$0") [-c FILE] [-r NGÀY] [-L] [-n] [-h|--help]

Sao lưu CSDL và nội dung web, nén, gắn nhãn thời gian,
xóa bản cũ theo chính sách lưu giữ, rồi đồng bộ sang backup-vm.

  -c FILE   Dùng file cấu hình khác (mặc định: $OPS_CONF)
  -r NGÀY   Ghi đè số ngày lưu giữ (mặc định: BACKUP_RETENTION_DAYS trong cấu hình)
  -L        Chỉ sao lưu cục bộ, KHÔNG rsync sang backup-vm
  -n        Dry-run cảnh báo: lỗi chỉ ghi log, không gửi email
  -h        Hiện trợ giúp này

Ví dụ:
  sudo $(basename "$0")            # sao lưu đầy đủ như timer lúc 2h sáng
  sudo $(basename "$0") -L         # thử sao lưu cục bộ
EOF
}

RETENTION_OVERRIDE=""
LOCAL_ONLY=0
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts ":c:r:Lnh" opt; do
    case "$opt" in
        c) OPS_CONF="$OPTARG" ;;
        r) RETENTION_OVERRIDE="$OPTARG" ;;
        L) LOCAL_ONLY=1 ;;
        n) OPS_ALERT_DRY_RUN=1 ;;
        h) usage; exit 0 ;;
        :) echo "Thiếu giá trị cho -$OPTARG" >&2; usage >&2; exit 2 ;;
        \?) echo "Tùy chọn không hợp lệ: -$OPTARG" >&2; usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

load_config
setup_traps
OPS_ALERT_ON_FAILURE=1          # backup thất bại lúc 2h sáng → phải có người biết
require_root
require_cmd mysqldump mysql tar gzip sha256sum rsync ssh df find

RETENTION_DAYS="${RETENTION_OVERRIDE:-$BACKUP_RETENTION_DAYS}"
[[ "$RETENTION_DAYS" =~ ^[1-9][0-9]*$ ]] || die "Số ngày lưu giữ không hợp lệ: $RETENTION_DAYS" 2
[[ -r "$DB_BACKUP_CNF" ]] || die "Không đọc được file thông tin đăng nhập CSDL: $DB_BACKUP_CNF" 2

acquire_lock backup
umask 077      # file sao lưu chứa dữ liệu người dùng → chỉ root đọc được

HOST="$(hostname -s)"
TS="$(date +%Y%m%d-%H%M%S)"
NAME="${BACKUP_PREFIX}_${HOST}_${TS}"
ARCHIVE="$BACKUP_DIR/$NAME.tar.gz"

info "Bắt đầu sao lưu → $ARCHIVE"
mkdir -p "$BACKUP_DIR"

# ----- 1. Kiểm tra dung lượng trống ----------------------------------------
# Trả lời câu hỏi "2h sáng đĩa đầy thì sao?": phát hiện TRƯỚC khi ghi,
# dừng với thông báo rõ ràng và gửi email, thay vì ghi ra một file hỏng.
free_mb="$(df -Pm "$BACKUP_DIR" | awk 'NR==2 { print $4 }')"
if (( free_mb < BACKUP_MIN_FREE_MB )); then
    die "Đĩa chứa $BACKUP_DIR chỉ còn ${free_mb}MB trống (< ${BACKUP_MIN_FREE_MB}MB) — hủy sao lưu." 4
fi
info "Dung lượng trống trên đĩa sao lưu: ${free_mb}MB"

# Thư mục làm việc nằm cùng phân vùng với BACKUP_DIR (mv cuối cùng là nguyên tử).
make_tmp_dir "$BACKUP_DIR"
WORK="$OPS_TMP/$NAME"
mkdir -p "$WORK"

# ----- 2. Dump CSDL ----------------------------------------------------------
# --single-transaction: ảnh chụp nhất quán của bảng InnoDB mà không khóa ứng dụng
# --databases: dump có kèm CREATE DATABASE/USE → khôi phục được cả khi DB bị DROP
# pipefail: nếu mysqldump lỗi giữa chừng, cả pipeline lỗi (không bị gzip che mất)
info "Dump CSDL '$DB_NAME'..."
mysqldump --defaults-extra-file="$DB_BACKUP_CNF" \
    --single-transaction --quick --routines --triggers --events \
    --no-tablespaces --databases "$DB_NAME" \
    | gzip -c >"$WORK/db.sql.gz"
info "Dump xong: $(human_size "$(stat -c %s "$WORK/db.sql.gz")")"

# Số dòng từng bảng tại thời điểm sao lưu — restore.sh so sánh lại để chứng minh toàn vẹn.
info "Đếm số dòng từng bảng..."
# Gán vào biến trước (không dùng < <(...)): lỗi trong process substitution
# KHÔNG kích hoạt set -e, còn lỗi trong $(...) gán biến thì có.
table_list="$(mysql --defaults-extra-file="$DB_BACKUP_CNF" -N -B -e \
    "SELECT table_name FROM information_schema.tables
     WHERE table_schema='$DB_NAME' AND table_type='BASE TABLE' ORDER BY table_name")"
tables=()
[[ -n "$table_list" ]] && mapfile -t tables <<<"$table_list"
: >"$WORK/rowcounts.tsv"
for t in "${tables[@]}"; do
    n="$(mysql --defaults-extra-file="$DB_BACKUP_CNF" -N -B -e "SELECT COUNT(*) FROM \`$DB_NAME\`.\`$t\`")"
    printf '%s\t%s\n' "$t" "$n" >>"$WORK/rowcounts.tsv"
done
info "Đã ghi số dòng của ${#tables[@]} bảng."

# ----- 3. Nội dung web -------------------------------------------------------
web_paths=()
for p in $WEB_CONTENT_PATHS; do
    if [[ -e "$p" ]]; then
        web_paths+=("${p#/}")      # bỏ "/" đầu: tar lưu đường dẫn tương đối với /
    else
        warn "Bỏ qua (không tồn tại): $p"
    fi
done
if (( ${#web_paths[@]} > 0 )); then
    info "Nén nội dung web: ${web_paths[*]}"
    tar -C / -czf "$WORK/web.tar.gz" "${web_paths[@]}"
else
    warn "Không có nội dung web nào để sao lưu."
fi

# ----- 4. MANIFEST + checksum, đóng gói --------------------------------------
{
    echo "name=$NAME"
    echo "host=$HOST"
    echo "created=$(date --iso-8601=seconds)"
    echo "db_name=$DB_NAME"
    echo "web_paths=${web_paths[*]/#//}"
    echo "toolkit_version=1.0"
} >"$WORK/MANIFEST"
( cd "$WORK" && sha256sum -- * >SHA256SUMS )

tar -C "$OPS_TMP" -czf "$ARCHIVE.partial" "$NAME"

# ----- 5. Kiểm tra file vừa tạo ----------------------------------------------
gzip -t "$ARCHIVE.partial"
tar -tzf "$ARCHIVE.partial" >/dev/null
mv -- "$ARCHIVE.partial" "$ARCHIVE"
( cd "$BACKUP_DIR" && sha256sum -- "$NAME.tar.gz" >"$NAME.tar.gz.sha256" )
info "Đã tạo $ARCHIVE ($(human_size "$(stat -c %s "$ARCHIVE")")) — đã kiểm tra toàn vẹn."

# ----- 6. Retention cục bộ ---------------------------------------------------
# Xóa bản cũ hơn N ngày, NHƯNG không bao giờ xóa bản mới nhất: nếu sao lưu
# ngừng chạy nhiều ngày, retention không được phép xóa sạch mọi bản sao lưu.
apply_retention() {
    local dir="$1" days="$2"
    local newest f deleted=0
    newest="$(find "$dir" -maxdepth 1 -type f -name "${BACKUP_PREFIX}_*.tar.gz" -printf '%T@ %p\n' \
              | sort -n | tail -n 1 | cut -d' ' -f2-)"
    while IFS= read -r -d '' f; do
        [[ "$f" == "$newest" ]] && continue
        rm -f -- "$f" "$f.sha256"
        info "Retention: đã xóa $(basename "$f") (cũ hơn $days ngày)"
        deleted=$((deleted + 1))
    done < <(find "$dir" -maxdepth 1 -type f -name "${BACKUP_PREFIX}_*.tar.gz" -mtime "+$((days - 1))" -print0)
    info "Retention ($days ngày) tại $dir: xóa $deleted bản."
}
# Ghi chú: find -mtime +K nghĩa là "cũ hơn (K+1)*24h", nên dùng +(N-1) để
# "cũ hơn N ngày" đúng nghĩa.
apply_retention "$BACKUP_DIR" "$RETENTION_DAYS"

# ----- 7. Đồng bộ sang backup-vm --------------------------------------------
if (( LOCAL_ONLY == 1 )) || [[ "${REMOTE_ENABLED:-0}" != 1 ]]; then
    info "Bỏ qua đồng bộ sang backup-vm (cục bộ)."
    exit 0
fi

# BatchMode=yes: không bao giờ dừng chờ nhập mật khẩu (chạy từ timer lúc 2h sáng).
# StrictHostKeyChecking=yes: từ chối nếu khóa máy đích bị đổi (chống giả mạo).
SSH_OPTS=(-p "${REMOTE_PORT:-22}" -i "$REMOTE_SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10)
REMOTE="$REMOTE_USER@$REMOTE_HOST"

info "rsync sang $REMOTE:$REMOTE_DIR ..."
# shellcheck disable=SC2029  # cố ý: $REMOTE_DIR được mở rộng phía web-vm
ssh "${SSH_OPTS[@]}" "$REMOTE" "mkdir -p '$REMOTE_DIR'"
# Chỉ đẩy file sao lưu, KHÔNG dùng --delete: nếu ai đó lỡ xóa bản trên web-vm,
# bản ở backup-vm vẫn còn. Retention phía xa được áp riêng ở bước sau.
rsync -a --partial --include="${BACKUP_PREFIX}_*.tar.gz" --include="${BACKUP_PREFIX}_*.tar.gz.sha256" \
    --exclude='*' -e "ssh ${SSH_OPTS[*]}" "$BACKUP_DIR/" "$REMOTE:$REMOTE_DIR/"

# Xác nhận checksum bên backup-vm khớp — chứng minh bản sao xa không bị hỏng.
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "$REMOTE" "cd '$REMOTE_DIR' && sha256sum -c --quiet '$NAME.tar.gz.sha256'"
info "Đã đồng bộ và xác minh checksum bên backup-vm."

# Retention phía xa: giữ lâu hơn (REMOTE_RETENTION_DAYS), cũng luôn giữ bản mới nhất.
rdays="${REMOTE_RETENTION_DAYS:-$RETENTION_DAYS}"
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "$REMOTE" \
    "cd '$REMOTE_DIR' && newest=\$(ls -1t ${BACKUP_PREFIX}_*.tar.gz | head -n1) && \
     find . -maxdepth 1 -type f -name '${BACKUP_PREFIX}_*.tar.gz' -mtime +$((rdays - 1)) ! -name \"\$newest\" \
       -print -exec rm -f {} {}.sha256 \;" \
    | while IFS= read -r f; do info "Retention backup-vm: đã xóa ${f#./}"; done
info "Sao lưu hoàn tất."
