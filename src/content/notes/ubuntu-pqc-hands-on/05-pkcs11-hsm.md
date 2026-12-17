---
title: 第 5 章：Nginx 的私鑰不放硬碟，改放進 SoftHSM2（PKCS#11）
pubDate: 2026-12-17
summary: 在 Ubuntu 26.04 用 SoftHSM2 模擬 HSM，產生不能匯出的 ECDSA 私鑰，再透過 pkcs11-provider、p11-kit 和 URI-in-PEM 指標檔，讓 Nginx 1.28.3 用 HSM 裡的私鑰簽章，同時維持 TLS 1.3 的 X25519MLKEM768 混合式金鑰交換。也記錄 www-data 權限與 systemd 環境變數兩個容易踩到的地方。
tags:
  - Security
  - Ubuntu
  - LXD
  - PQC
  - Nginx
  - PKCS#11
environment:
  - 宿主機：Ubuntu 26.04.1 LTS（Ubuntu Desktop）、LXD 6.10.3 LTS
  - Ubuntu 26.04.1 LTS（容器 pqc-hsm-2604、pqc-cli-2604）
  - OpenSSL 3.5.5、nginx 1.28.3、p11-kit 0.26.2、softhsm2 2.6.1、pkcs11-provider 1.2.0、opensc 0.27.0~rc1
references:
  - title: Accelerating Ubuntu’s post-quantum cryptography transition（Canonical Blog）
    url: https://canonical.com/blog/ubuntu-post-quantum-cryptography
  - title: nginx 文件：ngx_http_ssl_module（ssl_certificate_key）
    url: https://nginx.org/en/docs/http/ngx_http_ssl_module.html
  - title: pkcs11-provider 文件：provider-pkcs11(7)
    url: https://github.com/latchset/pkcs11-provider/blob/main/docs/provider-pkcs11.7.md
  - title: p11-kit 設定說明
    url: https://p11-glue.github.io/p11-glue/doc/p11-kit/config.html
---

## 前情提要

- **上一章完成了**：在 24.04 從原始碼編譯 `liboqs` 與 `oqs-provider`，用 `OPENSSL_CONF` 載入，讓 24.04 能和 26.04 的 Nginx 協商 `X25519MLKEM768`。
- **這一章要處理**：到目前為止，Nginx 的私鑰都是放在 `/etc/nginx/ssl/` 的檔案。這一章把它換成放進 HSM，讓私鑰不在硬碟上，同時保留 TLS 1.3 的混合式金鑰交換。

## 實作筆記與畫面

### 先講四個觀念

**私鑰不落地。** 私鑰檔放在硬碟上，只要有人讀到檔案，或從備份、快照裡拿到，就能拿去冒充你的網站。**PKCS#11** 是跟密碼模組溝通的標準介面，搭配 **HSM**（Hardware Security Module，硬體安全模組）之後，應用程式只把「要簽章的資料」交給 HSM，HSM 簽完回傳，私鑰本身不會離開模組。

**這一章用 SoftHSM2 模擬 HSM。** SoftHSM2 是用軟體實作的 PKCS#11 模組，Token（相當於 HSM 裡的一個獨立儲存區）存在硬碟的 `/var/lib/softhsm/tokens/`，沒有硬體防竄改的保護，只適合學習流程。這一章 HSM 裡放的是 ECDSA `prime256v1` 金鑰，後量子保護仍然由 Nginx 的 TLS 1.3 `X25519MLKEM768` 負責。我沒有測 SoftHSM2 能不能放後量子的金鑰。

**OpenSSL 3.5 要用 `pkcs11-provider`。** 舊的做法是 ENGINE，在 26.04 的套件庫裡仍有 `libengine-pkcs11-openssl`（`Universe`），但這次沒有安裝它。OpenSSL 3 之後的做法是 Provider，也就是 `pkcs11-provider`，再由 `p11-kit` 當統一的轉接層，以後換成別家的 HSM，只要換 `p11-kit` 登錄的模組，OpenSSL 的設定不用動。

