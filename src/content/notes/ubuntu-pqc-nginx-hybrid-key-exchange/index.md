---
title: 在 Ubuntu 26.04 的 Nginx 驗證 TLS 1.3 混合式後量子金鑰交換
pubDate: 2026-12-09
summary: 在 Ubuntu 26.04 的 LXD 容器裡，用 Nginx 開兩個 TLS 1.3 服務，一個同時接受傳統與混合式群組，一個只接受 X25519MLKEM768，再用 openssl s_client 實際連線，看協商結果。
tags:
  - Security
  - Nginx
  - TLS
  - Ubuntu
environment:
  - Ubuntu 26.04.1 LTS（LXD 容器 pqc-lab）
  - OpenSSL 3.5.5（27 Jan 2026）
  - nginx 1.28.3（Ubuntu 套件）
references:
  - title: Accelerating Ubuntu’s post-quantum cryptography transition（Canonical Blog）
    url: https://canonical.com/blog/ubuntu-post-quantum-cryptography
  - title: nginx 文件：ngx_http_ssl_module 的 ssl_conf_command
    url: https://nginx.org/en/docs/http/ngx_http_ssl_module.html#ssl_conf_command
  - title: OpenSSL 3.5 文件：SSL_CONF_cmd（-groups、後量子 TLS 群組）
    url: https://docs.openssl.org/3.5/man3/SSL_CONF_cmd/
  - title: OpenSSL 3.5 文件：openssl-s_client
    url: https://docs.openssl.org/3.5/man1/openssl-s_client/
---

## 探討議題

後量子密碼學（post-quantum cryptography，PQC）的討論常停在路線圖：哪一年要換什麼演算法。我讀完 Canonical 的文章（本站導讀：[〈Ubuntu 後量子密碼學轉換〉](../../articles/ubuntu-post-quantum-cryptography-transition/)）之後，最想知道的是很具體的一件事：**我自己架的 Web 服務，連線時到底有沒有用到混合式金鑰交換？**

設定檔裡寫了群組，不代表客戶端實際協商出來的就是那個群組。另一個疑問是相容性：如果伺服器只接受混合式群組，只會傳統 X25519 的舊客戶端會怎麼樣？

這篇筆記用 Ubuntu 26.04 上的 OpenSSL 3.5.5 與 Nginx 做小實驗：

- 先確認系統的 OpenSSL 有沒有 `X25519MLKEM768` 這個混合式群組（X25519 加上 ML-KEM-768）。
- Nginx 開兩個 TLS 1.3 服務：8443 同時接受混合式與傳統 X25519（相容模式），8444 只接受混合式。
- 用 `openssl s_client` 分別指定傳統與混合式群組去連，對照協商結果。

這次只在同一個容器裡用 `127.0.0.1` 連線，沒有測外部客戶端。

## 實作筆記與畫面

### 步驟 1：建立 26.04 容器

在宿主機建立 Ubuntu 26.04 的 LXD 容器，確認版本後進入容器：

```bash
lxc launch ubuntu:26.04 pqc-lab
lxc exec pqc-lab -- cat /etc/os-release
lxc exec pqc-lab -- bash
```

![在宿主機建立 pqc-lab 容器，os-release 顯示 Ubuntu 26.04.1 LTS，再進入容器](./images/00-os-release.png)

`/etc/os-release` 顯示 `PRETTY_NAME="Ubuntu 26.04.1 LTS"`，代號 Resolute Raccoon。後面的指令都在容器內以 root 執行。

### 步驟 2：安裝 Nginx，確認 OpenSSL 與 Nginx 版本，以及混合式群組

先用 apt 安裝 Nginx：

```bash
apt install nginx
```

再確認版本與群組：

```bash
openssl version
openssl list -tls1_3 -tls-groups | grep -i X25519MLKEM768
nginx -v
```

![OpenSSL 3.5.5、nginx 1.28.3，群組清單中標出 X25519MLKEM768](./images/01-versions.png)

OpenSSL 是 3.5.5，Nginx 是 1.28.3。TLS 1.3 的群組清單裡，除了 `MLKEM512`、`MLKEM768`、`MLKEM1024`，還有 `SecP256r1MLKEM768`、`X25519MLKEM768` 和 `SecP384r1MLKEM1024` 三個混合式群組。OpenSSL 3.5 的官方文件說明，3.5 起新增了這三個 ML-KEM 群組與三個混合式 ECDH 群組，混合式群組的 CPU 成本和對應的 ECDH 群組相近，但金鑰交換的訊息會大很多。`grep` 找的是 `X25519MLKEM768`，整份清單是一行，所以整行都會印出來，紅字標的是比對到的位置。

