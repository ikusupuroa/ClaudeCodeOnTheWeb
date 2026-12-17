---
title: 第 3 章：在 26.04 實測 ML-DSA 簽章、SSH 與 Nginx 的混合式金鑰交換
pubDate: 2026-12-17
summary: 在 Ubuntu 26.04 的兩個容器裡，不裝任何外掛，直接用 OpenSSL 3.5 產生 ML-DSA-65 與 ML-DSA-87 金鑰並簽章驗章，再用 ssh -vv 確認 SSH 協商出 mlkem768x25519-sha256，最後設定 Nginx，實測 X25519MLKEM768 與 SecP384r1MLKEM1024 兩個混合式群組。
tags:
  - Security
  - Ubuntu
  - LXD
  - PQC
  - Nginx
  - OpenSSH
environment:
  - 宿主機：Ubuntu 26.04.1 LTS（Ubuntu Desktop）、LXD 6.10.3 LTS
  - Ubuntu 26.04.1 LTS（容器 pqc-srv-2604、pqc-cli-2604）
  - OpenSSL 3.5.5（27 Jan 2026）、OpenSSH 10.2p1、nginx 1.28.3
references:
  - title: Accelerating Ubuntu’s post-quantum cryptography transition（Canonical Blog）
    url: https://canonical.com/blog/ubuntu-post-quantum-cryptography
  - title: nginx 文件：ngx_http_ssl_module
    url: https://nginx.org/en/docs/http/ngx_http_ssl_module.html
  - title: OpenSSL 3.5 文件：SSL_CONF_cmd（-groups、後量子 TLS 群組）
    url: https://docs.openssl.org/3.5/man3/SSL_CONF_cmd/
  - title: OpenSSL 3.5 文件：openssl-s_client
    url: https://docs.openssl.org/3.5/man1/openssl-s_client/
---

## 前情提要

- **上一章完成了**：盤點兩個容器的加密套件、服務與金鑰，知道 `sshd`、`curl`、`python3` 都用系統的 OpenSSL，SSH 主機金鑰仍是傳統演算法。
- **這一章要處理**：到 26.04 實際驗證三件事。一是 OpenSSL 3.5 的 ML-DSA 簽章能不能直接用，二是 SSH 連線實際協商出哪個金鑰交換演算法，三是 Nginx 的 TLS 1.3 能不能協商出混合式群組。

## 實作筆記與畫面

### 先講三個觀念

**NIST 安全等級 3 與等級 5。** `X25519MLKEM768` 和 `ML-DSA-65` 屬於等級 3；`SecP384r1MLKEM1024` 和 `ML-DSA-87` 屬於等級 5，對應 NSA 的 CNSA 2.0，金鑰與握手封包比較大，運算也比較重。這一章兩種都會測。

**為什麼憑證還是用 ECDSA。** 「現在先錄、之後再解」的風險在金鑰交換，所以這一章先把金鑰交換換成混合式。憑證簽章這一章沿用 ECDSA `prime256v1`，這樣現有的作業系統和瀏覽器信任鏈不用動。純 ML-DSA 的憑證鏈留到第 6 章。

**跟本站另一篇筆記的關係。** 本站已經有一篇〈[在 Ubuntu 26.04 的 Nginx 驗證 TLS 1.3 混合式後量子金鑰交換](../../ubuntu-pqc-nginx-hybrid-key-exchange/)〉。那一篇開兩個服務，一個同時接受傳統與混合式，一個只接受混合式，再看舊用戶端會不會被擋下來。

這一章的 Nginx 只開一個服務，改用 `ssl_ecdh_curve` 設定，重點是同時測等級 3 與等級 5 兩個混合式群組。兩種寫法在各自的實驗裡都協商成功。想看「只接受混合式時，傳統用戶端連不上」的結果，請看那一篇。

### 步驟 1：建立伺服器與用戶端兩個容器

