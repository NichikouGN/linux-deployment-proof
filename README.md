# Hệ thống ứng dụng gợi ý món ăn Happy Recipe

## 1. Tổng quan hệ thống

### 1.1 Môi trường

- Đồ án sử dụng phần mềm Oracle VirtualBox, tạo 2 VMs web-vm và backup-vm.
- Cả 2 VM đều được cài đặt Tailscale nhằm phục vụ cho mục đích làm việc từ xa.

|            | web-vm             | backup-vm          |
| ---------- | ------------------ | ------------------ |
| CPU        | 2 core             | 1 core             |
| RAM        | 2GB                | 2GB                |
| Disk       | 25GB               | 25GB + 20GB        |
| OS         | CentOS Stream 9    | CentOS Stream 9    |
| Admin user | webadmin           | backupadmin        |
| Host       | web-vm             | backup-vm          |
| Type       | Server without GUI | Server without GUI |

### 1.2 Sơ đồ VM

```mermaid
flowchart TB
    HOST["Fedora Host<br/>VirtualBox"]

    subgraph NET["Host-Only Network — 192.168.56.0/24"]
        direction TB

        BACKUP["backup-vm<br/>CentOS Stream 9<br/>192.168.56.200"]

        WEB["web-vm<br/>CentOS Stream 9<br/>192.168.56.100"]

        ADAPTER["Virtual Host Adapter<br/>vboxnet0<br/>192.168.56.1"]

        WEB -->|"Backup: rsync over SSH<br/>Data transfer"| BACKUP
        BACKUP -->|"Restore: rsync over SSH<br/>Data recovery"| WEB

        WEB <-->|"SSH / HTTP / HTTPS<br/>22 / 80 / 443"| ADAPTER
        BACKUP <-->|"SSH 22"| ADAPTER
    end

    HOST <-->|"SSH 22"| ADAPTER

    style BACKUP fill:#001a12,stroke:#10b981,color:#fff
    style WEB fill:#080d26,stroke:#3b82f6,color:#fff
    style ADAPTER fill:#080808,stroke:#555,color:#fff
    style HOST fill:#080808,stroke:#555,color:#fff
```

### 1.3 Bảng phân công

| MSSV     | Họ Tên                 | Phân công                   | Chi tiết                                                                                                                                                                                                                                                                                                                                                                           |
| -------- | ---------------------- | --------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 23120050 | Nguyễn Nhật Khang      | Hạ tầng và mạng             | Chuẩn bị 2 vm, setup host-only static ip, tailscale để làm việc remote. Chuẩn bị ứng dụng, MySQL. Gia cố ssh, tự động mount qua /etc/fstab, fail2ban, auditd và lynis. Viết cách tái tạo hệ thống (File README.md).                                                                                                                                                                |
| 23122012 | Lê Thái Ngọc           | Reverse proxy & bảo mật web | Cấu hình Nginx làm reverse proxy (app.happyrecipe.local & status.happyrecipe.local), triển khai HTTPS với SSL/TLS tự ký, thiết lập security headers, SELinux, firewalld và trust proxy cho backend Express.                                                                                                                                                                        |
| 24120401 | Trần Hùng Nhân         | Ứng dụng và systemd         | Triển khai Happy Recipe Backend; tạo system user happy; thiết lập shared uploads và quyền truy cập; quản lý biến môi trường qua /etc/ops-toolkit/happy-recipe.env; cấu hình happy-app.service chạy từ /opt/happy-recipe/current với EnvironmentFile, Restart=on-failure, journald và hardening; kiểm tra service, health, API đọc, tích hợp Nginx và cơ chế tự động khởi động lại. |
| 24120297 | Trần Lâm Nhật Duy      | CSDL & sao lưu              | Cấu hình thông tin đăng nhập MySQL. Xây dựng script backup.sh để sao lưu dữ liệu và script restore.sh để khôi phục dữ liệu. Thiết lập chính sách lưu trữ đối với các bản backup. Lập lịch chạy sao lưu định kỳ bằng cron.                                                                                                                                                          |
| 24120067 | Nguyễn Hồ Nguyên Khang | Bash Automation & cảnh báo  | Xây dựng bộ công cụ vận hành ops-toolkit tại /opt/ops-toolkit với menu CLI ops: deploy an toàn có rollback (Nginx, backend, frontend), health-check có cảnh báo email qua msmtp, xoay vòng log; menu gọi backup.sh/restore.sh của nhóm. Lập lịch health-check và xoay log bằng systemd timer. Các script dùng set -euo pipefail, trap ERR/EXIT, getopts, --help và qua shellcheck. |