**URI-in-PEM 指標檔。** Nginx 的 `ssl_certificate_key` 要的是一個 PEM 檔案路徑。`pkcs11-provider` 可以產生一個開頭是 `-----BEGIN PKCS#11 PROVIDER URI-----` 的小檔案，裡面只有指向 HSM 金鑰的 `pkcs11:` 位址，沒有任何私鑰資料。Nginx 照常把這個檔案交給 OpenSSL，`pkcs11-provider` 看到標頭就轉去找 HSM 簽章。

`ssl_certificate_key` 也可以直接寫 `store:pkcs11:...`。依 Nginx 文件，`store:scheme:id` 這種寫法從 1.29.0 才支援，26.04 的 Nginx 是 1.28.3，所以這一章用 URI-in-PEM 指標檔。

### 步驟 1：建立兩個容器

```bash
lxc project list
lxc launch ubuntu:26.04 pqc-hsm-2604
lxc launch ubuntu:26.04 pqc-cli-2604
lxc exec pqc-hsm-2604 -- cloud-init status --wait
lxc exec pqc-cli-2604 -- cloud-init status --wait
lxc snapshot pqc-hsm-2604 clean-base
lxc snapshot pqc-cli-2604 clean-base
```

把伺服器容器的 IPv4 存成變數：

```bash
lxc list pqc-
HSM_IP=$(lxc list pqc-hsm-2604 -c 4 --format csv | awk '{print $1}')
echo "pqc-hsm-2604 IPv4 = $HSM_IP"
```

```text
pqc-hsm-2604 IPv4 = 192.0.2.30
```

### 步驟 2：安裝套件，確認來源與函式庫

在 `pqc-hsm-2604` 安裝 PKCS#11 相關套件，在 `pqc-cli-2604` 確認測試工具：

```bash
lxc exec pqc-hsm-2604 -- bash -c "
  apt-get update &&
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    softhsm2 pkcs11-provider opensc p11-kit p11-kit-modules nginx openssl
"
lxc exec pqc-cli-2604 -- bash -c "
  apt-get update &&
  DEBIAN_FRONTEND=noninteractive apt-get install -y openssl curl
"
```

確認各套件的版本、屬於 `Main` 還是 `Universe`，以及三個關鍵的 `.so` 檔案在不在：

```bash
lxc exec pqc-hsm-2604 -- bash -c "
  apt-cache policy nginx openssl p11-kit softhsm2 pkcs11-provider opensc libengine-pkcs11-openssl | grep -E '^[a-z0-9-]+:|Installed:|Candidate:|archive.ubuntu.com'
  ls -l \
    /usr/lib/x86_64-linux-gnu/ossl-modules/pkcs11.so \
    /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so \
    /usr/lib/x86_64-linux-gnu/softhsm/libsofthsm2.so
"
```

```text
nginx:
  Installed: 1.28.3-2ubuntu1.14
        500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
openssl:
  Installed: 3.5.5-1ubuntu3.8
        500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
p11-kit:
  Installed: 0.26.2-2
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
softhsm2:
  Installed: 2.6.1-3
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
pkcs11-provider:
  Installed: 1.2.0-1
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
opensc:
  Installed: 0.27.0~rc1-1
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
libengine-pkcs11-openssl:
  Installed: (none)
  Candidate: 0.4.18-1
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
-rw-r--r-- 1 root root 577824 Feb 19  2026 /usr/lib/x86_64-linux-gnu/ossl-modules/pkcs11.so
lrwxrwxrwx 1 root root     19 Feb 21  2026 /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so -> libp11-kit.so.0.4.8
-rw-r--r-- 1 root root 941088 Jul  9  2025 /usr/lib/x86_64-linux-gnu/softhsm/libsofthsm2.so
```

`nginx`、`openssl`、`p11-kit` 在 `main`，`softhsm2`、`pkcs11-provider`、`opensc` 在 `universe`。舊的 `libengine-pkcs11-openssl` 在 `universe`，沒有安裝。

