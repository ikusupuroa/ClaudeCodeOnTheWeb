---
title: 第 4 章：24.04 沒有 ML-KEM，自己編譯 oqs-provider 能和 26.04 互通嗎
pubDate: 2026-12-17
summary: 在 Ubuntu 24.04 容器查證官方套件庫沒有 liboqs 與 oqs-provider，從原始碼編譯 liboqs 0.12.0 和 oqs-provider 0.8.0，用 OPENSSL_CONF 隔離載入，再連到 26.04 的 Nginx，確認能協商出 X25519MLKEM768。也順便記錄 24.04 與 26.04 之間的 SSH 實際協商出什麼。
tags:
  - Security
  - Ubuntu
  - LXD
  - PQC
  - OpenSSL
environment:
  - 宿主機：Ubuntu 26.04.1 LTS（Ubuntu Desktop）、LXD 6.10.3 LTS
  - Ubuntu 24.04.5 LTS（容器 pqc-2404）：OpenSSL 3.0.13、OpenSSH 9.6p1、curl 8.5.0
  - Ubuntu 26.04.1 LTS（容器 pqc-2604）：OpenSSL 3.5.5、OpenSSH 10.2p1、nginx 1.28.3
  - liboqs 0.12.0、oqs-provider 0.8.0（上游原始碼自行編譯）
references:
  - title: Accelerating Ubuntu’s post-quantum cryptography transition（Canonical Blog）
    url: https://canonical.com/blog/ubuntu-post-quantum-cryptography
  - title: Open Quantum Safe：oqs-provider
    url: https://github.com/open-quantum-safe/oqs-provider
  - title: Open Quantum Safe：liboqs
    url: https://github.com/open-quantum-safe/liboqs
---

## 前情提要

- **上一章完成了**：在 26.04 不裝外掛，確認 ML-DSA 簽章、SSH 的 `mlkem768x25519-sha256`，以及 Nginx 的 `X25519MLKEM768` 和 `SecP384r1MLKEM1024` 都能用。
- **這一章要處理**：很多機器還在 24.04，它的 OpenSSL 3.0.13 沒有 ML-KEM。我想知道，從上游自己編譯一個外掛（`oqs-provider`），24.04 能不能和 26.04 的 Nginx 協商出混合式群組。這個做法是過渡用的實驗，不是我建議放到正式環境的方式，原因寫在最後的小結。

## 實作筆記與畫面

### 先講兩個觀念

**OpenSSL 3 的 Provider（提供者）。** OpenSSL 3 把演算法拆成可抽換的模組。24.04 的 OpenSSL 3.0.13 只載入 `default` 這個 provider。

`oqs-provider` 是 Open Quantum Safe 專案做的外掛，載入後 OpenSSL 就多了後量子演算法。外掛不要寫進全系統共用的 `/etc/ssl/openssl.cnf`，設定一旦寫錯，`apt`、`curl` 這些依賴 OpenSSL 的工具可能都連不上 HTTPS。所以這一章改用環境變數 `OPENSSL_CONF` 指向另一份設定檔，只讓特定的指令載入外掛。

**OpenSSH 的 `sntrup761`。** 24.04 的 OpenSSH 9.6p1 有 `sntrup761x25519-sha512@openssh.com`，是較早的混合式金鑰交換，不是 NIST 的 ML-KEM。

### 步驟 1：建立 24.04 與 26.04 兩個容器

如果第 1 章的 `pqc-2404` 與 `pqc-2604` 還在，先 `lxc restore` 回 `clean-base`，再用 `lxc start` 啟動，可以略過這一步。要重建的話：

```bash
lxc project list
lxc launch ubuntu:24.04 pqc-2404
lxc launch ubuntu:26.04 pqc-2604
lxc exec pqc-2404 -- cloud-init status --wait
lxc exec pqc-2604 -- cloud-init status --wait
lxc snapshot pqc-2404 clean-base
lxc snapshot pqc-2604 clean-base
```

把兩個容器的 IPv4 存成變數：

