# ops-toolkit — Bộ công cụ vận hành Happy Recipe

Thành phần 3 (Mục 5 của đề): bộ công cụ Bash có menu, quản lý toàn bộ vòng đời
vận hành của web-vm, gồm triển khai, sao lưu và khôi phục, health-check kèm cảnh báo
email, và xoay vòng log.

Môi trường: CentOS Stream 9, web-vm `192.168.1.100` (Nginx + Node.js + MySQL),
backup-vm `192.168.1.200` (nhận bản sao lưu).

## Cấu trúc

```
ops-toolkit/
├── ops.sh                 # điểm vào: menu tương tác, hoặc `ops <lệnh>` để gọi thẳng
├── install.sh             # cài vào /opt/ops-toolkit + systemd timer + lệnh `ops`
├── lib/common.sh          # dùng chung: log, trap ERR/EXIT, flock, gửi email có cooldown
├── conf/ops.conf          # cấu hình mẫu (bản thật: /etc/ops-toolkit/ops.conf)
├── bin/
│   ├── healthcheck.sh     # dịch vụ, cổng, CSDL chỉ nghe localhost, CPU/RAM/đĩa, HTTP
│   ├── backup.sh          # mysqldump + web → tar.gz gắn giờ → retention → rsync backup-vm
│   ├── restore.sh         # kiểm checksum → pre-restore → nạp lại → so số dòng từng bảng
│   ├── deploy.sh          # nginx / app / site: test → áp dụng → xác nhận → rollback
│   └── logrotate.sh       # xoay vòng, nén, giữ N thế hệ
├── systemd/               # ops-backup.timer (02:00), ops-healthcheck.timer (5 phút), ops-logrotate.timer
└── examples/              # mẫu: msmtprc, mysql-*.cnf, happy-recipe.service
```

## Đối chiếu với yêu cầu của đề

| Yêu cầu (Mục 2.4, 5.1) | Ở đâu |
|---|---|
| Menu CLI tương tác, xử lý nhập sai | `ops.sh`: lựa chọn ngoài 0–7, số thế hệ không hợp lệ, đường dẫn không tồn tại, Ctrl+D |
| Deploy: đặt đúng chỗ, chủ sở hữu, quyền; test → reload → xác nhận → rollback | `deploy.sh` (`nginx -t` → `reload` → curl; release + symlink nguyên tử) |
| Backup: dump CSDL + web, nén, gắn giờ, lưu giữ, rsync sang VM thứ hai | `backup.sh` |
| Restore từ bản sao lưu do chính bộ công cụ tạo | `restore.sh` (chỉ nhận file có MANIFEST + SHA256SUMS) |
| Health-check CPU, đĩa, RAM, cổng, dịch vụ theo ngưỡng cấu hình được, có cảnh báo | `healthcheck.sh` + `conf/ops.conf` |
| Xoay vòng log: nén, giữ N thế hệ, xóa thế hệ cũ hơn | `logrotate.sh` |
| `getopts`, `set -euo pipefail`, trap ERR/EXIT, log rõ ràng, `--help` | mọi script; `lib/common.sh` |
| Cảnh báo qua msmtp, lỗi mô phỏng phải thực sự gửi được | `send_alert` trong `lib/common.sh` |
| Lịch chạy bằng cron/systemd timer | `systemd/*.timer` |
| shellcheck sạch | `shellcheck ops.sh install.sh bin/*.sh lib/common.sh` → không có lỗi hay cảnh báo nào |

## Cài đặt trên web-vm

Các bước sau cần phối hợp với người làm CSDL và người làm systemd.

```bash
# 0. Gói cần có (msmtp nằm trong EPEL)
sudo dnf install -y epel-release && sudo dnf install -y msmtp rsync

# 1. Chép bộ công cụ lên web-vm rồi cài
sudo ./install.sh                       # lần sau chạy lại để cập nhật

# 2. Sửa cấu hình thật: email, tên dịch vụ, đường dẫn
sudo vi /etc/ops-toolkit/ops.conf

# 3. Tài khoản CSDL — xem examples/mysql-backup.cnf.example
#    ops_backup: CHỈ ĐỌC (SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES + PROCESS)
sudo vi /etc/ops-toolkit/mysql-backup.cnf && sudo chmod 600 /etc/ops-toolkit/mysql-backup.cnf
sudo vi /etc/ops-toolkit/mysql-admin.cnf  && sudo chmod 600 /etc/ops-toolkit/mysql-admin.cnf

# 4. Email — xem examples/msmtprc.example (dùng App Password của Gmail)
sudo vi /etc/msmtprc && sudo chmod 600 /etc/msmtprc

# 5. Cho phép web-vm đẩy bản sao lưu sang backup-vm (install.sh đã tạo khóa)
ssh backupadmin@192.168.1.200 'sudo mkdir -p /backup/web-vm && sudo chown backupadmin: /backup/web-vm'
sudo ssh-copy-id -i /root/.ssh/id_ops_backup.pub backupadmin@192.168.1.200

# 6. Thử
ops health -n          # -n: không gửi email thật
ops backup
ops                    # menu
```

