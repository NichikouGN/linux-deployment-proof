#!/usr/bin/env bash
# =============================================================================
# deploy.sh — Triển khai an toàn: kiểm tra → áp dụng → xác nhận → rollback nếu lỗi
#
# Ba loại triển khai (-t):
#   nginx : cài một file cấu hình Nginx
#           cp → nginx -t → reload → kiểm tra HTTP; lỗi ở bất kỳ bước nào
#           thì khôi phục file cũ và reload lại cấu hình tốt gần nhất
#   app   : triển khai backend Node.js theo mô hình "release"
#           APP_BASE/releases/<ts>/  ← bản mới
#           APP_BASE/current         → symlink tới release đang chạy
#           APP_BASE/shared/uploads  ← dữ liệu dùng chung giữa các release
#           build → đổi symlink (nguyên tử) → restart → kiểm tra /health;
#           lỗi thì trỏ symlink về release cũ và restart lại
#   site  : giống app nhưng cho frontend tĩnh (vite build → dist/), không restart
#
# -B: rollback thủ công app/site về release trước đó.
# =============================================================================
set -euo pipefail

# shellcheck source=../lib/common.sh
source "$(dirname "$(readlink -f "$0")")/../lib/common.sh"

usage() {
    cat <<EOF
Cách dùng: $(basename "$0") -t nginx -s FILE.conf [-u URL]
           $(basename "$0") -t app|site -s THƯ_MỤC_NGUỒN [-u URL]
           $(basename "$0") -t app|site -B
           $(basename "$0") -t app|site -l

Triển khai an toàn với kiểm tra và tự động rollback.

  -t LOẠI   nginx | app | site
  -s NGUỒN  File cấu hình (nginx) hoặc thư mục mã nguồn/bản build (app, site)
  -u URL    URL kiểm tra sau khi triển khai (mặc định: DEPLOY_VERIFY_URL cho app,
            bỏ qua cho site, http://127.0.0.1/ cho nginx). Chấp nhận mã 2xx/3xx.
  -B        Rollback về release trước đó (app/site)
  -l        Liệt kê các release (app/site)
  -c FILE   Dùng file cấu hình khác (mặc định: $OPS_CONF)
  -n        Dry-run cảnh báo: lỗi chỉ ghi log, không gửi email
  -h        Hiện trợ giúp này

Ví dụ:
  sudo $(basename "$0") -t nginx -s ./nginx/happy-recipe.conf
  sudo $(basename "$0") -t app -s ~/linux-class-deployment/happy-recipe-backend
  sudo $(basename "$0") -t site -s ~/linux-class-deployment/happy-recipe-frontend/dist
  sudo $(basename "$0") -t app -B
EOF
}

TYPE=""
SOURCE=""
VERIFY_URL=""
ACTION="deploy"
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts ":t:s:u:Blc:nh" opt; do
    case "$opt" in
        t) TYPE="$OPTARG" ;;
        s) SOURCE="$OPTARG" ;;
        u) VERIFY_URL="$OPTARG" ;;
        B) ACTION="rollback" ;;
        l) ACTION="list" ;;
        c) OPS_CONF="$OPTARG" ;;
        n) OPS_ALERT_DRY_RUN=1 ;;
        h) usage; exit 0 ;;
        :) echo "Thiếu giá trị cho -$OPTARG" >&2; usage >&2; exit 2 ;;
        \?) echo "Tùy chọn không hợp lệ: -$OPTARG" >&2; usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

case "$TYPE" in
    nginx|app|site) ;;
    "") echo "Thiếu -t LOẠI." >&2; usage >&2; exit 2 ;;
    *)  echo "Loại không hợp lệ: $TYPE (nginx, app, site)" >&2; exit 2 ;;
esac
if [[ "$ACTION" == "deploy" && -z "$SOURCE" ]]; then
    echo "Thiếu -s NGUỒN." >&2; usage >&2; exit 2
fi
if [[ "$TYPE" == "nginx" && "$ACTION" != "deploy" ]]; then
    echo "-B/-l chỉ dùng cho app và site." >&2; exit 2
fi

load_config
setup_traps
OPS_ALERT_ON_FAILURE=1
require_root
require_cmd systemctl rsync curl
acquire_lock "deploy"

TS="$(date +%Y%m%d-%H%M%S)"

# verify_url URL [số_lần_thử] — thành công nếu nhận mã 2xx hoặc 3xx.
verify_url() {
    local url="$1" tries="${2:-1}" code="" i
    for (( i = 1; i <= tries; i++ )); do
        code="$(curl -ks -o /dev/null -m 5 -w '%{http_code}' "$url" || true)"
        if [[ "$code" == [23]?? ]]; then
            info "Xác nhận: $url → $code"
            return 0
        fi
        (( i < tries )) && sleep 1
    done
    warn "Xác nhận thất bại: $url → ${code:-không phản hồi} (sau $tries lần thử)"
    return 1
}

# fix_selinux PATH — gắn lại nhãn SELinux (CentOS) cho file vừa chép vào.
fix_selinux() {
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -R "$1" || warn "restorecon $1 thất bại"
    fi
}

