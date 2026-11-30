#!/usr/bin/env bash
# =============================================================================
# restore.sh — Khôi phục CSDL và/hoặc nội dung web từ bản sao lưu do
#              backup.sh tạo ra
#
# Quy trình:
#   1. Chọn bản sao lưu (tên file, đường dẫn, hoặc "latest"); với -R thì lấy
#      từ backup-vm về (dùng khi web-vm mất dữ liệu sao lưu cục bộ)
#   2. Kiểm tra checksum ngoài (.sha256) và trong (SHA256SUMS) — file hỏng thì dừng
#   3. Lưu một bản "pre-restore" của dữ liệu hiện tại (lỡ khôi phục nhầm vẫn quay lại được)
#   4. Dừng ứng dụng để không có ghi mới trong lúc khôi phục
#   5. CSDL: DROP DATABASE rồi nạp lại dump → trạng thái đúng như lúc sao lưu
#      Nội dung web: đồng bộ (rsync --delete) về đúng bản sao lưu, gắn lại nhãn SELinux
#   6. So sánh số dòng từng bảng với lúc sao lưu → chứng minh toàn vẹn
#   7. Khởi động lại ứng dụng (luôn chạy, kể cả khi khôi phục lỗi — exit hook)
# =============================================================================
set -euo pipefail

# shellcheck source=../lib/common.sh
source "$(dirname "$(readlink -f "$0")")/../lib/common.sh"

usage() {
    cat <<EOF
Cách dùng: $(basename "$0") [-c FILE] -l [-R]
           $(basename "$0") [-c FILE] -f BẢN_SAO_LƯU|latest [-p db|web|all] [-R] [-y]

Khôi phục từ bản sao lưu do backup.sh tạo ra.

  -l        Liệt kê các bản sao lưu (kèm -R: liệt kê bên backup-vm)
  -f FILE   Bản sao lưu cần khôi phục: tên file, đường dẫn đầy đủ, hoặc "latest"
  -p PHẦN   Phần cần khôi phục: db, web hoặc all (mặc định: all)
  -R        Lấy bản sao lưu từ backup-vm (khi bản cục bộ không còn)
  -y        Không hỏi xác nhận (cẩn thận!)
  -c FILE   Dùng file cấu hình khác (mặc định: $OPS_CONF)
  -h        Hiện trợ giúp này

Ví dụ:
  sudo $(basename "$0") -l
  sudo $(basename "$0") -f latest -p db
  sudo $(basename "$0") -R -f happy-recipe_web-vm_20261125-020000.tar.gz
EOF
}

MODE=""
TARGET=""
PART="all"
FROM_REMOTE=0
ASSUME_YES=0
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts ":c:lf:p:Ryh" opt; do
    case "$opt" in
        c) OPS_CONF="$OPTARG" ;;
        l) MODE="list" ;;
        f) MODE="restore"; TARGET="$OPTARG" ;;
        p) PART="$OPTARG" ;;
        R) FROM_REMOTE=1 ;;
        y) ASSUME_YES=1 ;;
        h) usage; exit 0 ;;
        :) echo "Thiếu giá trị cho -$OPTARG" >&2; usage >&2; exit 2 ;;
        \?) echo "Tùy chọn không hợp lệ: -$OPTARG" >&2; usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

if [[ -z "$MODE" ]]; then
    echo "Cần -l (liệt kê) hoặc -f (khôi phục)." >&2
    usage >&2
    exit 2
fi
case "$PART" in
    db|web|all) ;;
    *) echo "Giá trị -p không hợp lệ: $PART (chỉ db, web, all)" >&2; exit 2 ;;
esac

load_config
setup_traps
require_root
require_cmd mysql mysqldump tar gzip sha256sum rsync ssh

SSH_OPTS=(-p "${REMOTE_PORT:-22}" -i "$REMOTE_SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10)
REMOTE="$REMOTE_USER@$REMOTE_HOST"
PATTERN="${BACKUP_PREFIX}_*.tar.gz"

# ----- Liệt kê ---------------------------------------------------------------
list_local() {
    local f found=0
    printf '%-50s %10s  %s\n' "BẢN SAO LƯU" "KÍCH THƯỚC" "THỜI GIAN"
    while IFS= read -r f; do
        found=1
        printf '%-50s %10s  %s\n' "$(basename "$f")" \
            "$(human_size "$(stat -c %s "$f")")" "$(date -d "@$(stat -c %Y "$f")" '+%F %T')"
    done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name "$PATTERN" -printf '%T@ %p\n' 2>/dev/null \
             | sort -rn | cut -d' ' -f2-)
    (( found == 1 )) || echo "(không có bản sao lưu nào trong $BACKUP_DIR)"
}