```bash
lxc list pqc-
IP_2404=$(lxc list pqc-2404 -c 4 --format csv | awk '{print $1}')
IP_2604=$(lxc list pqc-2604 -c 4 --format csv | awk '{print $1}')
echo "pqc-2404 IPv4 = $IP_2404"
echo "pqc-2604 IPv4 = $IP_2604"
```

```text
pqc-2404 IPv4 = 192.0.2.20
pqc-2604 IPv4 = 192.0.2.21
```

### 步驟 2：不裝任何外掛，24.04 連 26.04 的 SSH 會用什麼

先比較兩邊 OpenSSH 的金鑰交換清單：

```bash
echo "=== pqc-2404 OpenSSH ==="
lxc exec pqc-2404 -- bash -c 'ssh -V; ssh -Q kex | grep -E "mlkem|sntrup|curve25519"'
echo "=== pqc-2604 OpenSSH ==="
lxc exec pqc-2604 -- bash -c 'ssh -V; ssh -Q kex | grep -E "mlkem|sntrup|curve25519"'
```

```text
=== pqc-2404 OpenSSH ===
curve25519-sha256
curve25519-sha256@libssh.org
sntrup761x25519-sha512@openssh.com
OpenSSH_9.6p1 Ubuntu-3ubuntu13.20, OpenSSL 3.0.13 30 Jan 2024
=== pqc-2604 OpenSSH ===
curve25519-sha256
curve25519-sha256@libssh.org
sntrup761x25519-sha512
sntrup761x25519-sha512@openssh.com
mlkem768x25519-sha256
OpenSSH_10.2p1 Ubuntu-2ubuntu3.8, OpenSSL 3.5.5 27 Jan 2026
```

接著從 24.04 連到 26.04。確認 26.04 的 sshd 有在跑，並在 24.04 產生測試用的 SSH 金鑰：

```bash
lxc exec pqc-2604 -- bash -c '
  systemctl is-active ssh || (apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y openssh-server && systemctl enable --now ssh)
'
lxc exec pqc-2404 -- su - ubuntu -c '
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  rm -f ~/.ssh/id_pqc_2404 ~/.ssh/id_pqc_2404.pub
  ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_pqc_2404 -C "pqc-2404-test"
'
```

透過宿主機把 24.04 的公鑰放進 26.04 的 `authorized_keys`，再用 `ssh -vv` 連線，只留下協商結果：

```bash
PUBKEY=$(lxc exec pqc-2404 -- cat /home/ubuntu/.ssh/id_pqc_2404.pub)
lxc exec pqc-2604 -- su - ubuntu -c "
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  printf '%s\n' '$PUBKEY' >> ~/.ssh/authorized_keys
  chmod 600 ~/.ssh/authorized_keys
"
lxc exec pqc-2404 -- su - ubuntu -c "
  ssh -vv -i ~/.ssh/id_pqc_2404 -o StrictHostKeyChecking=accept-new ubuntu@$IP_2604 'hostname && grep PRETTY_NAME /etc/os-release' 2>&1 | grep -E 'Local version string|Remote protocol version|kex: algorithm:|pqc-2604|PRETTY_NAME'
"
```

```text
debug1: Local version string SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13.20
debug1: Remote protocol version 2.0, remote software version OpenSSH_10.2p1 Ubuntu-2ubuntu3.8
debug1: kex: algorithm: sntrup761x25519-sha512@openssh.com
debug1: Sending command: hostname && grep PRETTY_NAME /etc/os-release
pqc-2604
PRETTY_NAME="Ubuntu 26.04.1 LTS"
```

24.04 連 26.04，協商出的是 `sntrup761x25519-sha512@openssh.com`，不是 `mlkem768x25519-sha256`。兩邊都沒有退回純傳統的 `curve25519-sha256`，但也不是 NIST 的 ML-KEM。下面編譯的 `oqs-provider` 是 OpenSSL 的模組，這一章我沒有嘗試用它去改 OpenSSH 的協商，所以 SSH 這一段的結果就是這樣。

### 步驟 3：查證官方套件庫沒有 liboqs，再從原始碼編譯