### 步驟 3：建立測試用憑證

這個實驗用 P-256 的自簽憑證，有效 7 天，SAN 是 `pqc.test`。私鑰放在權限 700 的目錄，並先設 `umask 077`：

```bash
install -d -m 700 /etc/nginx/pqc-lab
umask 077
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
  -noenc -days 7 -subj '/CN=pqc.test' \
  -addext 'subjectAltName=DNS:pqc.test' \
  -keyout /etc/nginx/pqc-lab/server.key \
  -out /etc/nginx/pqc-lab/server.crt
```

![建立目錄、設定 umask，並簽發 P-256 自簽憑證](./images/02-cert.png)

### 步驟 4：設定兩個 TLS 1.3 服務

Nginx 的 `ssl_conf_command` 可以把 OpenSSL 的設定指令直接傳給 OpenSSL，支援 OpenSSL 1.0.2 以上，從 1.19.4 版開始提供。OpenSSL 的 `Groups` 設定用來指定支援的群組：對客戶端，這些群組會放進 supported groups 延伸送給伺服器；對伺服器，則用來決定要使用哪個群組。兩個 `server` 區塊都只監聽 `127.0.0.1`，只開 TLS 1.3，差別在 `ssl_conf_command Groups`：

- **8443（相容模式）**：`X25519MLKEM768:X25519`，混合式與傳統 X25519 都接受。
- **8444（只接受混合式）**：`X25519MLKEM768`。

```bash
cat > /etc/nginx/conf.d/pqc-lab.conf <<'EOF'
server {
    listen 127.0.0.1:8443 ssl;
    server_name pqc.test;
    ssl_protocols TLSv1.3;
    ssl_certificate /etc/nginx/pqc-lab/server.crt;
    ssl_certificate_key /etc/nginx/pqc-lab/server.key;
    ssl_conf_command Groups X25519MLKEM768:X25519;
    location / { return 200 "PQC lab: compatibility mode\n"; }
}

server {
    listen 127.0.0.1:8444 ssl;
    server_name pqc.test;
    ssl_protocols TLSv1.3;
    ssl_certificate /etc/nginx/pqc-lab/server.crt;
    ssl_certificate_key /etc/nginx/pqc-lab/server.key;
    ssl_conf_command Groups X25519MLKEM768;
    location / { return 200 "PQC lab: hybrid only\n"; }
}
EOF
```

先檢查設定，沒問題再重新啟動 Nginx：

```bash
nginx -t
systemctl restart nginx
```

```text
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
```

![寫入兩個 server 區塊，nginx -t 通過後重新啟動](./images/03-nginx-conf.png)

### 步驟 5：用 openssl s_client 對照四種組合

建立放結果的資料夾。每次連線都用 `-groups` 指定客戶端提供的群組，並用 `tee` 把輸出存成檔案：

```bash
mkdir -p ~/pqc-lab
```

**8443、客戶端只提供傳統 X25519**

```bash
openssl s_client -connect 127.0.0.1:8443 \
  -servername pqc.test -tls1_3 -groups X25519 \
  -CAfile /etc/nginx/pqc-lab/server.crt \
  -verify_hostname pqc.test -verify_return_error \
  -brief </dev/null 2>&1 | tee ~/pqc-lab/8443-classical.txt
```

```text
Connecting to 127.0.0.1
CONNECTION ESTABLISHED
Protocol version: TLSv1.3
Ciphersuite: TLS_AES_256_GCM_SHA384
Peer certificate: CN=pqc.test
Hash used: SHA256
Signature type: ecdsa_secp256r1_sha256
Verification: OK
Verified peername: pqc.test
Peer Temp Key: X25519, 253 bits
DONE
```

![8443 以 X25519 連線成功，輸出的是 Peer Temp Key: X25519, 253 bits](./images/04-8443-classical.png)

相容模式接受傳統客戶端。這次輸出裡沒有 `Negotiated TLS1.3 group` 這一行，金鑰交換的資訊顯示在 `Peer Temp Key`。

