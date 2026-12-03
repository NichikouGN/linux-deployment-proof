#!/usr/bin/env bash
# =============================================================================
# healthcheck.sh — Kiểm tra sức khỏe web-vm và cảnh báo khi vượt ngưỡng
#
# Kiểm tra:
#   1. Dịch vụ systemd: web server, ứng dụng, CSDL có đang active không
#   2. Cổng: các cổng bắt buộc có đang lắng nghe không
#   3. CSDL: chỉ được nghe trên localhost (127.0.0.1 / ::1)
#   4. Tài nguyên: CPU, RAM, dung lượng đĩa so với ngưỡng trong ops.conf
#   5. HTTP đầu-cuối: gọi /health của ứng dụng (ứng dụng tự ping CSDL)
#   6. Sao lưu: lần sao lưu thành công gần nhất không cũ hơn ngưỡng
#
# Phản ứng:
#   - Mọi kết quả ghi vào log ($LOG_DIR/ops.log) và journald (tag ops-toolkit)
#   - Có lỗi → gửi MỘT email gom tất cả lỗi (có cooldown, tránh spam)
#   - Hết lỗi → gửi email "đã hồi phục"
#
# Mã thoát: 0 = mọi thứ ổn, 1 = có ít nhất một kiểm tra thất bại, 2 = lỗi dùng.
# Chạy định kỳ bằng systemd timer: ops-healthcheck.timer (mỗi 5 phút).
# =============================================================================
set -euo pipefail

# shellcheck source=../lib/common.sh
source "$(dirname "$(readlink -f "$0")")/../lib/common.sh"

usage() {
    cat <<EOF
Cách dùng: $(basename "$0") [-c FILE_CẤU_HÌNH] [-n] [-q] [-h|--help]

Kiểm tra dịch vụ, cổng, CPU/RAM/đĩa và HTTP; cảnh báo email khi vượt ngưỡng.

  -c FILE   Dùng file cấu hình khác (mặc định: $OPS_CONF)
  -n        Dry-run cảnh báo: chỉ ghi log, không gửi email thật
  -q        Chỉ in các kiểm tra thất bại
  -h        Hiện trợ giúp này

Ví dụ:
  sudo $(basename "$0")          # kiểm tra và gửi cảnh báo nếu có lỗi
  sudo $(basename "$0") -n       # thử, không gửi email
EOF
}

QUIET=0
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts ":c:nqh" opt; do
    case "$opt" in
        c) OPS_CONF="$OPTARG" ;;
        n) OPS_ALERT_DRY_RUN=1 ;;
        q) QUIET=1 ;;
        h) usage; exit 0 ;;
        :) echo "Thiếu giá trị cho -$OPTARG" >&2; usage >&2; exit 2 ;;
        \?) echo "Tùy chọn không hợp lệ: -$OPTARG" >&2; usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

load_config
setup_traps
require_cmd systemctl ss df awk curl

FAILED=()     # tên ngắn các kiểm tra lỗi (dùng làm "chữ ký" của sự cố)
DETAILS=()    # mô tả chi tiết từng lỗi (đưa vào email)

# pass/fail: ghi nhận kết quả từng kiểm tra.
pass() {
    (( QUIET == 1 )) || info "OK   $1"
}
fail() {
    local name="$1" detail="$2"
    FAILED+=("$name")
    DETAILS+=("- $detail")
    warn "FAIL $detail"
}

# ----- 1. Dịch vụ -----------------------------------------------------------
check_services() {
    local svc
    for svc in "$WEB_SERVICE" "$APP_SERVICE" "$DB_SERVICE"; do
        [[ -z "$svc" ]] && continue
        if systemctl is-active --quiet "$svc"; then
            pass "dịch vụ $svc đang active"
        else
            local state
            state="$(systemctl is-active "$svc" 2>/dev/null || true)"
            fail "svc:$svc" "Dịch vụ $svc KHÔNG chạy (trạng thái: ${state:-unknown})"
        fi
    done
}

# listening_addrs proto port — in ra các địa chỉ đang lắng nghe trên cổng đó.
#   ss -H: bỏ dòng tiêu đề; -l: đang nghe; -n: không phân giải tên.
#   Cột 4 là "địa_chỉ:cổng", ví dụ 127.0.0.1:3306, [::]:80, *:4000
listening_addrs() {
    local proto="$1" port="$2" flag="-t"
    [[ "$proto" == "udp" ]] && flag="-u"
    ss -Hln "$flag" | awk -v p="$port" '{
        n = split($4, a, ":"); if (a[n] == p) { sub(":" p "$", "", $4); print $4 }
    }'
}