指令都在宿主機執行。如果還沒初始化 LXD，先照第 1 章做。這次兩個容器都用 26.04：

```bash
lxc project list
lxc launch ubuntu:26.04 pqc-srv-2604
lxc launch ubuntu:26.04 pqc-cli-2604
lxc exec pqc-srv-2604 -- cloud-init status --wait
lxc exec pqc-cli-2604 -- cloud-init status --wait
lxc snapshot pqc-srv-2604 clean-base
lxc snapshot pqc-cli-2604 clean-base
```

看狀態，並把伺服器的 IPv4 存成變數 `SRV_IP`，後面連線測試會用到：

```bash
lxc list pqc-
SRV_IP=$(lxc list pqc-srv-2604 -c 4 --format csv | awk '{print $1}')
echo "pqc-srv-2604 IPv4 = $SRV_IP"
```

```text
pqc-srv-2604 IPv4 = 192.0.2.10
```

如果之後換了新的終端機視窗，要重新執行一次 `SRV_IP=...` 那行，變數才會存在。

### 步驟 2：用 OpenSSL 產生 ML-DSA 金鑰、簽章、驗章

26.04 的 OpenSSL 3.5 內建 ML-DSA，不用裝任何外掛。我在 `pqc-srv-2604` 建一個暫存目錄，先確認版本與演算法：

```bash
lxc exec pqc-srv-2604 -- bash -c '
  mkdir -p /tmp/mldsa-lab
  openssl version
  openssl list -signature-algorithms | grep -i "ML-DSA"
'
```

產生 `ML-DSA-65` 與 `ML-DSA-87` 的私鑰，再從私鑰匯出公鑰：

```bash
lxc exec pqc-srv-2604 -- bash -c '
  cd /tmp/mldsa-lab
  openssl genpkey -algorithm ML-DSA-65 -out mldsa65_priv.pem
  openssl pkey -in mldsa65_priv.pem -pubout -out mldsa65_pub.pem

  openssl genpkey -algorithm ML-DSA-87 -out mldsa87_priv.pem
  openssl pkey -in mldsa87_priv.pem -pubout -out mldsa87_pub.pem

  ls -lh mldsa*.pem
'
```

建一個測試檔，分別用兩把私鑰簽章。ML-DSA 是直接對整個訊息簽章，所以我用 `-in` 指定實際的檔案：

```bash
lxc exec pqc-srv-2604 -- bash -c '
  cd /tmp/mldsa-lab
  printf "Ubuntu 26.04 LTS Native PQC ML-DSA Test Payload\n" > message.txt
  openssl pkeyutl -sign -inkey mldsa65_priv.pem -in message.txt -out message_65.sig
  openssl pkeyutl -sign -inkey mldsa87_priv.pem -in message.txt -out message_87.sig
  ls -lh message.txt message_*.sig
'
```

用公鑰驗章：

```bash
lxc exec pqc-srv-2604 -- bash -c '
  cd /tmp/mldsa-lab
  echo "=== Verify ML-DSA-65 ==="
  openssl pkeyutl -verify -pubin -inkey mldsa65_pub.pem -sigfile message_65.sig -in message.txt
  echo "=== Verify ML-DSA-87 ==="
  openssl pkeyutl -verify -pubin -inkey mldsa87_pub.pem -sigfile message_87.sig -in message.txt
'
```

我也試了竄改檔案內容（只把一個字母改成大寫），確認驗章會失敗：

```bash
lxc exec pqc-srv-2604 -- bash -c '
  cd /tmp/mldsa-lab
  printf "Ubuntu 26.04 LTS Native PQC ML-DSA Test PayloAd\n" > message_tampered.txt
  openssl pkeyutl -verify -pubin -inkey mldsa65_pub.pem -sigfile message_65.sig -in message_tampered.txt || echo "[預期結果] 檔案遭竄改，ML-DSA 驗章失敗"
'
```

輸出如下：