# =============================================================================
# nginx
# =============================================================================
deploy_nginx() {
    require_cmd nginx
    [[ -f "$SOURCE" ]] || die "Không tìm thấy file cấu hình: $SOURCE" 2
    local name dest saved=""
    name="$(basename "$SOURCE")"
    [[ "$name" == *.conf ]] || die "File cấu hình Nginx phải có đuôi .conf (conf.d chỉ nạp *.conf)" 2
    dest="$NGINX_CONF_DIR/$name"
    local url="${VERIFY_URL:-http://127.0.0.1/}"

    # Bảo đảm cấu hình HIỆN TẠI đang tốt — nếu không, rollback cũng vô nghĩa.
    nginx -t -q 2>/dev/null || die "Cấu hình Nginx hiện tại đã lỗi sẵn — sửa trước khi deploy." 3

    # Lưu bản cũ để rollback.
    local bak_dir="$STATE_DIR/deploy/nginx"
    mkdir -p "$bak_dir"
    if [[ -f "$dest" ]]; then
        saved="$bak_dir/$name.$TS.bak"
        cp -a -- "$dest" "$saved"
        info "Đã lưu cấu hình cũ: $saved"
    fi

    rollback_nginx() {
        warn "ROLLBACK cấu hình Nginx: $name"
        if [[ -n "$saved" ]]; then
            cp -a -- "$saved" "$dest"
        else
            rm -f -- "$dest"        # trước đó chưa có file này → gỡ bỏ
        fi
        if nginx -t -q 2>/dev/null && systemctl reload nginx; then
            info "Đã quay về cấu hình tốt gần nhất và reload thành công."
        else
            error "Rollback xong nhưng nginx vẫn lỗi — cần xử lý tay NGAY!"
        fi
    }

    # 1. Áp dụng
    install -m 0644 -o root -g root -- "$SOURCE" "$dest"
    fix_selinux "$dest"
    info "Đã chép $SOURCE → $dest"

    # 2. Test cú pháp
    local test_out
    if ! test_out="$(nginx -t 2>&1)"; then
        error "nginx -t báo lỗi:"
        printf '%s\n' "$test_out" | while IFS= read -r l; do error "  $l"; done
        rollback_nginx
        die "Triển khai $name THẤT BẠI ở bước kiểm tra cú pháp — đã rollback." 10
    fi
    info "nginx -t: cú pháp hợp lệ."

    # 3. Reload (không restart: reload giữ kết nối đang phục vụ)
    if ! systemctl reload nginx; then
        rollback_nginx
        die "Triển khai $name THẤT BẠI ở bước reload — đã rollback." 11
    fi
    info "Đã reload nginx."

    # 4. Xác nhận dịch vụ còn sống và trả lời HTTP
    if ! systemctl is-active --quiet nginx || ! verify_url "$url" 3; then
        rollback_nginx
        die "Triển khai $name THẤT BẠI ở bước xác nhận — đã rollback." 12
    fi
    info "Triển khai cấu hình Nginx $name thành công."
}

# =============================================================================
# app / site — mô hình release + symlink
# =============================================================================
if [[ "$TYPE" == "app" ]]; then
    BASE="$APP_BASE"; OWNER="root"; GROUP="$APP_GROUP"
    SERVICE="$APP_SERVICE"; URL="${VERIFY_URL:-$DEPLOY_VERIFY_URL}"
else
    BASE="$SITE_BASE"; OWNER="$WEB_OWNER"; GROUP="$WEB_GROUP"
    SERVICE=""; URL="${VERIFY_URL:-}"
fi
RELEASES="$BASE/releases"
CURRENT="$BASE/current"

current_release() { readlink -f "$CURRENT" 2>/dev/null || true; }

# switch_to DIR — đổi symlink current một cách NGUYÊN TỬ:
#   tạo symlink tạm rồi rename() đè lên; không có khoảnh khắc nào "current"
#   bị thiếu (khác với rm + ln -s).
switch_to() {
    ln -sfn "$1" "$CURRENT.tmp"
    mv -Tf "$CURRENT.tmp" "$CURRENT"
    info "current → $(basename "$1")"
}

# activate — restart dịch vụ (nếu có) rồi xác nhận.
activate() {
    if [[ -n "$SERVICE" ]]; then
        systemctl restart "$SERVICE" || return 1
        sleep 1
        systemctl is-active --quiet "$SERVICE" || return 1
    fi
    if [[ -n "$URL" ]]; then
        verify_url "$URL" "${DEPLOY_VERIFY_RETRIES:-10}" || return 1
    fi
    return 0
}

list_releases() {
    local cur r mark
    cur="$(current_release)"
    echo "Các release trong $RELEASES (mới nhất trước):"
    while IFS= read -r r; do
        mark="  "
        [[ "$RELEASES/$r" == "$cur" ]] && mark="* "
        echo "  $mark$r"
    done < <(find "$RELEASES" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort -r)
    echo "(* = đang chạy)"
}

