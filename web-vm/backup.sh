#!/bin/bash
set -Eeuo pipefail

# Cau hinh co so du lieu
DB_NAME="happy_recipe"
DB_HOST="127.0.0.1"
DB_PORT="3306"

# Cau hinh noi dung web
WEB_DIR="/var/www/happyrecipe"

# Cau hinh may chu luu tru
REMOTE_USER="backupadmin"
REMOTE_HOST="192.168.56.200"
REMOTE_DIR="/srv/backup-target/web-vm"

# Tao ten file backup theo ngay gio
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
DB_BACKUP_FILE="${DB_NAME}_${TIMESTAMP}.sql.gz"
WEB_BACKUP_FILE="happyrecipe_web_${TIMESTAMP}.tar.gz"

# Tao thu muc va file tam
umask 077
TMP_DIR=$(mktemp -d)

LOCAL_DB_FILE="$TMP_DIR/$DB_BACKUP_FILE"
LOCAL_WEB_FILE="$TMP_DIR/$WEB_BACKUP_FILE"

REMOTE_DB_FILE="$REMOTE_DIR/$DB_BACKUP_FILE"
REMOTE_WEB_FILE="$REMOTE_DIR/$WEB_BACKUP_FILE"

# Xoa file tam khi ket thuc
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# Bao loi neu mot lenh that bai
trap 'echo "LOI: Script that bai tai dong $LINENO!" >&2' ERR

echo "Bat dau sao luu..."

# Sao luu co so du lieu
echo "Tien hanh sao luu database..."

mysqldump \
    --host="$DB_HOST" \
    --port="$DB_PORT" \
    --single-transaction \
    --quick \
    --no-tablespaces \
    "$DB_NAME" | gzip -c > "$LOCAL_DB_FILE"

gzip -t "$LOCAL_DB_FILE"

if [ ! -s "$LOCAL_DB_FILE" ]; then
    echo "LOI: File backup database rong!"
    exit 1
fi

# Sao luu noi dung web
echo "Tien hanh sao luu noi dung web..."

tar -czf "$LOCAL_WEB_FILE" \
    -C "$(dirname "$WEB_DIR")" "$(basename "$WEB_DIR")"

gzip -t "$LOCAL_WEB_FILE"

if [ ! -s "$LOCAL_WEB_FILE" ]; then
    echo "LOI: File backup web rong!"
    exit 1
fi

# Chuyen ca hai file sang backup-vm bang rsync
echo "Chuyen file backup sang backup-vm"

rsync -av --progress \
    "$LOCAL_DB_FILE" \
    "$LOCAL_WEB_FILE" \
    "$REMOTE_USER@$REMOTE_HOST:$REMOTE_DIR/"

# Kiem tra ma SHA256 database
LOCAL_DB_HASH=$(sha256sum "$LOCAL_DB_FILE" | awk '{print $1}')

REMOTE_DB_HASH=$(ssh "$REMOTE_USER@$REMOTE_HOST" \
    "sha256sum '$REMOTE_DB_FILE'" | awk '{print $1}')

if [ "$LOCAL_DB_HASH" != "$REMOTE_DB_HASH" ]; then
    echo "LOI: SHA256 database khong khop!"
    exit 1
fi

# Kiem tra ma SHA256 noi dung web
LOCAL_WEB_HASH=$(sha256sum "$LOCAL_WEB_FILE" | awk '{print $1}')

REMOTE_WEB_HASH=$(ssh "$REMOTE_USER@$REMOTE_HOST" \
    "sha256sum '$REMOTE_WEB_FILE'" | awk '{print $1}')

if [ "$LOCAL_WEB_HASH" != "$REMOTE_WEB_HASH" ]; then
    echo "LOI: SHA256 web khong khop!"
    exit 1
fi

# Gioi han quyen truy cap file backup
ssh "$REMOTE_USER@$REMOTE_HOST" \
    "chmod 600 '$REMOTE_DB_FILE' '$REMOTE_WEB_FILE'"

# Xoa backup cu hon 7 ngay
echo
echo "Don dep backup cu hon 7 ngay..."

ssh "$REMOTE_USER@$REMOTE_HOST" \
    "find '$REMOTE_DIR' -maxdepth 1 -type f \
    \( -name 'happy_recipe_[0-9]*.sql.gz' -o -name 'happyrecipe_web_[0-9]*.tar.gz' \) \
    -mtime +7 -print -delete"

echo
echo "====================================="
echo "SAO LUU THANH CONG!"
echo
echo "Database: $DB_BACKUP_FILE"
echo "SHA256 DB: $LOCAL_DB_HASH"
echo
echo "Web: $WEB_BACKUP_FILE"
echo "SHA256 Web: $LOCAL_WEB_HASH"
echo "====================================="