list_remote() {
    echo "Các bản sao lưu trên $REMOTE:$REMOTE_DIR"
    # shellcheck disable=SC2029
    ssh "${SSH_OPTS[@]}" "$REMOTE" "cd '$REMOTE_DIR' && ls -lht $PATTERN 2>/dev/null || echo '(trống)'"
}

if [[ "$MODE" == "list" ]]; then
    if (( FROM_REMOTE == 1 )); then list_remote; else list_local; fi
    exit 0
fi

# ----- 1. Xác định file sao lưu ----------------------------------------------
acquire_lock backup     # dùng chung khóa với backup.sh: không khôi phục khi đang sao lưu
mkdir -p "$BACKUP_DIR"

if [[ "$TARGET" == "latest" ]]; then
    if (( FROM_REMOTE == 1 )); then
        # shellcheck disable=SC2029
        TARGET="$(ssh "${SSH_OPTS[@]}" "$REMOTE" "cd '$REMOTE_DIR' && ls -1t $PATTERN | head -n1")"
    else
        TARGET="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name "$PATTERN" -printf '%T@ %p\n' \
                  | sort -rn | head -n1 | cut -d' ' -f2-)"
    fi
    [[ -n "$TARGET" ]] || die "Không tìm thấy bản sao lưu nào." 4
fi

NAME="$(basename "$TARGET")"
[[ "$NAME" == "${BACKUP_PREFIX}"_*.tar.gz ]] || die "Không phải bản sao lưu của bộ công cụ: $NAME" 2

if (( FROM_REMOTE == 1 )); then
    info "Tải $NAME từ $REMOTE:$REMOTE_DIR ..."
    rsync -a -e "ssh ${SSH_OPTS[*]}" \
        "$REMOTE:$REMOTE_DIR/$NAME" "$REMOTE:$REMOTE_DIR/$NAME.sha256" "$BACKUP_DIR/"
fi