先在 24.04 看 OpenSSL 版本、目前載入的 provider，並查 `liboqs-dev` 有沒有收錄在套件庫：

```bash
lxc exec pqc-2404 -- bash -c '
  openssl version
  openssl list -providers
  apt-get update -qq
  apt-cache policy liboqs-dev
  apt-cache search liboqs
'
```

```text
OpenSSL 3.0.13 30 Jan 2024 (Library: OpenSSL 3.0.13 30 Jan 2024)
Providers:
  default
    name: OpenSSL Default Provider
    version: 3.0.13
    status: active
```

只有 `default` 一個 provider。`apt-cache policy liboqs-dev` 和 `apt-cache search liboqs` 都沒有輸出，指令回傳 0，表示 24.04 的套件庫查不到 `liboqs-dev`。所以 `liboqs` 和 `oqs-provider` 都要從原始碼編譯。

安裝編譯工具與 OpenSSL 開發標頭檔，這些都是 24.04 套件庫裡的套件：

```bash
lxc exec pqc-2404 -- bash -c '
  DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential cmake ninja-build libssl-dev git
'
```

從 GitHub 下載兩個專案的原始碼。我固定用 tag（`liboqs` 0.12.0、`oqs-provider` 0.8.0），不拉預設分支，因為兩個專案的版本要對得上，編譯結果才可重現。這兩個專案是第三方維護，不是 Canonical 的套件：

```bash
lxc exec pqc-2404 -- bash -c '
  mkdir -p /usr/local/src/oqs-build /opt/oqs/lib
  cd /usr/local/src/oqs-build
  git clone --depth 1 --branch 0.12.0 https://github.com/open-quantum-safe/liboqs.git
  git clone --depth 1 --branch 0.8.0 https://github.com/open-quantum-safe/oqs-provider.git
'
```

先編譯 `liboqs`，裝到獨立的 `/opt/oqs`，不動系統目錄。我用靜態函式庫加位置無關程式碼（`-DBUILD_SHARED_LIBS=OFF`、`-DCMAKE_POSITION_INDEPENDENT_CODE=ON`），這樣下一步編出來的 `oqsprovider.so` 會把 `liboqs` 包在裡面，不需要改系統的函式庫路徑：

```bash
lxc exec pqc-2404 -- bash -c '
  cd /usr/local/src/oqs-build/liboqs
  cmake -S . -B build -GNinja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/opt/oqs \
    -DBUILD_SHARED_LIBS=OFF \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON
  cmake --build build -j"$(nproc)"
  cmake --install build
'
```

再編譯 `oqs-provider`，用 `-Dliboqs_DIR` 和 `-DCMAKE_PREFIX_PATH` 指到剛裝好的 `liboqs`，編完把 `oqsprovider.so` 複製到 `/opt/oqs/lib/`：

```bash
lxc exec pqc-2404 -- bash -c '
  cd /usr/local/src/oqs-build/oqs-provider
  cmake -S . -B _build -GNinja \
    -DCMAKE_BUILD_TYPE=Release \
    -Dliboqs_DIR=/opt/oqs/lib/cmake/liboqs \
    -DCMAKE_PREFIX_PATH=/opt/oqs
  cmake --build _build -j"$(nproc)"
  cp _build/lib/oqsprovider.so /opt/oqs/lib/oqsprovider.so
  ls -lh /opt/oqs/lib/oqsprovider.so
  ldd /opt/oqs/lib/oqsprovider.so
'
```

```text
-- Found OpenSSL: /usr/lib/x86_64-linux-gnu/libcrypto.so (found suitable version "3.0.13", minimum required is "3.0")
-- liboqs found: Include dir at /opt/oqs/include;/opt/oqs/include/oqs (STATIC_LIBRARY)
-- Building commit ec1e843 in /usr/local/src/oqs-build/oqs-provider
[31/31] Linking C shared module lib/oqsprovider.so
-rwxr-xr-x 1 root root 8.9M Dec 12 16:09 /opt/oqs/lib/oqsprovider.so
	linux-vdso.so.1 (0x0000770ebe479000)
	libcrypto.so.3 => /lib/x86_64-linux-gnu/libcrypto.so.3 (0x0000770ebd600000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x0000770ebd200000)
	/lib64/ld-linux-x86-64.so.2 (0x0000770ebe47b000)
```

