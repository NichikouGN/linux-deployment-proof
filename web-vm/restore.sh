#!/bin/bash
set -Eeuo pipefail

# Cau hinh database
DB_NAME="happy_recipe"
DB_HOST="127.0.0.1"
DB_PORT="3306"

# Cau hinh website
WEB_DIR="/var/www/happyrecipe"

# Cau hinh backup server
REMOTE_USER="backupadmin"
REMOTE_HOST="192.168.56.200"
REMOTE_DIR="/srv/backup-target/web-vm"

# Tim bo backup moi nhat co ca database va website
TIMESTAMP=$(ssh "$REMOTE_USER@$REMOTE_HOST" \
    "find '$REMOTE_DIR' -maxdepth 1 -type f \
    -regextype posix-extended \
    -regex '.*/happy_recipe_[0-9]{8}_[0-9]{6}\.sql\.gz' \
    -printf '%f\n' | sort -r | while read -r f; do
        ts=\${f#happy_recipe_}
        ts=\${ts%.sql.gz}
        if [ -f '$REMOTE_DIR'/happyrecipe_web_\${ts}.tar.gz ]; then
            echo \"\$ts\"
            break
        fi
    done")

if [[ -z "$TIMESTAMP" ]]; then
    echo "LOI: Khong tim thay bo backup day du!"
    exit 1
fi

DB_FILE="happy_recipe_${TIMESTAMP}.sql.gz"
WEB_FILE="happyrecipe_web_${TIMESTAMP}.tar.gz"

echo "Database: $DB_FILE"
echo "Website: $WEB_FILE"

# Kiem tra backup
echo "Tien hanh kiem tra backup..."

ssh "$REMOTE_USER@$REMOTE_HOST" \
    "gzip -t '$REMOTE_DIR/$DB_FILE' &&
     tar -tzf '$REMOTE_DIR/$WEB_FILE' >/dev/null"

echo "Kiem tra backup thanh cong."

# Giai nen website vao thu muc tam
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

ssh "$REMOTE_USER@$REMOTE_HOST" \
    "cat '$REMOTE_DIR/$WEB_FILE'" \
    | tar -xzf - -C "$TMP_DIR"

if [[ ! -d "$TMP_DIR/happyrecipe" ]]; then
    echo "LOI: Cau truc backup web khong hop le!"
    exit 1
fi

# Xac nhan truoc khi restore
echo
echo "CANH BAO: Database va website hien tai se duoc thay the!"
read -rp "Nhap RESTORE de tiep tuc: " CONFIRM

if [[ "$CONFIRM" != "RESTORE" ]]; then
    echo "Da huy restore."
    exit 0
fi

# Restore database
echo
echo "Tien hanh khoi phuc database..."

ssh "$REMOTE_USER@$REMOTE_HOST" \
    "cat '$REMOTE_DIR/$DB_FILE'" \
    | gunzip \
    | mysql --host="$DB_HOST" --port="$DB_PORT" "$DB_NAME"

# Restore website
echo "Tien hanh khoi phuc website..."

sudo rsync -a --delete \
    "$TMP_DIR/happyrecipe/" "$WEB_DIR/"

sudo chown -R nginx:nginx "$WEB_DIR"

echo
echo "KHOI PHUC THANH CONG!"