> **Khi người làm bảo mật đổi cổng SSH của backup-vm**, phải sửa `REMOTE_PORT`
> trong `/etc/ops-toolkit/ops.conf`, nếu không thì backup lúc 2h sáng sẽ lỗi
> (và sẽ có email cảnh báo).

### Những gì cần từ các thành viên khác

| Cần | Biến trong `ops.conf` | Mặc định |
|---|---|---|
| Tên unit của backend | `APP_SERVICE` | `happy-recipe` |
| Unit CSDL (`mysqld` hay `mariadb`) | `DB_SERVICE` | `mysqld` |
| Thư mục web tĩnh, thư mục upload | `WEB_CONTENT_PATHS` | `/var/www/happy-recipe /opt/happy-recipe/shared/uploads` |
| Phân vùng sao lưu riêng (mount qua `/etc/fstab`) | `BACKUP_DIR` | `/backup/happy-recipe` |
| Unit backend có `WorkingDirectory=/opt/happy-recipe/current` | — | xem `examples/happy-recipe.service.example` |

## Tích hợp với script sao lưu của nhóm (`/opt/backup`)

Nhóm dùng `backup.sh`/`restore.sh` trong `/opt/backup` (chạy bằng cron lúc 02:00 dưới user
`webadmin`). Bộ công cụ **điều phối** các script đó thay vì chạy song song một hệ thống thứ hai:

| Cấu hình (`/etc/ops-toolkit/ops.conf`) | Giá trị trên web-vm |
|---|---|
| `EXT_BACKUP_CMD` | `/opt/backup/backup.sh` |
| `EXT_RESTORE_CMD` | `/opt/backup/restore.sh` |
| `EXT_RUN_AS` | `webadmin` (script dùng `~/.my.cnf` và khóa SSH của user này) |
| `BACKUP_STATUS_LOG` | `/var/log/happy-recipe/backup.log` |

- `ops backup` / menu mục 2 → chạy script của nhóm bằng `sudo -H -u webadmin`, ghi chung log với cron;
  lỗi → giữ nguyên mã thoát (`pipefail`) và gửi email cảnh báo.
- `ops restore` / menu mục 3 → liệt kê bản sao lưu trên backup-vm rồi chạy `restore.sh` (hỏi xác nhận `RESTORE`).
- Health-check đọc log, báo động nếu lần sao lưu **thành công** gần nhất cũ hơn 26 giờ — tức cron 2h sáng
  đã hỏng hoặc không chạy.
- `install.sh` **không bật** `ops-backup.timer` khi `EXT_BACKUP_CMD` có giá trị (tránh hai bản sao lưu mỗi đêm).
- `bin/backup.sh`/`bin/restore.sh` vẫn giữ làm phương án dự phòng (để trống `EXT_BACKUP_CMD` là dùng lại).

## Kịch bản demo (Mục 5.2)

```bash
# 1. Menu chạy và điều phối
ops

# 2. Deploy cấu hình cố tình lỗi → nginx -t bắt lỗi → tự rollback
sed 's/proxy_pass/BROKEN proxy_pass/' /etc/nginx/conf.d/happy-recipe.conf > /tmp/happy-recipe.conf
ops deploy -t nginx -s /tmp/happy-recipe.conf      # mã thoát 10, file cũ được trả lại
cat /etc/nginx/conf.d/happy-recipe.conf                  # chứng minh: vẫn là bản tốt

# 3. Backup + rsync + retention xóa bản cũ
sudo touch -d '10 days ago' /backup/happy-recipe/happy-recipe_web-vm_19990101-000000.tar.gz
ops backup                                          # log: "Retention: đã xóa ..."
ssh backupadmin@192.168.1.200 ls -lh /backup/web-vm      # bản mới đã có ở backup-vm

# 4. Phá dữ liệu → khôi phục → chứng minh toàn vẹn
mysql -u root -p -e "DROP DATABASE happy_recipe"   # phá dữ liệu thật
ops restore -f latest -p db                         # bảng "LÚC BACKUP / SAU RESTORE" khớp từng bảng
curl -s http://127.0.0.1:4000/health                     # {"status":"ok"}

# 5. Gây sự cố → health-check cảnh báo
sudo systemctl stop happy-recipe
ops health                                          # mã thoát 1 + email "CẢNH BÁO"
sudo systemctl start happy-recipe && ops health     # email "ĐÃ HỒI PHỤC"

# 6. shellcheck trực tiếp
cd /opt/ops-toolkit && shellcheck ops.sh install.sh bin/*.sh lib/common.sh && echo SẠCH
```