`oqsprovider.so` 只依賴系統的 `libcrypto.so.3` 和 `libc.so.6`，`liboqs` 已經包在 8.9 MB 的檔案裡。

### 步驟 4：用 OPENSSL_CONF 隔離載入 provider

建一份獨立的設定檔 `/tmp/oqs_openssl.cnf`，內容要同時啟用 `default`（保留 SHA-256、AES、X25519、RSA、ECDSA 這些基本演算法）和 `oqsprovider`，並用 `module` 指定完整路徑：

```bash
lxc exec pqc-2404 -- bash -c '
  cat > /tmp/oqs_openssl.cnf << "EOF"
openssl_conf = openssl_init

[openssl_init]
providers = provider_sect

[provider_sect]
default = default_sect
oqsprovider = oqsprovider_sect

[default_sect]
activate = 1

[oqsprovider_sect]
module = /opt/oqs/lib/oqsprovider.so
activate = 1
EOF
'
```

比較「沒設 `OPENSSL_CONF`」和「有設」兩種情況的 provider 清單，確認系統預設環境沒有被動到：

```bash
lxc exec pqc-2404 -- bash -c '
  echo "=== 預設系統 OpenSSL（未載入外掛） ==="
  openssl list -providers
  echo "=== 指定 OPENSSL_CONF=/tmp/oqs_openssl.cnf ==="
  OPENSSL_CONF=/tmp/oqs_openssl.cnf openssl list -providers
'
```

```text
=== 指定 OPENSSL_CONF=/tmp/oqs_openssl.cnf ===
Providers:
  default
    name: OpenSSL Default Provider
    version: 3.0.13
    status: active
  oqsprovider
    name: OpenSSL OQS Provider
    version: 0.8.0
    status: active
```

載入後，列出 `oqsprovider` 提供的 KEM 與簽章演算法：

```bash
lxc exec pqc-2404 -- bash -c '
  echo "=== KEM Algorithms (ML-KEM / X25519MLKEM768) ==="
  OPENSSL_CONF=/tmp/oqs_openssl.cnf openssl list -kem-algorithms -provider oqsprovider | grep -iE "mlkem|x25519"
  echo "=== Signature Algorithms (ML-DSA) ==="
  OPENSSL_CONF=/tmp/oqs_openssl.cnf openssl list -signature-algorithms -provider oqsprovider | grep -i "mldsa"
'
```

```text
=== KEM Algorithms (ML-KEM / X25519MLKEM768) ===
  mlkem512 @ oqsprovider
  mlkem768 @ oqsprovider
  X25519MLKEM768 @ oqsprovider
  SecP256r1MLKEM768 @ oqsprovider
  mlkem1024 @ oqsprovider
=== Signature Algorithms (ML-DSA) ===
  mldsa44 @ oqsprovider
  mldsa65 @ oqsprovider
  mldsa87 @ oqsprovider
```

24.04 的 OpenSSL 3.0.13 現在看得到 ML-KEM、`X25519MLKEM768` 和 ML-DSA 了，不過只限於有帶 `OPENSSL_CONF` 的那幾個指令。

### 步驟 5：跨容器連到 26.04 的 Nginx，確認協商結果

**先把 26.04 的 Nginx 準備好。** 在 `pqc-2604` 安裝 Nginx，產生一張 ECDSA 自簽憑證：

```bash
lxc exec pqc-2604 -- bash -c '
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y nginx
  mkdir -p /etc/nginx/ssl
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 30 -nodes -subj "/CN=pqc-2604" \
    -keyout /etc/nginx/ssl/pqc-2604.key \
    -out /etc/nginx/ssl/pqc-2604.crt
'
```