`softhsm2` 安裝時會在 `/usr/share/p11-kit/modules/softhsm2.module` 登錄模組，用 `p11-kit list-modules` 確認 `p11-kit` 看得到它。輸出裡還有 `p11-kit-trust`、`opensc-pkcs11` 等其他模組，我只留下 `softhsm2` 的部分：

```bash
lxc exec pqc-hsm-2604 -- bash -c "
  cat /usr/share/p11-kit/modules/softhsm2.module
  p11-kit list-modules | grep -A 5 -E 'softhsm|module:'
"
```

```text
# This file describes how to load the pk11 module
# See: http://p11-glue.freedesktop.org/doc/p11-kit/config.html

module: /usr/lib/x86_64-linux-gnu/softhsm/libsofthsm2.so
module: softhsm2
    path: /usr/lib/x86_64-linux-gnu/softhsm/libsofthsm2.so
    uri: pkcs11:library-description=Implementation%20of%20PKCS11;library-manufacturer=SoftHSM
    library-description: Implementation of PKCS11
    library-manufacturer: SoftHSM
    library-version: 2.6
```

### 步驟 3：初始化 Token，產生不能匯出的金鑰

PIN 不要直接寫在指令裡。先在宿主機用 `read` 輸入，之後用變數帶進容器，這樣 PIN 不會留在 shell 的歷史紀錄。這是學習用的環境，`pkcs11-tool` 的 `--pin` 參數在執行期間仍然看得到，正式環境要用別的方式：

```bash
read -rsp "User PIN: " USER_PIN; echo
read -rsp "SO PIN: " SO_PIN; echo
```

`User PIN` 是平常登入 Token 用的，`SO PIN`（Security Officer PIN）是管理員用的，只在初始化時使用。把 User PIN 存進一個權限受限的檔案，再確認 SoftHSM2 的 Token 存放目錄：

```bash
lxc exec pqc-hsm-2604 --env USER_PIN="$USER_PIN" -- bash -c '
  mkdir -p /etc/nginx/ssl
  printf "%s" "$USER_PIN" > /etc/nginx/ssl/pin.txt
  cat /etc/softhsm/softhsm2.conf
'
```

```text
# SoftHSM v2 configuration file

directories.tokendir = /var/lib/softhsm/tokens/
objectstore.backend = file

# ERROR, WARNING, INFO, DEBUG
log.level = ERROR

# If CKF_REMOVABLE_DEVICE flag should be set
slots.removable = false

# Enable and disable PKCS#11 mechanisms using slots.mechanisms.
slots.mechanisms = ALL

# If the library should reset the state on fork
library.reset_on_fork = false
```

初始化一個名叫 `pqc-nginx-token` 的 Token，並確認它掛載成功：

```bash
lxc exec pqc-hsm-2604 --env USER_PIN="$USER_PIN" --env SO_PIN="$SO_PIN" -- bash -c '
  softhsm2-util --init-token --free --label "pqc-nginx-token" --so-pin "$SO_PIN" --pin "$USER_PIN"
  softhsm2-util --show-slots
'
```

輸出裡有 Token 的序號等識別資訊，我只留下重點，序號與 slot 編號都遮起來：

```text
Slot 0 has a free/uninitialized token.
The token has been initialized and is reassigned to slot <已遮蔽>
    Token info:
        Manufacturer ID:  SoftHSM project
        Model:            SoftHSM v2
        Serial number:    <已遮蔽>
        Initialized:      yes
        User PIN init.:   yes
        Label:            pqc-nginx-token
```

在 Token 裡直接產生 ECDSA `prime256v1` 金鑰對。因為是在 Token 裡產生，又沒有開 `CKA_EXTRACTABLE`（可匯出）屬性，私鑰從一開始就沒有接觸過檔案系統：

```bash
lxc exec pqc-hsm-2604 --env USER_PIN="$USER_PIN" -- bash -c '
  pkcs11-tool --module /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so \
    --token-label "pqc-nginx-token" \
    --login --pin "$USER_PIN" \
    --keypairgen --key-type EC:prime256v1 \
    --id 01 --label "pqc-nginx-ecdsa"
  pkcs11-tool --module /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so \
    --token-label "pqc-nginx-token" \
    --login --pin "$USER_PIN" \
    --list-objects
'
```