```text
OpenSSL 3.5.5 27 Jan 2026 (Library: OpenSSL 3.5.5 27 Jan 2026)
  { 2.16.840.1.101.3.4.3.17, id-ml-dsa-44, ML-DSA-44, MLDSA44 } @ default
  { 2.16.840.1.101.3.4.3.18, id-ml-dsa-65, ML-DSA-65, MLDSA65 } @ default
  { 2.16.840.1.101.3.4.3.19, id-ml-dsa-87, ML-DSA-87, MLDSA87 } @ default
-rw------- 1 root root 5.5K Dec 12 15:15 mldsa65_priv.pem
-rw-r--r-- 1 root root 2.7K Dec 12 15:15 mldsa65_pub.pem
-rw------- 1 root root 6.7K Dec 12 15:15 mldsa87_priv.pem
-rw-r--r-- 1 root root 3.6K Dec 12 15:15 mldsa87_pub.pem
-rw-r--r-- 1 root root   48 Dec 12 15:15 message.txt
-rw-r--r-- 1 root root 3.3K Dec 12 15:15 message_65.sig
-rw-r--r-- 1 root root 4.6K Dec 12 15:15 message_87.sig
=== Verify ML-DSA-65 ===
Signature Verified Successfully
=== Verify ML-DSA-87 ===
Signature Verified Successfully
Signature Verification Failure
[預期結果] 檔案遭竄改，ML-DSA 驗章失敗
40B7CDA6CF700000:error:030000EA:digital envelope routines:EVP_DigestVerify:provider signature failure:../crypto/evp/m_sigver.c:779:ML-DSA-65 digest_verify:
```

一份 48 bytes 的檔案，簽章就有 3.3 KB（ML-DSA-65）和 4.6 KB（ML-DSA-87），比傳統的 ECDSA 簽章大很多。第 6 章會把這個大小差異放到憑證鏈、CRL 和 OCSP 裡量。

### 步驟 3：確認 SSH 實際協商出 mlkem768x25519-sha256

26.04 的 OpenSSH 10.2p1 預設就把 `mlkem768x25519-sha256` 放在金鑰交換清單的第一位。先看 `pqc-srv-2604` 的 sshd 實際載入的設定，以及服務有沒有在跑：

```bash
lxc exec pqc-srv-2604 -- bash -c '
  sshd -V 2>&1 | head -n 2
  sshd -T | grep -i "^kexalgorithms"
  systemctl is-active ssh
'
```

```text
OpenSSH_10.2p1 Ubuntu-2ubuntu3.8, OpenSSL 3.5.5 27 Jan 2026
kexalgorithms mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521
active
```

清單第一個就是 `mlkem768x25519-sha256`，後面保留 `sntrup761` 和傳統演算法。接著要從用戶端連進伺服器。我在 `pqc-cli-2604` 的 `ubuntu` 使用者產生一組沒有密碼的測試用 SSH 金鑰。這組金鑰只用來登入，我要看的是連線一開始的「金鑰交換」：

```bash
lxc exec pqc-cli-2604 -- su - ubuntu -c '
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_pqc_test -C "pqc-cli-2604-test"
'
```

把用戶端的公鑰放進伺服器的 `authorized_keys`，並設好權限：

```bash
PUBKEY=$(lxc exec pqc-cli-2604 -- cat /home/ubuntu/.ssh/id_pqc_test.pub)
lxc exec pqc-srv-2604 -- bash -c "
  mkdir -p /home/ubuntu/.ssh
  printf '%s\n' '$PUBKEY' > /home/ubuntu/.ssh/authorized_keys
  chmod 700 /home/ubuntu/.ssh
  chmod 600 /home/ubuntu/.ssh/authorized_keys
  chown -R ubuntu:ubuntu /home/ubuntu/.ssh
"
```

用 `ssh -vv` 連線並印出除錯訊息，再用 `grep` 只留下版本和金鑰交換相關的幾行：