## 1. Hướng đi của đồ án

### 1.1 Giới thiệu đề tài

Nhóm sẽ thực hiện triển khai một hệ thống web app an toàn, có khả deploy, sao lưu, khôi phục và tự động hóa.

### 1.2 Mục tiêu

Hệ thống được thiết kế bao gồm 2 thành phần chính. Một máy chủ `web-vm` đảm nhận việc cung cấp ứng dụng cho người dùng, xử lý các dử liệu, quản lý backup,... Trong khi một máy chủ thứ hai `backup-vm` đảm nhiệm tiếp nhận các thông tin được gửi từ `web-vm` với mục đích lưu trữ các bản sao của ứng dụng.
Mục tiêu chính của đồ án bao gồm:

- build và deploy ứng dụng thông qua bash script. Sử dụng Nginx làm reverse proxy, hỗ trợ nhiều virtual host với HTTPS sử dụng key tự sign.
- Backend được xây dựng bằng ExpressJS và được kết nối với MySQL thông qua localhost.
- Backend được deploy và quản lý thông qua systemd service và không sử dụng hard-coded env. Giúp khởi động ứng dụng đơn giản hơn và đảm bảo khả năng tự khởi động ghi gặp lỗi.
- Gia cố bảo mật hệ thống thông qua firewalld, gia cố SSH, fail2ban và auditd.
- Xây dựng bộ công cụ bash để deploy sản phẩm và hỗ trợ các chức năng backup ứng dụng, CSDL, tự động rollback ghi có lỗi và kiểm tra tình trạng hệ thống cùng với cơ chế thông báo qua email.
- Sử dụng crond và rsync để backup dữ liệu mỗi ngày.

### 1.3 Tech stack

| Thành phần      | Tech Stack            |
| --------------- | --------------------- |
| OS              | CentOS Stream 9       |
| VM              | Oracle VirtualBox     |
| Web server      | Nginx                 |
| Backend         | NodeJS + Express      |
| CSDL            | MySQL                 |
| quản lý service | systemd               |
| Firewall        | firewalld             |
| Bảo mật SSH     | SSH Key, fail2ban     |
| Audit           | auditd                |
| Sao lưu         | mysqldump, tar, rsync |

## 2. Bảng phân công thành viên

| MSSV     | Họ và Tên              | Phần đảm nhiệm              | Các mục đã thực hiện                                                                                                                                                                                                      |
| -------- | ---------------------- | --------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 23120050 | Nguyễn Nhật Khang      | Hạ tầng và mạng             | Chuẩn bị 2 vm, setup host-only static ip, tailscale để làm việc remote. Chuẩn bị ứng dụng, MySQL. Làm gía cố ssh, tự động mount qua /etc/fstab, fail2ban, auditd và lynis.                                                |
| 23122012 | Lê Thái Ngọc           | Reverse proxy & bảo mật web | Cấu hình Nginx làm reverse proxy, triển khai HTTPS với SSL/TLS tự ký, thiết lập security headers, SELinux, firewalld và trust proxy cho backend.                                                                          |
| 24120401 | Trần Hùng Nhân         | Ứng dụng và systemd         |                                                                                                                                                                                                                           |
| 24120297 | Trần Lâm Nhật Duy      | CSDL và sao lưu             | Cấu hình thông tin đăng nhập MySQL. Xây dựng script backup.sh để sao lưu dữ liệu và script restore.sh để khôi phục dữ liệu. Thiết lập chính sách lưu trữ đối với các bản backup. Lập lịch chạy sao lưu định kỳ bằng cron. |
| 24120067 | Nguyễn Hồ Nguyên Khang | Bash Automation & Cảnh báo  |                                                                                                                                                                                                                           |

## 3. Các bước tái tạo hệ thống