第二個指令的輸出會再列一次金鑰物件，下面只留下一份，也省略了公鑰的 `EC_POINT` 那一行：

```text
Key pair generated:
Private Key Object; EC
  label:      pqc-nginx-ecdsa
  ID:         01
  Usage:      decrypt, sign, signRecover, unwrap, derive
  Access:     sensitive, always sensitive, never extractable, local
  uri:        pkcs11:model=SoftHSM%20v2;manufacturer=SoftHSM%20project;serial=<已遮蔽>;token=pqc-nginx-token;id=%01;object=pqc-nginx-ecdsa;type=private
Public Key Object; EC  EC_POINT 256 bits
  EC_PARAMS:  06082a8648ce3d030107 ("prime256v1" OID:"1.2.840.10045.3.1.7")
  label:      pqc-nginx-ecdsa
  ID:         01
  Usage:      encrypt, verify, verifyRecover, wrap, derive
  Access:     local
  uri:        pkcs11:model=SoftHSM%20v2;manufacturer=SoftHSM%20project;serial=<已遮蔽>;token=pqc-nginx-token;id=%01;object=pqc-nginx-ecdsa;type=public
```

私鑰的 `Access` 欄位是 `sensitive, always sensitive, never extractable`，確認這把金鑰標成不能匯出。為了眼見為憑，我再試著強行把私鑰讀出來：

```bash
lxc exec pqc-hsm-2604 --env USER_PIN="$USER_PIN" -- bash -c '
  pkcs11-tool --module /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so \
    --token-label "pqc-nginx-token" \
    --login --pin "$USER_PIN" \
    --read-object --type privkey --label "pqc-nginx-ecdsa"
'
```

```text
sorry, reading private keys not (yet) supported
```

`pkcs11-tool`（OpenSC 0.27.0）直接拒絕讀取私鑰。

### 步驟 4：處理 www-data 的權限

Token 初始化和金鑰產生都是用 `root` 做的，但 Nginx 的 worker 行程預設是以 `www-data` 身分執行。`pkcs11-provider` 要能讀 Token 目錄和 PIN 檔，所以 `www-data` 需要權限。不先處理的話，會遇到 `nginx -t` 通過、服務卻起不來的狀況。

把 `www-data` 加入 `softhsm` 群組，調整 Token 目錄與 PIN 檔的群組和權限：

```bash
lxc exec pqc-hsm-2604 -- bash -c "
  usermod -aG softhsm www-data
  chgrp -R softhsm /var/lib/softhsm/tokens
  chmod -R 2770 /var/lib/softhsm/tokens
  chown root:www-data /etc/nginx/ssl/pin.txt
  chmod 0640 /etc/nginx/ssl/pin.txt
  id www-data
  ls -ld /var/lib/softhsm/tokens /etc/nginx/ssl/pin.txt
"
```

```text
uid=33(www-data) gid=33(www-data) groups=33(www-data),986(softhsm)
-rw-r----- 1 root www-data    6 Dec 12 16:47 /etc/nginx/ssl/pin.txt
drwxrws--- 3 root softhsm  4096 Dec 12 16:47 /var/lib/softhsm/tokens
```

### 步驟 5：設定 OpenSSL 的 pkcs11 provider

建一份獨立的 OpenSSL 設定檔 `/etc/ssl/openssl-pkcs11.cnf`，不動系統預設的 `/etc/ssl/openssl.cnf`，避免 `apt` 這類無關的工具也去初始化 SoftHSM2。設定檔同時啟用 `default` 和 `pkcs11` 兩個 provider，`pkcs11` 區段的四個參數：

- `pkcs11-module-path`：指向 `p11-kit-proxy.so`，統一透過 `p11-kit` 找 HSM。
- `pkcs11-module-token-pin`：從 `file:/etc/nginx/ssl/pin.txt` 讀 User PIN，這樣重新啟動 Nginx 時不用有人輸入。
- `pkcs11-module-encode-provider-uri-to-pem = true`：讓 `openssl pkey` 能把不可匯出的金鑰輸出成 URI-in-PEM 指標檔。
- `pkcs11-module-quirks = no-deinit`：作用見設定檔下面的說明。