```bash
lxc exec pqc-cli-2604 -- su - ubuntu -c "
  ssh -vv -o BatchMode=yes -o StrictHostKeyChecking=accept-new -i ~/.ssh/id_pqc_test ubuntu@$SRV_IP 'hostname && grep PRETTY_NAME /etc/os-release' 2>&1 | grep -E 'OpenSSH_|kex: algorithm:|pqc-srv-2604|PRETTY_NAME'
"
```

```text
debug1: OpenSSH_10.2p1 Ubuntu-2ubuntu3.8, OpenSSL 3.5.5 27 Jan 2026
debug1: Local version string SSH-2.0-OpenSSH_10.2p1 Ubuntu-2ubuntu3.8
debug1: Remote protocol version 2.0, remote software version OpenSSH_10.2p1 Ubuntu-2ubuntu3.8
debug1: compat_banner: match: OpenSSH_10.2p1 Ubuntu-2ubuntu3.8 pat OpenSSH* compat 0x04000000
debug1: kex: algorithm: mlkem768x25519-sha256
debug1: Sending command: hostname && grep PRETTY_NAME /etc/os-release
pqc-srv-2604
PRETTY_NAME="Ubuntu 26.04.1 LTS"
```

`debug1: kex: algorithm: mlkem768x25519-sha256` 這一行就是證據：我沒有改任何 SSH 設定，兩端自己協商出了混合式金鑰交換。

### 步驟 4：設定 Nginx，實測兩個混合式群組

**安裝 Nginx。** 在伺服器容器安裝 `nginx`，確認套件來源是 `main`，也確認它動態連結系統的 `libssl.so.3`：

```bash
lxc exec pqc-srv-2604 -- bash -c '
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y nginx
  apt-cache policy nginx | grep -E "Installed:|Candidate:|http"
  ldd /usr/sbin/nginx | grep -E "libssl|libcrypto"
'
```

```text
  Installed: 1.28.3-2ubuntu1.14
  Candidate: 1.28.3-2ubuntu1.14
        500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
        500 http://security.ubuntu.com/ubuntu resolute-security/main amd64 Packages
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
	libssl.so.3 => /usr/lib/x86_64-linux-gnu/libssl.so.3 (0x000073635ba43000)
	libcrypto.so.3 => /usr/lib/x86_64-linux-gnu/libcrypto.so.3 (0x000073635b400000)
```

**建立憑證。** 產生一張 365 天有效的 ECDSA `prime256v1` 自簽憑證，SAN 放容器名稱和 IP：

```bash
lxc exec pqc-srv-2604 -- bash -c "
  mkdir -p /etc/nginx/ssl
  openssl req -x509 -nodes -days 365 \
    -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -keyout /etc/nginx/ssl/pqc-srv.key \
    -out /etc/nginx/ssl/pqc-srv.crt \
    -subj '/CN=pqc-srv-2604' \
    -addext 'subjectAltName=DNS:pqc-srv-2604,IP:$SRV_IP'
  chmod 600 /etc/nginx/ssl/pqc-srv.key
"
```

**寫設定。** 關鍵是兩行：

- `ssl_protocols TLSv1.3;`：只開 TLS 1.3，這兩個混合式群組只在 TLS 1.3 使用。
- `ssl_ecdh_curve`：群組清單把等級 3 的 `X25519MLKEM768` 放在最前面，接著是等級 5 的 `SecP384r1MLKEM1024`，後面保留傳統的 `X25519` 和 `prime256v1`，讓只支援傳統曲線的用戶端還能連上。