# ----- 2. Cổng --------------------------------------------------------------
check_ports() {
    local item proto port
    for item in $REQUIRED_PORTS; do
        proto="${item%%:*}"
        port="${item##*:}"
        if [[ -n "$(listening_addrs "$proto" "$port")" ]]; then
            pass "cổng $proto/$port đang lắng nghe"
        else
            fail "port:$proto/$port" "Không có tiến trình nào lắng nghe cổng $proto/$port"
        fi
    done
}

# ----- 3. CSDL chỉ nghe localhost --------------------------------------------
check_db_local_only() {
    local port addr bad
    for port in ${DB_LOCAL_ONLY_PORTS:-}; do
        bad=""
        while IFS= read -r addr; do
            [[ -z "$addr" ]] && continue
            # Hợp lệ: 127.x.x.x, [::1], [::ffff:127.x.x.x]. Mọi địa chỉ khác
            # (0.0.0.0, *, [::], IP LAN) đều nghĩa là lộ CSDL ra ngoài máy.
            case "$addr" in
                127.*|"[::1]"|"[::ffff:127."*) ;;
                *) bad+="$addr " ;;
            esac
        done < <(listening_addrs tcp "$port")
        if [[ -n "$bad" ]]; then
            fail "dbexposed:$port" "CSDL cổng $port đang nghe trên địa chỉ không phải localhost: $bad"
        else
            pass "cổng CSDL $port chỉ nghe localhost (hoặc không mở)"
        fi
    done
}

# ----- 4. Tài nguyên --------------------------------------------------------

# cpu_usage — % CPU dùng, đo bằng hai lần đọc /proc/stat cách nhau N giây.
#   Dòng "cpu": user nice system idle iowait irq softirq steal ...
#   idle thực = idle + iowait; total = tổng 8 cột đầu.
cpu_usage() {
    local -a a b
    read -r -a a < <(grep '^cpu ' /proc/stat)
    sleep "${CPU_SAMPLE_SECONDS:-2}"
    read -r -a b < <(grep '^cpu ' /proc/stat)
    local idle1=$(( a[4] + a[5] )) idle2=$(( b[4] + b[5] ))
    local total1=0 total2=0 i
    for i in 1 2 3 4 5 6 7 8; do
        total1=$(( total1 + a[i] ))
        total2=$(( total2 + b[i] ))
    done
    local dt=$(( total2 - total1 )) di=$(( idle2 - idle1 ))
    (( dt > 0 )) || { echo 0; return; }
    echo $(( (100 * (dt - di)) / dt ))
}

# mem_usage — % RAM đã dùng = 100 - MemAvailable/MemTotal.
#   Dùng MemAvailable (không phải MemFree) vì Linux dùng RAM trống làm cache;
#   MemFree thấp là bình thường, MemAvailable mới phản ánh RAM còn dùng được.
mem_usage() {
    awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2}
         END { if (t > 0) printf "%d\n", (100 * (t - a)) / t; else print 0 }' /proc/meminfo
}

check_resources() {
    local cpu mem
    cpu="$(cpu_usage)"
    if (( cpu >= CPU_WARN )); then
        fail "cpu" "CPU ${cpu}% ≥ ngưỡng ${CPU_WARN}%"
    else
        pass "CPU ${cpu}% (ngưỡng ${CPU_WARN}%)"
    fi

    mem="$(mem_usage)"
    if (( mem >= MEM_WARN )); then
        fail "mem" "RAM ${mem}% ≥ ngưỡng ${MEM_WARN}%"
    else
        pass "RAM ${mem}% (ngưỡng ${MEM_WARN}%)"
    fi

    local path pct
    for path in $DISK_PATHS; do
        if [[ ! -d "$path" ]]; then
            fail "disk:$path" "Đường dẫn $path không tồn tại (chưa mount?)"
            continue
        fi
        # df -P: định dạng POSIX một dòng; cột 5 là "%"
        pct="$(df -P "$path" | awk 'NR==2 { gsub("%", "", $5); print $5 }')"
        if (( pct >= DISK_WARN )); then
            fail "disk:$path" "Đĩa $path dùng ${pct}% ≥ ngưỡng ${DISK_WARN}%"
        else
            pass "đĩa $path ${pct}% (ngưỡng ${DISK_WARN}%)"
        fi
    done
}