```bash
lxc exec pqc-hsm-2604 -- bash -c "cat <<'EOF' > /etc/ssl/openssl-pkcs11.cnf
openssl_conf = openssl_init
config_diagnostics = 1

[openssl_init]
providers = provider_sect

[provider_sect]
default = default_sect
pkcs11 = pkcs11_sect

[default_sect]
activate = 1

[pkcs11_sect]
module = /usr/lib/x86_64-linux-gnu/ossl-modules/pkcs11.so
pkcs11-module-path = /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so
pkcs11-module-token-pin = file:/etc/nginx/ssl/pin.txt
pkcs11-module-encode-provider-uri-to-pem = true
pkcs11-module-quirks = no-deinit
activate = 1
EOF
chmod 0644 /etc/ssl/openssl-pkcs11.cnf
"
```

`pkcs11-module-quirks = no-deinit` 的作用，依 pkcs11-provider 的文件，是讓 OpenSSL 結束時不對這個 provider 做 deinit，副作用是可能有記憶體洩漏。整個實驗都是帶著這一行跑完的，我沒有拿掉它做比較。

用 `OPENSSL_CONF` 指向這份設定，確認 `pkcs11` provider 載入成功，並且能用標準的 PKCS#11 URI 找到 Token 裡的金鑰：

```bash
lxc exec pqc-hsm-2604 -- bash -c "
  OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf openssl list -providers
  OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf openssl pkey \
    -in 'pkcs11:token=pqc-nginx-token;object=pqc-nginx-ecdsa;type=private' \
    -noout -text
"
```

```text
Providers:
  default
    name: OpenSSL Default Provider
    version: 3.5.5
    status: active
  pkcs11
    name: PKCS#11 Provider
    version: 1.2.0
    status: active
PKCS11 EC Private Key (256 bits)
[Can't export and print private key data]
URI pkcs11:model=SoftHSM%20v2;manufacturer=SoftHSM%20project;serial=<已遮蔽>;token=pqc-nginx-token;id=%01;object=pqc-nginx-ecdsa;type=private
```

`[Can't export and print private key data]`，OpenSSL 認得這把金鑰，但印不出私鑰內容。

### 步驟 6：產生 URI-in-PEM 指標檔，用 HSM 的私鑰簽發憑證

用 `openssl pkey` 把這把金鑰輸出成指標檔。同時測一下：不載入 `pkcs11-provider`（用系統預設的 OpenSSL 設定）去讀這個檔案，應該讀不出來，這樣可以證明檔案裡沒有私鑰：

```bash
lxc exec pqc-hsm-2604 -- bash -c "
  OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf openssl pkey \
    -in 'pkcs11:token=pqc-nginx-token;object=pqc-nginx-ecdsa;type=private' \
    -out /etc/nginx/ssl/pqc-hsm-key.pem
  chown root:www-data /etc/nginx/ssl/pqc-hsm-key.pem
  chmod 0640 /etc/nginx/ssl/pqc-hsm-key.pem
  cat /etc/nginx/ssl/pqc-hsm-key.pem
  echo '--- 未載入 pkcs11-provider 解析測試（預期失敗）---'
  openssl pkey -in /etc/nginx/ssl/pqc-hsm-key.pem -noout 2>&1 || echo '[預期結果] 無 pkcs11-provider 無法解析 URI-in-PEM，檔案內無私鑰本體'
"
```

指標檔的內容是 Base64 編碼的 `pkcs11:` 位址，裡面含有 Token 的序號，所以我把內容遮起來：

```text
-----BEGIN PKCS#11 PROVIDER URI-----
<已遮蔽>
-----END PKCS#11 PROVIDER URI-----
--- 未載入 pkcs11-provider 解析測試（預期失敗）---
Could not find private key of key from /etc/nginx/ssl/pqc-hsm-key.pem
...
[預期結果] 無 pkcs11-provider 無法解析 URI-in-PEM，檔案內無私鑰本體
```