if [[ "$TARGET" == */* && -f "$TARGET" ]]; then
    ARCHIVE="$(readlink -f "$TARGET")"
else
    ARCHIVE="$BACKUP_DIR/$NAME"
fi
[[ -f "$ARCHIVE" ]] || die "Không tìm thấy $ARCHIVE (thử thêm -R để lấy từ backup-vm)." 4

# ----- 2. Kiểm tra toàn vẹn ---------------------------------------------------
if [[ -f "$ARCHIVE.sha256" ]]; then
    ( cd "$(dirname "$ARCHIVE")" && sha256sum -c --quiet "$NAME.sha256" ) \
        || die "Checksum của $NAME KHÔNG khớp — file đã hỏng, dừng khôi phục." 5
    info "Checksum file sao lưu: khớp."
else
    warn "Không có $NAME.sha256 — bỏ qua kiểm tra checksum ngoài."
fi

make_tmp_dir "$BACKUP_DIR"
tar -C "$OPS_TMP" -xzf "$ARCHIVE"
SRC="$OPS_TMP/${NAME%.tar.gz}"
[[ -f "$SRC/MANIFEST" ]] || die "Bản sao lưu thiếu MANIFEST — không phải do backup.sh tạo?" 5
( cd "$SRC" && sha256sum -c --quiet SHA256SUMS ) || die "Checksum các thành phần bên trong KHÔNG khớp." 5
info "Checksum các thành phần bên trong: khớp."

# Đọc MANIFEST (dạng key=value) — không source để tránh chạy mã lạ.
manifest_get() { sed -n "s/^$1=//p" "$SRC/MANIFEST"; }
B_DB="$(manifest_get db_name)"
B_CREATED="$(manifest_get created)"
B_HOST="$(manifest_get host)"

echo
echo "  Bản sao lưu : $NAME"
echo "  Tạo lúc     : $B_CREATED trên $B_HOST"
echo "  CSDL        : $B_DB"
echo "  Khôi phục   : $PART"
echo
if (( ASSUME_YES == 0 )); then
    confirm "Dữ liệu HIỆN TẠI sẽ bị thay thế. Tiếp tục?" || die "Người dùng hủy." 1
fi

TS="$(date +%Y%m%d-%H%M%S)"
PRE_DIR="$BACKUP_DIR/pre-restore"
mkdir -p "$PRE_DIR"

# ----- 4. Dừng ứng dụng, và LUÔN khởi động lại khi thoát ---------------------
APP_WAS_ACTIVE=0
restart_app() {
    if (( APP_WAS_ACTIVE == 1 )); then
        info "Khởi động lại $APP_SERVICE..."
        systemctl start "$APP_SERVICE"
    fi
}
if [[ -n "${APP_SERVICE:-}" ]] && systemctl is-active --quiet "$APP_SERVICE"; then
    APP_WAS_ACTIVE=1
    add_exit_hook restart_app
    info "Dừng $APP_SERVICE trong lúc khôi phục..."
    systemctl stop "$APP_SERVICE"
fi

# ----- 5a. Khôi phục CSDL ----------------------------------------------------
restore_db() {
    [[ -f "$SRC/db.sql.gz" ]] || die "Bản sao lưu không có db.sql.gz" 5
    [[ -r "$DB_RESTORE_CNF" ]] || die "Không đọc được $DB_RESTORE_CNF" 2
    local cnf="$DB_RESTORE_CNF"

    # Bản pre-restore: nếu CSDL hiện tại còn tồn tại thì dump lại trước khi ghi đè.
    if mysql --defaults-extra-file="$cnf" -N -B -e "USE \`$B_DB\`" 2>/dev/null; then
        info "Lưu bản pre-restore của CSDL hiện tại..."
        mysqldump --defaults-extra-file="$cnf" --single-transaction --routines --triggers \
            --events --no-tablespaces --databases "$B_DB" | gzip -c >"$PRE_DIR/db_$TS.sql.gz"
        info "Pre-restore: $PRE_DIR/db_$TS.sql.gz"
    else
        warn "CSDL '$B_DB' hiện không tồn tại — bỏ qua bản pre-restore."
    fi

    # DROP rồi nạp lại: bảng thừa (tạo sau lúc sao lưu) cũng bị loại bỏ.
    info "Xóa và nạp lại CSDL '$B_DB' từ bản sao lưu..."
    mysql --defaults-extra-file="$cnf" -e "DROP DATABASE IF EXISTS \`$B_DB\`"
    gunzip -c "$SRC/db.sql.gz" | mysql --defaults-extra-file="$cnf"
    info "Đã nạp lại CSDL."

    # ----- 6. Kiểm tra toàn vẹn: số dòng từng bảng ---------------------------
    if [[ -f "$SRC/rowcounts.tsv" ]]; then
        local t expected actual bad=0
        printf '  %-30s %10s %10s\n' "BẢNG" "LÚC BACKUP" "SAU RESTORE"
        while IFS=$'\t' read -r t expected; do
            actual="$(mysql --defaults-extra-file="$cnf" -N -B -e "SELECT COUNT(*) FROM \`$B_DB\`.\`$t\`")"
            if [[ "$actual" == "$expected" ]]; then
                printf '  %-30s %10s %10s  OK\n' "$t" "$expected" "$actual"
            else
                printf '  %-30s %10s %10s  KHÁC!\n' "$t" "$expected" "$actual"
                bad=$((bad + 1))
            fi
        done <"$SRC/rowcounts.tsv"
        (( bad == 0 )) || die "$bad bảng có số dòng khác lúc sao lưu!" 6
        info "Toàn vẹn CSDL: số dòng mọi bảng khớp với lúc sao lưu."
    fi
}

# ----- 5b. Khôi phục nội dung web --------------------------------------------
restore_web() {
    [[ -f "$SRC/web.tar.gz" ]] || { warn "Bản sao lưu không có web.tar.gz — bỏ qua."; return 0; }
    local p
    read -r -a paths <<<"$(manifest_get web_paths)"

    # Bản pre-restore của nội dung web hiện tại.
    local existing=()
    for p in "${paths[@]}"; do [[ -e "$p" ]] && existing+=("${p#/}"); done
    if (( ${#existing[@]} > 0 )); then
        tar -C / -czf "$PRE_DIR/web_$TS.tar.gz" "${existing[@]}"
        info "Pre-restore: $PRE_DIR/web_$TS.tar.gz"
    fi

    mkdir -p "$OPS_TMP/web"
    tar -C "$OPS_TMP/web" -xzf "$SRC/web.tar.gz"
    for p in "${paths[@]}"; do
        info "Đồng bộ $p ..."
        mkdir -p "$p"
        # --delete: file tạo sau lúc sao lưu cũng bị gỡ → khớp đúng bản sao lưu.
        rsync -a --delete "$OPS_TMP/web${p}/" "$p/"
        # CentOS bật SELinux: file giải nén từ /backup mang nhãn sai, nginx sẽ
        # bị từ chối đọc (403). restorecon gắn lại nhãn đúng theo chính sách.
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -R "$p"
        fi
    done
    info "Đã khôi phục nội dung web."
}

case "$PART" in
    db)  restore_db ;;
    web) restore_web ;;
    all) restore_db; restore_web ;;
esac

info "Khôi phục từ $NAME hoàn tất."