Lịch chạy: `systemctl list-timers 'ops-*'` · Log: `journalctl -t ops-toolkit` hoặc `/var/log/ops-toolkit/ops.log`.

## Chuẩn bị vấn đáp: các quyết định thiết kế

**`set -euo pipefail` thay đổi gì, và nó đã cứu nhóm ở đâu?**
`-e`: lệnh lỗi thì script dừng ngay. `-u`: dùng biến chưa gán thì báo lỗi, tránh
những trường hợp như `rm -rf "$DIR/"*` khi `$DIR` rỗng. `-o pipefail`: pipeline lỗi
nếu *bất kỳ* lệnh nào trong đó lỗi. Ví dụ thật lúc kiểm thử: `mysqldump | gzip`
khi sai mật khẩu. mysqldump lỗi, nhưng gzip vẫn thoát 0. Nếu không có `pipefail`,
script sẽ tạo một file `db.sql.gz` rỗng, ghi log "thành công", và chỉ phát hiện ra
khi cần khôi phục. Có `pipefail` thì script dừng ở dòng đó, trap ERR ghi rõ dòng và
lệnh lỗi, rồi gửi email.

**Trap ERR và trap EXIT khác nhau thế nào?** ERR chạy khi một lệnh lỗi: ghi log mã lỗi,
số dòng và lệnh. EXIT luôn chạy khi script kết thúc, dù thành công hay lỗi: xóa
thư mục tạm, chạy các hook (vd: khởi động lại app sau restore *kể cả khi restore lỗi*),
gửi email nếu thất bại. Lưu ý: lỗi bên trong `< <(...)` **không** kích hoạt `set -e`,
nên chỗ nào cần bắt lỗi thì gán vào biến bằng `$(...)` trước (xem `backup.sh`).

**Backup lúc 2h sáng mà đĩa đầy thì sao?** `backup.sh` kiểm tra dung lượng trống
*trước khi* ghi (`BACKUP_MIN_FREE_MB`). Nếu thiếu thì dừng với mã 4 và gửi email.
Nếu đĩa đầy *giữa chừng*, `tar`/`gzip` lỗi → `set -e` dừng script. File đang ghi
có đuôi `.partial`, nên không bao giờ bị nhầm là bản sao lưu hợp lệ. Thư mục tạm bị
xóa trong trap EXIT. Ngoài ra health-check cảnh báo khi đĩa vượt `DISK_WARN`, tức là
trước khi đĩa đầy.

**Retention có thể xóa hết bản sao lưu không?** Không. Script luôn giữ bản mới nhất,
dù nó cũ hơn N ngày (trường hợp sao lưu ngừng chạy nhiều ngày). Bên backup-vm giữ
lâu hơn (14 ngày), và rsync **không** dùng `--delete`: lỡ xóa nhầm trên web-vm thì
bản ở backup-vm vẫn còn.

**Làm sao chứng minh dữ liệu khôi phục còn nguyên vẹn?** Có ba lớp: checksum của
cả file (`.sha256`), checksum của từng thành phần bên trong (`SHA256SUMS`), và số
dòng của từng bảng được ghi lúc sao lưu rồi so lại sau khi khôi phục.

**Vì sao restore lại DROP DATABASE?** Để trạng thái sau khôi phục *đúng như* lúc sao lưu.
Nếu chỉ nạp đè, bảng hoặc dòng tạo sau thời điểm sao lưu vẫn còn lại. Trước khi DROP,
script dump CSDL hiện tại ra `pre-restore/`, nên lỡ khôi phục nhầm vẫn quay lại được.