# ----- 5. HTTP đầu-cuối -----------------------------------------------------
check_http() {
    [[ -z "${HTTP_CHECK_URL:-}" ]] && return 0
    local code
    # -k: chấp nhận chứng chỉ tự ký nếu URL là https
    code="$(curl -ks -o /dev/null -m "${HTTP_CHECK_TIMEOUT:-5}" -w '%{http_code}' "$HTTP_CHECK_URL" || true)"
    if [[ "$code" == 2* ]]; then
        pass "HTTP $HTTP_CHECK_URL → $code"
    else
        [[ -z "$code" || "$code" == "000" ]] && code="không phản hồi"
        fail "http" "HTTP $HTTP_CHECK_URL → $code (cần 2xx)"
    fi
}

# ----- 6. Sao lưu còn mới không ------------------------------------------------
# Đọc log của script sao lưu (BACKUP_STATUS_LOG). Dòng "Database: ..._YYYYmmdd_HHMMSS"
# chỉ xuất hiện khi một lần sao lưu THÀNH CÔNG. Nếu lần gần nhất cũ hơn
# BACKUP_MAX_AGE_HOURS → cảnh báo: tức là cron 2h sáng đã lỗi hoặc không chạy.
check_backup_age() {
    [[ -z "${BACKUP_STATUS_LOG:-}" ]] && return 0
    local max="${BACKUP_MAX_AGE_HOURS:-26}" stamp t age
    if [[ ! -r "$BACKUP_STATUS_LOG" ]]; then
        fail "backup" "Không đọc được log sao lưu $BACKUP_STATUS_LOG"
        return 0
    fi
    # `|| true`: không tìm thấy dòng nào thì grep trả mã 1 — đó là kết quả, không phải lỗi.
    stamp="$(grep -E '^Database: ' "$BACKUP_STATUS_LOG" | tail -n 1 | grep -oE '[0-9]{8}_[0-9]{6}' || true)"
    if [[ -z "$stamp" ]]; then
        fail "backup" "Chưa có lần sao lưu thành công nào trong $BACKUP_STATUS_LOG"
        return 0
    fi
    t="$(date -d "${stamp:0:4}-${stamp:4:2}-${stamp:6:2} ${stamp:9:2}:${stamp:11:2}:${stamp:13:2}" +%s)"
    age=$(( ($(date +%s) - t) / 3600 ))
    if (( age >= max )); then
        fail "backup" "Lần sao lưu thành công gần nhất ($stamp) cách đây ${age} giờ ≥ ${max} giờ"
    else
        pass "sao lưu gần nhất $stamp (cách đây ${age} giờ, ngưỡng ${max} giờ)"
    fi
}

# ----- Chạy -----------------------------------------------------------------
info "Bắt đầu health-check trên $(hostname -s)"
check_services
check_ports
check_db_local_only
check_resources
check_http
check_backup_age

STATUS_FILE="$STATE_DIR/health.status"
prev_sig=""
[[ -r "$STATUS_FILE" ]] && prev_sig="$(<"$STATUS_FILE")"

if (( ${#FAILED[@]} > 0 )); then
    sig="${FAILED[*]}"
    # Mỗi tổ hợp lỗi khác nhau có khóa cooldown riêng → lỗi MỚI được báo ngay,
    # lỗi CŨ kéo dài chỉ nhắc lại sau ALERT_COOLDOWN giây.
    key="health-$(printf '%s' "$sig" | md5sum | cut -c1-8)"
    body="Health-check trên $(hostname -s) lúc $(date '+%F %T') phát hiện ${#FAILED[@]} vấn đề:

$(printf '%s\n' "${DETAILS[@]}")

Kiểm tra nhanh:
  systemctl --failed
  journalctl -t ops-toolkit -n 50"
    send_alert "$key" "[$(hostname -s)] CẢNH BÁO: ${#FAILED[@]} kiểm tra thất bại" "$body"
    printf '%s\n' "$sig" >"$STATUS_FILE" 2>/dev/null || true
    OPS_EXIT_REASON="phát hiện ${#FAILED[@]} vấn đề, đã cảnh báo"
    exit 1
fi

if [[ -n "$prev_sig" ]]; then
    clear_alert "health-$(printf '%s' "$prev_sig" | md5sum | cut -c1-8)"
    clear_alert "health-recovered"
    send_alert "health-recovered" "[$(hostname -s)] ĐÃ HỒI PHỤC: mọi kiểm tra đều ổn" \
        "Các vấn đề trước đó ($prev_sig) đã được khắc phục lúc $(date '+%F %T')."
    rm -f -- "$STATUS_FILE"
fi
info "Tổng kết: mọi kiểm tra đều ổn."