這次的設定多做兩件事。一是把 Nginx 的變數 `$ssl_protocol` 與 `$ssl_curve` 放進回應內容和一份專用的 access log。`$ssl_curve` 是伺服器端看到的協商群組，不用依賴用戶端工具有沒有印出群組名稱。二是 `ssl_ecdh_curve` 和上一章一樣：

```bash
lxc exec pqc-2604 -- bash -c '
  cat > /etc/nginx/conf.d/pqc_log.conf << "EOF"
log_format pqc_detail "$remote_addr [$time_local] \"$request\" $status proto=$ssl_protocol curve=$ssl_curve";
EOF
  cat > /etc/nginx/sites-available/pqc-oqs-test.conf << "EOF"
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name pqc-2604 _;

    ssl_certificate     /etc/nginx/ssl/pqc-2604.crt;
    ssl_certificate_key /etc/nginx/ssl/pqc-2604.key;

    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;

    access_log /var/log/nginx/pqc_oqs_access.log pqc_detail;

    location / {
        add_header X-TLS-Protocol $ssl_protocol always;
        add_header X-TLS-Curve    $ssl_curve always;
        default_type text/plain;
        return 200 "Server: pqc-2604 Nginx (Ubuntu 26.04)\nTLS-Protocol: $ssl_protocol\nTLS-Curve: $ssl_curve\n";
    }
}
EOF
  rm -f /etc/nginx/sites-enabled/default
  ln -sf /etc/nginx/sites-available/pqc-oqs-test.conf /etc/nginx/sites-enabled/pqc-oqs-test.conf
  nginx -t && systemctl restart nginx
'
```

**對照組：24.04 不載入外掛。** 從 `pqc-2404` 直接連，不設 `OPENSSL_CONF`：

```bash
lxc exec pqc-2404 -- bash -c "
  echo '=== s_client (無 oqs-provider) ==='
  openssl s_client -connect $IP_2604:443 -tls1_3 </dev/null 2>&1 | grep -E 'Protocol|Cipher|Server Temp Key|Negotiated TLS1.3 group'
  echo '=== curl (無 oqs-provider) ==='
  curl -sk --tlsv1.3 https://$IP_2604/
"
```

```text
=== s_client (無 oqs-provider) ===
Server Temp Key: X25519, 253 bits
New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384
=== curl (無 oqs-provider) ===
Server: pqc-2604 Nginx (Ubuntu 26.04)
TLS-Protocol: TLSv1.3
TLS-Curve: X25519
```

沒有外掛，24.04 只協商出傳統的 `X25519`，伺服器端看到的 `TLS-Curve` 也是 `X25519`。

**實驗組 A：帶 `OPENSSL_CONF` 的 `openssl s_client`。** 24.04 的 OpenSSL 3.0.13 `s_client` 搭配 `oqsprovider` 協商 `X25519MLKEM768` 時，不會印出 `Server Temp Key`，也沒有 OpenSSL 3.5 才有的 `Negotiated TLS1.3 group` 欄位。所以我改成送一個最簡單的 HTTP/1.1 請求（加 `-ign_eof`），從 Nginx 回傳的 `X-TLS-Curve` 看協商結果：

```bash
lxc exec pqc-2404 -- bash -c "
  printf 'GET / HTTP/1.1\r\nHost: pqc-2604\r\nConnection: close\r\n\r\n' | OPENSSL_CONF=/tmp/oqs_openssl.cnf openssl s_client -connect $IP_2604:443 -tls1_3 -groups X25519MLKEM768 -ign_eof 2>&1 | grep -E 'New, TLSv1.3|X-TLS-Curve|TLS-Curve'
"
```

```text
New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384
X-TLS-Curve: X25519MLKEM768
TLS-Curve: X25519MLKEM768
```

**實驗組 B：不改程式，只用環境變數。** 我想知道，如果某個程式沒辦法改 `-groups` 參數，只靠 `OPENSSL_CONF` 能不能升級。所以建第二份設定檔，在 `[openssl_init]` 加上 `ssl_conf = ssl_sect`，並在 `system_default` 指定 `Groups`。24.04 的 `curl` 8.5.0 動態連結系統的 `libssl.so.3`，我用它來測：