### 3.1 Chuẩn bị VM

- Đầu tiên ta tiến hành tải Oracle VirtualBox và đồng thời tải boot iso cho CentOS Stream 9.
- Trong giao diện của Oracle Virtual Box, tạo 2 VM sử dụng file boot iso vừa tải, đặt tên lần lượt là web-vm và boot-vm
- Khởi động 2 VM, với mỗi vm setup account admin gồm webadmin và backupadmin, tạo mật khẩu, vào giao diện mạng đặt tên host lần lượt là web-vm và backup-vm.
- Gọi `sudo dnf update` và `sudo dnf install epel-release` để sử dụng repo epel-release.
- Tải các package cần thiết như `node, npm`

### 3.2 Chuẩn bị mạng

- Tắt 2 VM sau khi đã tải xong. Tại File > Tools > Network của VirtualBox. Bấm tạo một Host-only Network. Tại máy host chạy `ip a`. Ta expect thấy một adapter với ip `192.168.56.1` .
- Về lại File > Tools > Machine Vào mục settings > Expert > Network của mỗi VM, tại adapter 1 chọn enable, attached to `Bridge Adapter`. tại adapter 2 chọn enabled, attached to `Host-only Adapter` với Name `vboxnet0`
- Khởi động lại 2 VM, gọi `ip a ` ta sẽ thấy có một adapter với tên `enp0s8`. tại web-vm ta gõ lệnh

```bash
sudo nmcli con add \
type ethernet \
ifname enp0s8 \
con-name host-only \
ipv4.method manual \
ipv4 addresses 192.168.56.100/24 \
ipv4.never-default yes \
ipv6.method disabled
```

- Với backup-vm, thay ip bằng `192.168.56.200/24`
- Chạy lệnh `sudo nmcli con up host-only` rồi kiểm tra bằng `ip a` để kiểm tra ip có match không. Thử gọi `ping 8.8.8.8` và `ping 192.168.56.1`

### 3.3 Chuẩn bị ổ đĩa

- Tắt backup-vm. Tại mục setting > storage chọn controller:SATA, add hard drive, Tại cửa số Selector, tạo một Virtual Hard Disk với kích thước 20GB, loại VDI.
- Bật backup-vm, ta gõ `lsblk` sẽ thấy ổ đĩa /dev/sdb. Chạy lệnh `sudo fdisk /dev/sdb` để tọa một partition mới. Chọn option n, p, chấp nhận các giá trị default và cuối cùng là w.
- Chạy lại lệnh `lsblk` ta thấy partition /dev/sdb1. Chạy lệnh `sudo mkfs.ext4 /dev/sdb1` để format thành ext4. Lúc này lệnh `lsblk` sẽ cho ta UUID của partition vừa tạo.
- Tạo một file mới tại /etc/fstab. Thêm dòng mới với <uuid> là UUID từ bước trên

```bash
UUID=<uuid> /srv/backup-target ext4 defaults 0 2
```

- Lưu file, tạo directory /srv/backup-target và chạy lênh `sudo mount -a`. Cuối cùng chạy `sudo systemctl daemon-reload`

### 3.4 Chuẩn bị Tailscale (optional cho nhiều người cùng làm)

- Tải tailscale theo hướng dẫn.
- Chạy `sudo tailscale up` và login sử dụng một email (VD: example@gmail.com).
- Sau khi login, đăng nhập vào admin panel, chọn Users > Invite external users. Gửi link cho các thành viên khác trong nhóm.
- Các thành viên tại tailscale về máy, login bằng gmail của họ và chọn sử dụng tailnet example@gmail.com
- Chạy `tailscale status` ta sẽ thấy danh sách các máy đang được connect. Ví dụ nếu web-vm có tailscale IP là 100.100.100.100 thì các thành viên có thể ssh thông qua IP đó.

### 3.5 Cài đặt firewalld

- Ta thêm một số port mà sẽ được dùng như sau. Bài của nhóm có sử dụng Node Exporter để monitor qua Prometheus từ máy host nhưng phần này là optional.

```bash
sudo firewalld-cmd --permanent --add-service=http
sudo firewalld-cmd --permanent --add-service=https
sudo firewalld-cmd --permanent --add-port=9100/tcp #optional for Node Exporter
sudo firewalld-cmd --reload
```