**Vì sao dùng 2 tài khoản CSDL?** `ops_backup` chỉ có quyền đọc (đặc quyền tối thiểu):
nếu file `.cnf` bị lộ, kẻ tấn công không xóa hay sửa được dữ liệu. Tài khoản quản trị
chỉ dùng khi người vận hành chạy restore bằng tay.

**Rollback của deploy hoạt động thế nào?** Với Nginx: lưu file cũ → chép file mới →
`nginx -t` → `reload` → curl. Lỗi ở bước nào (mã 10/11/12) thì trả file cũ về và reload.
Với app: mỗi lần deploy là một thư mục `releases/<giờ>`, còn `current` là symlink.
Việc đổi symlink là **nguyên tử** (`ln -s` ra file tạm rồi `mv -T` đè lên, dùng
`rename()`), nên không có khoảnh khắc nào `current` bị thiếu. `/health` không trả 2xx
thì trỏ lại release cũ và restart.

**Vì sao mã nguồn app thuộc `root:happyrecipe` với quyền 750/640?** App chạy bằng user
`happyrecipe`, chỉ *đọc* được mã của chính nó. Nếu app bị chiếm quyền, kẻ tấn công
không sửa được mã để cài cửa hậu. Chỉ `shared/uploads` là app ghi được.

**Vì sao health-check kiểm tra cổng 33060?** MySQL 8 mở X Protocol ở cổng 33060 và
mặc định nghe trên **mọi** địa chỉ, kể cả khi đã đặt `bind-address=127.0.0.1` cho
cổng 3306. Cách sửa: thêm `mysqlx-bind-address=127.0.0.1` hoặc `mysqlx=OFF` vào `my.cnf`.

**Vì sao cảnh báo có cooldown?** Health-check chạy mỗi 5 phút. Nếu không có cooldown,
một sự cố kéo dài 2 tiếng sẽ sinh ra 24 email. Mỗi *tổ hợp* lỗi có khóa cooldown riêng,
nên lỗi mới vẫn được báo ngay. Khi hết lỗi thì gửi email "ĐÃ HỒI PHỤC".

**Vì sao dùng `flock`?** Để timer backup lúc 2h sáng không chạy chồng với một lần
backup hay restore bằng tay. Restore dùng chung khóa với backup.

**copytruncate và move khác nhau thế nào?** copytruncate: tiến trình đang ghi không
cần biết gì, nhưng có thể mất vài dòng ghi vào đúng khoảnh khắc giữa lúc chép và lúc
cắt. move: không mất dòng nào, nhưng tiến trình phải được báo mở lại file
(`-x "nginx -s reopen"`), nếu không nó vẫn ghi vào file cũ.

**SELinux liên quan gì?** File chép hoặc giải nén từ nơi khác mang nhãn SELinux sai,
nên Nginx bị từ chối đọc (lỗi 403) dù quyền Unix đúng. Vì vậy deploy và restore đều
gọi `restorecon -R` sau khi chép.

## Đã kiểm thử

Đã chạy thật với MariaDB 10.11 và schema `happy_recipe.sql` của nhóm (13 bảng), cùng
một SSH server đóng vai backup-vm. systemd và nginx được giả lập.

- Backup → rsync → xác minh checksum ở máy đích; retention xóa đúng bản > 7 ngày (cục bộ) và > 14 ngày (backup-vm)
- Xóa dữ liệu, DROP bảng, thêm bảng rác và file lạ → restore → khớp số dòng cả 13 bảng, bảng rác và file lạ bị gỡ
- Xóa hết bản cục bộ + DROP DATABASE → `restore -R` lấy bản từ backup-vm → khôi phục thành công
- Đĩa không đủ chỗ (mã 4), sai mật khẩu CSDL giữa pipeline (mã 2), file sao lưu bị sửa 1 byte (mã 5) → đều dừng và cảnh báo
- Deploy Nginx: cấu hình lỗi (`nginx -t`, mã 10), reload lỗi (mã 11) → tự rollback
- Deploy app: bản mới không qua `/health` → tự rollback về release trước; rollback thủ công `-B`
- Health-check: dừng app + cổng 33060 mở ra `0.0.0.0` → email gom 4 lỗi; chạy lại → cooldown; khắc phục → email hồi phục
- Logrotate: giữ đúng N thế hệ, giảm N thì xóa bớt thế hệ thừa, giữ chủ sở hữu và quyền; chế độ move + `-x`
- Menu: nhập sai, số không hợp lệ, Ctrl+D; `--help` của mọi công cụ