```bash
lxc exec pqc-2404 -- bash -c "
  cat > /tmp/oqs_tls_default.cnf << 'EOF'
openssl_conf = openssl_init

[openssl_init]
providers = provider_sect
ssl_conf = ssl_sect

[provider_sect]
default = default_sect
oqsprovider = oqsprovider_sect

[default_sect]
activate = 1

[oqsprovider_sect]
module = /opt/oqs/lib/oqsprovider.so
activate = 1

[ssl_sect]
system_default = system_default_sect

[system_default_sect]
MinProtocol = TLSv1.3
Groups = X25519MLKEM768:X25519:prime256v1
EOF
  ldd \"\$(command -v curl)\" | grep -E 'libssl|libcrypto'
  echo '=== curl 搭配 OPENSSL_CONF=/tmp/oqs_tls_default.cnf ==='
  OPENSSL_CONF=/tmp/oqs_tls_default.cnf curl -sk --tlsv1.3 https://$IP_2604/
"
```

```text
	libssl.so.3 => /lib/x86_64-linux-gnu/libssl.so.3 (0x0000798b02b56000)
	libcrypto.so.3 => /lib/x86_64-linux-gnu/libcrypto.so.3 (0x0000798b02600000)
=== curl 搭配 OPENSSL_CONF=/tmp/oqs_tls_default.cnf ===
Server: pqc-2604 Nginx (Ubuntu 26.04)
TLS-Protocol: TLSv1.3
TLS-Curve: X25519MLKEM768
```

`curl` 沒有重新編譯，只靠環境變數，就協商出 `X25519MLKEM768`。

**到伺服器端對答案。** 看 `pqc-2604` 的 Nginx access log，三筆請求依序是對照組、實驗組 A、實驗組 B：

```bash
lxc exec pqc-2604 -- cat /var/log/nginx/pqc_oqs_access.log
```

```text
192.0.2.20 [12/Dec/2026:16:10:49 +0000] "GET / HTTP/1.1" 200 proto=TLSv1.3 curve=X25519
192.0.2.20 [12/Dec/2026:16:10:49 +0000] "GET / HTTP/1.1" 200 proto=TLSv1.3 curve=X25519MLKEM768
192.0.2.20 [12/Dec/2026:16:10:49 +0000] "GET / HTTP/1.1" 200 proto=TLSv1.3 curve=X25519MLKEM768
```

### 步驟 6：清除環境

```bash
lxc delete --force pqc-2404 pqc-2604
lxc list pqc-
```

### 這一章的小結

- 24.04 不裝外掛，TLS 只協商出傳統的 `X25519`，SSH 連 26.04 協商出 `sntrup761x25519-sha512@openssh.com`。
- 24.04 的套件庫查不到 `liboqs-dev`，我從上游原始碼編譯 `liboqs` 0.12.0 與 `oqs-provider` 0.8.0，用 `OPENSSL_CONF` 載入後，24.04 的 `openssl` 與 `curl` 都能和 26.04 的 Nginx 協商出 `X25519MLKEM768`。
- 這個做法做得到，但維護成本高：這兩個元件不是 Ubuntu 套件庫提供的，不會跟著 `apt upgrade` 更新，上游有修補就得自己重新編譯、測試，再換到每一台機器。
- 如果環境有 FIPS 140-3 之類的合規要求，自編元件能不能用要先確認，這一章沒有處理這部分。
- 它只影響吃 `OPENSSL_CONF` 的 OpenSSL 程式，OpenSSH 沒有因此改變。

> **本站補充，未實測**：另一種過渡做法是在前面放一台 26.04 的 Nginx 當反向代理，由它對外提供混合式金鑰交換。這只保護「用戶端到代理」這一段，代理到後端若還是原本的連線，那一段不會有後量子保護。這個做法我沒有在這個系列裡實測。

下一章回到 26.04，處理另一個問題：伺服器憑證的私鑰放在硬碟上，能不能改成放進 HSM？