### 3.6 Gia cố SSH

**Lưu ý: Chỉ làm phần này sau ghi đã SSH thành công và sử dụng `ssh-copy-id` và verìfy đã đăng nhập được mà không cần dùng mật khẩu**

- Edit file /etc/ssh/sshd_config ta sẽ thay đổi các dòng sau đây

```bash
PermitRootLogin no
PasswordAuthentication no
AllowUsers webadmin # Thêm các users khác nếu có
MaxAuthTries 3
Banner /etc/issue.net
```

- Tạo /etc/issue.net. Trong đây ta có thể ghi các thông tin sẽ được hiển thị với người dùng đăng nhập thông qua SSH.
- Test config với `sudo sshd -t`. Nếu không có lỗi, ta áp dụng config mới thông qua `sudo systemctl reload sshd`

### 3.7 Cài đặt fail2ban

- Tải fail2ban thông qua `sudo dnf install fail2ban fail2ban-firewalld`
- Tạo file /etc/fail2ban/jail.local với setup sau:

```bash
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 3

[sshd]
enabled = true
backend = systemd
```

- Khởi động service với lệnh `sudo systemctl enable --now fail2ban`, và apply config qua `sudo fail2ban-client -t` và `sudo systemctl restart fail2ban`
- Chạy `sudo fail2ban-client status sshd` ta sẽ thấy jail ghi số lượng ip đã ban,...

### 3.8 Cài đặt auditd

- Tải auditd thông qua `sud dnf install audit`, enable qua `sudo systemctl enable --now auditd`.
- Tạo file /etc/audit/rules.d/identity.rules và thêm 2 dòng sau:

```bash
-w /etc/passwd -p rwa -k identity_files
-w /etc/shadow -p rwa -k identity_files
```

- Load với lệnh `sudo augenrules --load` và kiểm tra với `sudo auditctl -l`

### 3.10 Chuẩn bị CSDL

- Tải `sudo dnf install wget -y` sau đó là `sudo dnf install https://repo.mysql.com/mysql84-community-release-el9-4.noarch.rpm -y`
- Tiến hành tải mysql-server qua `sud dnf install mysql-community-server`
- Khởi động thông qua `sudo systemctl enable --now mysqld`
- Lấy mật khẩu root tạm qua `sudo grep 'temporary password' /var/log/mysqld.log`. Đăng nhập với tư cách root qua `mysql -u root -p` và đổi mật khẩu.

```sql
ALTER USER "root"@"localhost"
IDENTITY BY "MySQL1234!"; --Mật khẩu ví dụ
EXIT;
```

- Về lại terminal, ta gọi `sudo mysql_secure_installation` và làm theo các bước hướng dẫn.
- Ta tạo file /etc/my.cnf và ghi:

```bash
[mysqld]
mysqlx-bind-address = 127.0.0.1
mysqlx-port = 33060
bind-address = 127.0.0.1
```

- Áp dụng config mới qua `sud systemctl restart mysqld`
- Đăng nhập lại với `mysql -u root -p`, ta tiến hành tạo 1 DB:

```sql
CREATE DATABASE happy_recipe
CHARACTER SET utf8mb4
COLLATE utf8mb4_unicode_ci;

CREATE USER 'webadmin'@'localhost'
IDENTIFIED BY "HappyRecipe1234!"; -- Mật khẩu ví dụ

GRANT ALL PRIVILEGES ON happy_recipe.*
TO 'webadmin'@'localhost';

EXIT;
```

- Ta thử db thông qua `mysql -u webadmin -p -h 127.0.0.1 happy_recipe`

### 3.9 Chuẩn bị ứng dụng

- Vào mục /opt/ ta chạy `git clone https://github.com/NichikouGN/linux-class-deployment.git`
- Vào mục /opt/linux-class-deployment/ tại frontend và backend ta tiến hành gọi `npm install` để cài đặt các packages.
- Ta tạo một file .env tại với các nội dung sau:

```bash
DATABASE_URL="mysql://webadmin:HappyRecipe1234!@127.0.0.1:3306/happy_recipe"

DB_HOST=127.0.0.1
DB_USER=webadmin
DB_PASSWORD=HappyRecipe1234!

DB_PORT=3306
DB_NAME=happy_recipe

OPENAI_API_KEY=1234

JWT_SECRET=5734d82327fc77f766753e17d1181e57ac310c3480c0de342d071434191069fa
JWT_EXPIRES_IN=7d
```

- Ta chạy `node ./scripts/init-db.js`, `npx prisma db generate`. Đăng nhập lại vào mysql qua `mysql -u webadmin -p` và thử

```sql
USE happy_recipe;
SHOW TABLES;
```

- Nếu hiển thị 14 tables, setup đã hoàn thành.

### 3.10 Chuẩn bị Nginx

#### 3.10.1 Chuẩn bị HTTPS Certificate

- Tạo 2 directory /etc/pki/tls/certs và /etc/pki/tls/private nếu chưa có.
- Tạo một private key `sudo openssl genrsa -out /etc/pki/tls/private/happyrecipe.key 2048`
- Tạo certificate:

```bash
sudo openssl req -new -x509 \
  -key /etc/pki/tls/private/happyrecipe.key \
  -out /etc/pki/tls/certs/happyrecipe.crt \
  -days 365 \
  -sha256 \
  -subj "/C=VN/ST=HCMC/O=HappyRecipe/CN=web-vm" \
  -addext "subjectAltName=DNS:web-vm,IP:127.0.0.1, IP:192.168.56.100"

sudo chmod 600 /etc/pki/tls/private/happyrecipe.key
sudo chmod 644 /etc/pki/tls/certs/happyrecipe.crt
```

#### 3.10.2 Chuẩn bị nginx:

- Tạo file /etc/nginx/conf.d/happyrecipe.conf giống với [happyrecipe.conf](./web-vm/nginx/happyrecipe.conf)
- Test file với `sudo nginx -t` và áp dụng config mới với `sud systemctl reload nginx`

### 3.11 Chuẩn bị bộ công cụ bash

#### 3.11.1 Cài đặt bộ công cụ bash

- Ta tải directory ops-toolkit đã có trong phần nộp bài và chạy script `sudo install.sh`
- Tạo file /etc/ops-toolkit/mysql-admin.cnf:

```bash
[client]
user=root
password=Mysql1234!
host=127.0.0.1
```

- Và file /etc/ops-toolkit/mysql-backup.cnf:

```bash
[client]
user=webadmin
password=HappyRecipe1234!
host=127.0.0.1

```

- Tạo file /etc/ops-toolkit/ops.conf với nội dung tương tự với file [ops.conf](./web-vm/etc/ops-toolkit/ops.conf)
- Và chuyển file .env trong backend sang /etc/ops-toolkit/happy-recipe.env

#### 3.11.2 Tạo system user

- Tạo một system user "happy" với lệnh `user useradd --system --no-create-home --shell /sbin/nologin happy`

### 3.12 Sử dụng bộ công cụ bash cho deploy

- Vào thư mục /opt/linux-class-deployment/happy-recipe-frontend và tiến hành chạy lệnh `npm build`
- Chạy lệnh `ops` để mở bộ công cụ bash. chọn 4) Triển khai và c) frontend tĩnh. Khi được yêu cầu nhập vào đường dẫn tới directory /dist của frontend. Hệ thống sẽ tạo 1 directory /var/www/happy-recipe/
- Tại bộ công cụ bash chọn 4) Triển khai và b) backend. Nhập đường dẫn tới directory chứa mã nguồn backend. Công cụ sẽ tạo 1 directory /opt/happy-recipe

### 3.13 Tạo systemd

- Tạo file /etc/systemd/system/happy-app.service tương tự file [happy-recipe.service](./web-vm/systemd/happy-app.service)
- Reload lại config systemd qua lệnh `sudo systemctl daemon-reload`
- Khởi động service qua lệnh `sudo sytemctl enable --now happy-recipe.service`

### 3.14 Setup backup và cron

- Đưa directory web-vm/backup vào tại /opt/backup
- Tạo một file /etc/cron.d/backup tương tụ với file [backup](./web-vm/cron/backup)
- Refresh cron với lênh `sudo systemctl restart crond`