沒有 `pkcs11-provider` 就讀不出這個檔案，檔案本身沒有私鑰（中間的 `...` 是我省略的幾行 OpenSSL 錯誤訊息）。

接著用 `openssl req -new -x509`，`-key` 指向這個指標檔，讓 OpenSSL 透過 `pkcs11-provider` 請 SoftHSM2 用裡面的私鑰做自簽。SAN 放容器名稱和 IP：

```bash
lxc exec pqc-hsm-2604 -- bash -c '
  HSM_LOCAL_IP=$(hostname -I | cut -d" " -f1)
  OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf openssl req -new -x509 -days 30 \
    -key /etc/nginx/ssl/pqc-hsm-key.pem \
    -out /etc/nginx/ssl/pqc-hsm-cert.pem \
    -subj "/CN=pqc-hsm-2604" \
    -addext "subjectAltName=DNS:pqc-hsm-2604,IP:${HSM_LOCAL_IP}"
  openssl x509 -in /etc/nginx/ssl/pqc-hsm-cert.pem -noout -subject -ext subjectAltName -text | grep -E "Subject:|DNS:|IP Address:|Public Key Algorithm:|ASN1 OID:"
'
```

```text
    DNS:pqc-hsm-2604, IP Address:192.0.2.30
        Subject: CN=pqc-hsm-2604
            Public Key Algorithm: id-ecPublicKey
                DNS:pqc-hsm-2604, IP Address:192.0.2.30
```

### 步驟 7：設定 Nginx，並用 systemd drop-in 注入環境變數

寫一個 Nginx 站台，`ssl_certificate_key` 指向 URI-in-PEM 指標檔，`ssl_ecdh_curve` 和前面章節一樣，同時放混合式與傳統群組：

```bash
lxc exec pqc-hsm-2604 -- bash -c "cat <<'EOF' > /etc/nginx/sites-available/pqc-hsm
server {
    listen 443 ssl;
    server_name pqc-hsm-2604;

    ssl_certificate     /etc/nginx/ssl/pqc-hsm-cert.pem;
    ssl_certificate_key /etc/nginx/ssl/pqc-hsm-key.pem;

    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;
    ssl_prefer_server_ciphers off;

    location / {
        default_type text/plain;
        return 200 'Ubuntu 26.04 Nginx 1.28.3 + PKCS#11 HSM + X25519MLKEM768 OK\n';
    }
}
EOF
rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/pqc-hsm /etc/nginx/sites-enabled/pqc-hsm
"
```

先在手動帶 `OPENSSL_CONF` 的 shell 裡測設定語法：

```bash
lxc exec pqc-hsm-2604 -- bash -c "
  OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf SOFTHSM2_CONF=/etc/softhsm/softhsm2.conf nginx -t
"
```

這裡有個陷阱：在 SSH 或終端機裡手動 `export OPENSSL_CONF=...` 再跑 `nginx -t` 會通過，但 `systemctl restart nginx` 時，`systemd` 用乾淨的環境啟動服務，手動設的環境變數不會帶進去，服務就起不來。所以要用 drop-in 設定檔，把環境變數寫進 `nginx.service`：

```bash
lxc exec pqc-hsm-2604 -- bash -c "
  mkdir -p /etc/systemd/system/nginx.service.d
  cat <<'EOF' > /etc/systemd/system/nginx.service.d/pkcs11.conf
[Service]
Environment=\"OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf\"
Environment=\"SOFTHSM2_CONF=/etc/softhsm/softhsm2.conf\"
EOF
  systemctl daemon-reload
  systemctl restart nginx
  systemctl is-active nginx
  systemctl show nginx --property=Environment
"
```

```text
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
active
Environment=OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf SOFTHSM2_CONF=/etc/softhsm/softhsm2.conf
```

### 步驟 8：從用戶端驗證，再做一個反向測試

從 `pqc-cli-2604` 連到 `pqc-hsm-2604`，先用 `curl` 看回應，再用 `openssl s_client` 指定 `X25519MLKEM768`，同時看金鑰交換和憑證簽章：