rollback_release() {
    local cur prev
    cur="$(current_release)"
    [[ -n "$cur" ]] || die "Chưa có release nào đang chạy." 4
    # Release liền trước release hiện tại theo thứ tự thời gian (tên là timestamp).
    prev="$(find "$RELEASES" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort \
            | awk -v c="$(basename "$cur")" '$0 == c { print p; exit } { p = $0 }')"
    [[ -n "$prev" ]] || die "Không có release nào cũ hơn $(basename "$cur") để rollback." 4
    info "Rollback $TYPE: $(basename "$cur") → $prev"
    switch_to "$RELEASES/$prev"
    activate || die "Rollback xong nhưng xác nhận thất bại — cần kiểm tra tay!" 13
    info "Rollback thành công."
}

deploy_release() {
    [[ -d "$SOURCE" ]] || die "Không tìm thấy thư mục nguồn: $SOURCE" 2
    # NEW_RELEASE là biến toàn cục (không local) vì hàm dọn dẹp discard_new
    # chạy lúc script thoát, khi biến local của hàm này đã không còn.
    NEW_RELEASE="$RELEASES/$TS"
    local new="$NEW_RELEASE" prev
    prev="$(current_release)"
    mkdir -p "$RELEASES"

    # 1. Chép mã nguồn — không mang theo node_modules, .git, và nhất là .env
    #    (bí mật nằm trong EnvironmentFile của systemd, không nằm trong mã).
    info "Chép $SOURCE → $new"
    rsync -a --delete --exclude node_modules --exclude .git --exclude '.env*' \
        --exclude uploads "${SOURCE%/}/" "$new/"

    # Nếu bước nào từ đây lỗi trước khi đổi symlink: gỡ release dở dang.
    # (current vẫn trỏ release cũ → hệ thống không hề bị ảnh hưởng)
    discard_new() {
        if [[ -d "$NEW_RELEASE" && "$(current_release)" != "$NEW_RELEASE" ]]; then
            rm -rf -- "$NEW_RELEASE"
            warn "Đã gỡ release dở dang $(basename "$NEW_RELEASE")."
        fi
    }
    add_exit_hook discard_new

    if [[ "$TYPE" == "app" ]]; then
        # Dữ liệu người dùng upload nằm ngoài release để không mất khi deploy.
        mkdir -p "$BASE/shared/uploads"
        chown "$APP_USER:$APP_GROUP" "$BASE/shared/uploads"
        chmod 0750 "$BASE/shared/uploads"
        ln -sfn "$BASE/shared/uploads" "$new/uploads"

        # 2. Build dưới quyền user ứng dụng (không bao giờ chạy npm bằng root).
        if [[ -n "${APP_BUILD_CMD:-}" ]]; then
            chown -R "$APP_USER:$APP_GROUP" "$new"
            info "Build: $APP_BUILD_CMD"
            runuser -u "$APP_USER" -- bash -c "cd '$new' && $APP_BUILD_CMD" \
                || die "Build THẤT BẠI — release cũ vẫn chạy bình thường." 14
        fi
    fi

    # 3. Quyền: mã nguồn thuộc root, nhóm của dịch vụ chỉ được ĐỌC.
    #    → nếu app bị chiếm quyền, kẻ tấn công không sửa được chính mã của app.
    #    u=rwX,g=rX,o= : thư mục 750, file 640; chữ X hoa giữ bit thực thi cho
    #    file vốn đã thực thi được (vd: binary trong node_modules/.bin).
    chown -R "$OWNER:$GROUP" "$new"
    chmod -R u=rwX,g=rX,o= "$new"
    if [[ "$TYPE" == "app" ]]; then
        chown -h "$APP_USER:$APP_GROUP" "$new/uploads"
    fi
    fix_selinux "$new"
    info "Đã đặt chủ sở hữu $OWNER:$GROUP, quyền 750/640 (o không có quyền)."

    # 4. Đổi symlink + kích hoạt + xác nhận
    switch_to "$new"
    if ! activate; then
        error "Release mới $(basename "$new") không vượt qua bước xác nhận."
        if [[ -n "$prev" && -d "$prev" ]]; then
            warn "ROLLBACK về $(basename "$prev")"
            switch_to "$prev"
            if activate; then
                info "Đã rollback về release tốt gần nhất."
            else
                error "Rollback xong nhưng vẫn lỗi — cần xử lý tay NGAY!"
            fi
        fi
        rm -rf -- "$new"
        die "Triển khai $TYPE THẤT BẠI — đã rollback." 12
    fi

    # 5. Dọn release cũ, giữ KEEP_RELEASES bản gần nhất (không bao giờ xóa current).
    local cur old
    cur="$(current_release)"
    while IFS= read -r old; do
        [[ "$RELEASES/$old" == "$cur" ]] && continue
        rm -rf -- "${RELEASES:?}/$old"
        info "Dọn release cũ: $old"
    done < <(find "$RELEASES" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r \
             | tail -n +"$(( ${KEEP_RELEASES:-5} + 1 ))")
    info "Triển khai $TYPE $(basename "$new") thành công."
}

case "$TYPE:$ACTION" in
    nginx:deploy) deploy_nginx ;;
    *:list)       list_releases ;;
    *:rollback)   rollback_release ;;
    *:deploy)     deploy_release ;;
esac