```bash
lxc exec pqc-srv-2604 -- bash -c '
  cat > /etc/nginx/sites-available/pqc-tls.conf << "EOF"
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name pqc-srv-2604 _;

    ssl_certificate     /etc/nginx/ssl/pqc-srv.crt;
    ssl_certificate_key /etc/nginx/ssl/pqc-srv.key;

    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;

    location / {
        default_type text/plain;
        return 200 "Ubuntu 26.04 Nginx PQC TLS 1.3 OK\n";
    }
}
EOF
  ln -sf /etc/nginx/sites-available/pqc-tls.conf /etc/nginx/sites-enabled/pqc-tls.conf
  nginx -t && systemctl restart nginx
'
```

```text
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
```

> **本站補充，未實測**：很多舊的 TLS 設定範本會寫死 `ssl_ecdh_curve secp384r1;` 或 `ssl_ecdh_curve X25519:prime256v1;`。這類設定只列出傳統曲線，群組清單裡沒有混合式群組，伺服器就不會協商出混合式金鑰交換，網站看起來正常，卻沒有後量子保護。我沒有實際把設定改成這樣來驗證。

在自己的主機上，可以先檢查有沒有這類寫法：

```bash
sudo nginx -T 2>/dev/null | grep -n "ssl_ecdh_curve"
```

找到的話，把 `X25519MLKEM768` 加進清單，再用上面的 `openssl s_client` 確認實際協商出的群組。

**從用戶端測試。** 先用 `curl` 確認 HTTPS 能回應：

```bash
lxc exec pqc-cli-2604 -- bash -c "
  command -v curl >/dev/null || (apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y curl)
  curl -sk --tlsv1.3 https://$SRV_IP/
"
```

測試 A 指定 `X25519MLKEM768`（等級 3）：

```bash
lxc exec pqc-cli-2604 -- bash -c "
  openssl s_client -connect $SRV_IP:443 -tls1_3 -groups X25519MLKEM768 </dev/null 2>&1 | grep -E 'Protocol|Cipher|Negotiated TLS1.3 group|Server public key'
"
```

測試 B 指定 `SecP384r1MLKEM1024`（等級 5）：

```bash
lxc exec pqc-cli-2604 -- bash -c "
  openssl s_client -connect $SRV_IP:443 -tls1_3 -groups SecP384r1MLKEM1024 </dev/null 2>&1 | grep -E 'Protocol|Cipher|Negotiated TLS1.3 group|Server public key'
"
```

輸出：

```text
=== curl test ===
Ubuntu 26.04 Nginx PQC TLS 1.3 OK
=== Test A: X25519MLKEM768 (Level 3) ===
Negotiated TLS1.3 group: X25519MLKEM768
New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384
Protocol: TLSv1.3
Server public key is 256 bit
=== Test B: SecP384r1MLKEM1024 (CNSA 2.0 Level 5) ===
Negotiated TLS1.3 group: SecP384r1MLKEM1024
New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384
Protocol: TLSv1.3
Server public key is 256 bit
```

兩個測試的協商結果和我指定的群組一樣。`Server public key is 256 bit` 是憑證的 ECDSA 公鑰，印證了上面說的：金鑰交換已經是混合式，憑證還是傳統的。

### 步驟 5：清除環境

```bash
lxc delete --force pqc-srv-2604 pqc-cli-2604
lxc list pqc-
```

### 這一章的小結

| 項目 | 結果 |
| --- | --- |
| ML-DSA-65、ML-DSA-87 | 不用外掛就能產生金鑰、簽章、驗章；竄改檔案後驗章失敗。簽章大小 3.3 KB 與 4.6 KB |
| SSH | 沒改設定，`ssh -vv` 顯示協商出 `mlkem768x25519-sha256` |
| Nginx TLS 1.3 | 設定 `ssl_ecdh_curve` 後，`X25519MLKEM768` 與 `SecP384r1MLKEM1024` 都協商成功 |
| 憑證 | 仍是 ECDSA `prime256v1`，這一章沒有碰簽章遷移 |

26.04 的實驗到這裡算完整。下一章回頭看 24.04：它沒有 ML-KEM，能不能靠外掛和 26.04 互通？