```bash
HSM_IP=$(lxc list pqc-hsm-2604 -c 4 --format csv | awk '{print $1}')
lxc exec pqc-cli-2604 -- bash -c "
  echo '=== curl HTTPS 回應測試 ==='
  curl -ks https://$HSM_IP/
  echo '=== OpenSSL s_client 混合式群組交涉測試 ==='
  openssl s_client -connect $HSM_IP:443 -tls1_3 -groups X25519MLKEM768 </dev/null 2>&1 \
    | grep -E 'Protocol|Cipher|Negotiated TLS1.3 group|Peer signature type|Server public key'
"
```

```text
=== curl HTTPS 回應測試 ===
Ubuntu 26.04 Nginx 1.28.3 + PKCS#11 HSM + X25519MLKEM768 OK
=== OpenSSL s_client 混合式群組交涉測試 ===
Peer signature type: ecdsa_secp256r1_sha256
Negotiated TLS1.3 group: X25519MLKEM768
New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384
Protocol: TLSv1.3
Server public key is 256 bit
```

金鑰交換是 `X25519MLKEM768`，簽章是 `ecdsa_secp256r1_sha256`，而簽章用的私鑰在 HSM 裡。

我還想確認 Nginx 真的是靠 HSM 簽章，不是偷偷從別的地方拿了金鑰。反向測試是暫時把 PIN 檔改名，讓 `pkcs11-provider` 登入不了 Token，再重啟 Nginx，預期會失敗，然後馬上復原：

```bash
lxc exec pqc-hsm-2604 -- bash -c "
  mv /etc/nginx/ssl/pin.txt /etc/nginx/ssl/pin.txt.bak
  systemctl restart nginx 2>&1 || echo '[預期結果] 缺乏 Token PIN 無法存取 HSM，Nginx 啟動失敗'
  mv /etc/nginx/ssl/pin.txt.bak /etc/nginx/ssl/pin.txt
  systemctl restart nginx
  systemctl is-active nginx
"
```

```text
Job for nginx.service failed because the control process exited with error code.
See "systemctl status nginx.service" and "journalctl -xeu nginx.service" for details.
[預期結果] 缺乏 Token PIN 無法存取 HSM，Nginx 啟動失敗
active
```

PIN 檔不見，Nginx 就起不來；復原後恢復正常。

### 步驟 9：清除環境

```bash
lxc delete --force pqc-hsm-2604 pqc-cli-2604
lxc list pqc-
```

### 這一章的小結

- Token 裡的 ECDSA 私鑰標成 `never extractable`，用 `pkcs11-tool` 讀不出來。硬碟上只有一個 URI-in-PEM 指標檔，沒有私鑰內容，沒有 `pkcs11-provider` 就讀不了。
- Nginx 1.28.3 用這個指標檔，TLS 1.3 協商出 `X25519MLKEM768`，憑證簽章是 ECDSA，簽章動作在 HSM 裡完成。
- 兩個容易踩到的地方：`www-data` 要有 Token 目錄與 PIN 檔的權限；環境變數要寫在 `systemd` 的 drop-in，不能只靠手動 `export`。
- PIN 檔本身也要保護。這個實驗把 User PIN 放在 `root:www-data`、權限 `0640` 的檔案裡，拿到 `root` 權限的人還是讀得到它。

> **本站補充，未實測**：如果之後換成實體 HSM，依這個架構（URI-in-PEM、`pkcs11-provider`、`p11-kit`）的分工，應該只要換 `p11-kit` 登錄的模組，並在新的 HSM 裡用相同的 Token 與金鑰標籤產生金鑰，再重新產生指標檔，Nginx 的設定不用改。我沒有實體 HSM，這一點只是從架構推出來的，沒有驗證過。

SoftHSM2 的 Token 在硬碟上，備份就是複製 `/var/lib/softhsm/tokens/`，沒有硬體防竄改的保護，這只適合實驗。下一章是系列的最後一章，回到憑證本身：如果憑證的簽章也換成 ML-DSA，憑證鏈、CRL 與 OCSP 會變大多少？