**8443、客戶端提供混合式群組**

```bash
openssl s_client -connect 127.0.0.1:8443 \
  -servername pqc.test -tls1_3 -groups X25519MLKEM768 \
  -CAfile /etc/nginx/pqc-lab/server.crt \
  -verify_hostname pqc.test -verify_return_error \
  -brief </dev/null 2>&1 | tee ~/pqc-lab/8443-hybrid.txt
```

```text
Connecting to 127.0.0.1
CONNECTION ESTABLISHED
Protocol version: TLSv1.3
Ciphersuite: TLS_AES_256_GCM_SHA384
Peer certificate: CN=pqc.test
Hash used: SHA256
Signature type: ecdsa_secp256r1_sha256
Verification: OK
Verified peername: pqc.test
Negotiated TLS1.3 group: X25519MLKEM768
DONE
```

![8443 以 X25519MLKEM768 連線，協商出 X25519MLKEM768](./images/05-8443-hybrid.png)

同一個服務，客戶端換成混合式群組之後，協商結果是 `X25519MLKEM768`。

**8444、客戶端只提供傳統 X25519**

```bash
openssl s_client -connect 127.0.0.1:8444 \
  -servername pqc.test -tls1_3 -groups X25519 \
  -CAfile /etc/nginx/pqc-lab/server.crt \
  -verify_hostname pqc.test -verify_return_error \
  -brief </dev/null 2>&1 | tee ~/pqc-lab/8444-classical.txt
```

```text
Connecting to 127.0.0.1
40B7C5772A780000:error:0A000410:SSL routines:ssl3_read_bytes:ssl/tls alert handshake failure:../ssl/record/rec_layer_s3.c:918:SSL alert number 40
```

![8444 以 X25519 連線失敗，出現 SSL alert number 40](./images/06-8444-classical-fail.png)

只接受混合式的服務，不接受只提供傳統 X25519 的客戶端，握手失敗，回報 `SSL alert number 40`（handshake failure）。

**8444、客戶端提供混合式群組**

```bash
openssl s_client -connect 127.0.0.1:8444 \
  -servername pqc.test -tls1_3 -groups X25519MLKEM768 \
  -CAfile /etc/nginx/pqc-lab/server.crt \
  -verify_hostname pqc.test -verify_return_error \
  -brief </dev/null 2>&1 | tee ~/pqc-lab/8444-hybrid.txt
```

```text
Connecting to 127.0.0.1
CONNECTION ESTABLISHED
Protocol version: TLSv1.3
Ciphersuite: TLS_AES_256_GCM_SHA384
Peer certificate: CN=pqc.test
Hash used: SHA256
Signature type: ecdsa_secp256r1_sha256
Verification: OK
Verified peername: pqc.test
Negotiated TLS1.3 group: X25519MLKEM768
DONE
```

![8444 以 X25519MLKEM768 連線成功，協商出 X25519MLKEM768](./images/07-8444-hybrid.png)

### 結果整理

| 服務 | 客戶端提供的群組 | 結果 |
| --- | --- | --- |
| 8443（相容模式） | `X25519` | 連線成功，`Peer Temp Key: X25519, 253 bits` |
| 8443（相容模式） | `X25519MLKEM768` | 連線成功，`Negotiated TLS1.3 group: X25519MLKEM768` |
| 8444（只接受混合式） | `X25519` | 握手失敗，`SSL alert number 40` |
| 8444（只接受混合式） | `X25519MLKEM768` | 連線成功，`Negotiated TLS1.3 group: X25519MLKEM768` |

### 我的觀察

- **驗證混合式，看協商結果，不是只看設定檔。** 判斷依據是 `openssl s_client` 輸出的 `Negotiated TLS1.3 group`，客戶端指定什麼群組、伺服器允許什麼群組，兩邊都要對得上才會是 `X25519MLKEM768`。
- **憑證簽章仍是傳統演算法。** 四次連線的 `Signature type` 都是 `ecdsa_secp256r1_sha256`，因為這次的憑證是 P-256 ECDSA。這個實驗只驗證金鑰交換，沒有碰到憑證簽章。
- **只接受混合式的服務，傳統客戶端會連不上。** 8444 的失敗就是例子。服務要不要這樣設定，得先知道連進來的客戶端有哪些，這次實驗沒有涵蓋這部分。
