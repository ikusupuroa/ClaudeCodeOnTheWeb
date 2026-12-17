---
title: 第 2 章：盤點系統用了哪些加密元件（CBOM）
pubDate: 2026-12-17
summary: 後量子密碼學要先知道自己有什麼。這一章用 dpkg-query、ldd、ss、ssh-keygen 手動盤點加密套件、服務與金鑰，再用 nmap 和 testssl 掃一個本機 TLS 端點，最後用 Python 腳本在 24.04 與 26.04 兩個容器各產生一份 CBOM 報告。
tags:
  - Security
  - Ubuntu
  - LXD
  - PQC
  - CBOM
environment:
  - 宿主機：Ubuntu 26.04.1 LTS（Ubuntu Desktop）、LXD 6.10.3 LTS
  - Ubuntu 24.04.5 LTS（容器 pqc-2404）：OpenSSL 3.0.13、Python 3.12.3
  - Ubuntu 26.04.1 LTS（容器 pqc-2604）：OpenSSL 3.5.5、Python 3.14.4、testssl.sh 3.2.2、nmap 7.98
references:
  - title: Accelerating Ubuntu’s post-quantum cryptography transition（Canonical Blog）
    url: https://canonical.com/blog/ubuntu-post-quantum-cryptography
---

## 前情提要

- **上一章完成了**：用 LXD 建好 `pqc-2404` 與 `pqc-2604` 兩個容器，各拍一張 `clean-base` 快照，並確認 24.04 沒有 ML-KEM 與 ML-DSA，26.04 有。
- **這一章要處理**：知道系統支援哪些演算法還不夠，還要知道**這台機器上實際有哪些程式、金鑰和憑證在用加密**。這份清單叫 CBOM。

## 實作筆記與畫面

### 先搞清楚：CBOM 是什麼，為什麼不能只靠網路掃描

**CBOM**（Cryptographic Bill of Materials，密碼學物料清單）是一份記錄系統用了哪些加密元件的清單：套件、程式連結的函式庫、金鑰、憑證，都要列進去。要規劃 PQC 遷移，要先有這份清單，才知道哪裡要改。

盤點分兩層，缺一不可：

- **網路端點掃描**：像 `nmap`、`testssl`，從外面連進來，看服務實際協商出的 TLS 版本、密碼套件和憑證。它看得到對外的服務，但看不到背後是哪個函式庫提供的加密，也看不到沒有對外開埠的 SSH 金鑰與本機憑證。
- **主機掃描**：用 `dpkg-query`、`ldd` 這類工具，在機器裡面看安裝了什麼、程式連結了哪個函式庫。

主機掃描的重點是區分兩類程式：

- **動態連結系統 `libssl` 的程式**，例如 `nginx`、`sshd`、`curl`、`python3`。系統升級到 26.04 之後，它們用的是新的 OpenSSL 3.5，不用改程式。
- **自己帶一套加密的程式**，例如 Go 的 `crypto/tls`、Java 的 JSSE。這類程式不會跟著系統的 OpenSSL 升級，要另外處理。

> **本站補充，未實測**：Go 與 Java 屬於第二類，是依照它們各自的加密實作來說明的。這次兩個容器都沒有安裝 Go、Java、Node.js，盤點結果裡這三項都是「未安裝」，所以沒有實際驗證。

### 步驟 1：確認容器和快照

沿用上一章的兩個容器。先看狀態和快照數量，如果是停止的，就啟動：

```bash
lxc list pqc-
lxc start pqc-2404 pqc-2604
```

等容器拿到 IP 之後，確認 `clean-base` 快照還在，這樣等一下裝了工具也能一秒還原：

```bash
lxc list pqc-
lxc info pqc-2404 | grep -A 5 "Snapshots:"
lxc info pqc-2604 | grep -A 5 "Snapshots:"
```

### 步驟 2：手動盤點套件、連結與監聽埠

下面這些指令都用 Ubuntu 內建的工具，不用另外安裝套件。

套件：用 `dpkg-query` 列出加密函式庫、遠端登入服務和語言執行環境，沒安裝的會被略過：

```bash
lxc exec pqc-2604 -- dpkg-query -W -f='${Package}\t${Version}\t${db:Status-Abbrev}\n' \
  'openssl' 'libssl*' 'openssh-*' 'nginx*' 'python3-cryptography' 'golang-*' 'openjdk-*' 'docker.io' 'softhsm2' 2>/dev/null | awk '$3 == "ii"'
```

在 `pqc-2404` 跑同一個指令，可以對照 `libssl3t64` 的版本（24.04 是 3.0.x，26.04 是 3.5.x）。

連結的函式庫：用 `ldd` 看 `sshd` 和 `curl` 有沒有連結系統的 `libssl`、`libcrypto`：

```bash
lxc exec pqc-2604 -- bash -c 'for b in /usr/sbin/sshd /usr/bin/curl; do echo "=== $b ==="; ldd "$b" | grep -E "libssl|libcrypto" || echo "未連結系統 OpenSSL"; done'
```

Python 比較特別。對 `/usr/bin/python3` 直接跑 `ldd`，不一定看得到 `libssl`，因為 Python 是透過 `_ssl` 這個擴充模組，再載入系統的 `libssl.so.3`。

監聽中的埠：用 `ss` 看目前有哪些 TCP 埠在監聽。在乾淨的容器裡通常只有 `systemd-resolved` 和 `sshd`，在正式主機上可以靠它找出藏在 `8080`、`8443` 這類非標準埠的服務：

```bash
lxc exec pqc-2404 -- ss -tlnp
lxc exec pqc-2604 -- ss -tlnp
```

SSH 主機金鑰：用 `ssh-keygen` 看主機公鑰的演算法與長度：

```bash
lxc exec pqc-2604 -- bash -c 'for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf "$f"; done'
```

本機憑證：列出 `/etc/ssl/certs` 裡不是瀏覽器預設根憑證的檔案：

```bash
lxc exec pqc-2604 -- bash -c 'find /etc/ssl/certs -maxdepth 1 \( -name "*.pem" -o -name "*.crt" \) | while read -r f; do target=$(readlink -f "$f"); case "$target" in /usr/share/ca-certificates/mozilla/*) ;; *) echo "$f -> $target";; esac; done'
```

找到憑證檔的話，用 `openssl x509` 讀出簽章演算法、公鑰和到期時間，例如：

```bash
lxc exec pqc-2604 -- bash -c 'if [ -r /etc/ssl/certs/ssl-cert-snakeoil.pem ]; then openssl x509 -in /etc/ssl/certs/ssl-cert-snakeoil.pem -noout -subject -issuer -dates -text | grep -E "subject=|issuer=|notBefore=|notAfter=|Public Key Algorithm:|Public-Key:|Signature Algorithm:"; else echo "沒有 snakeoil 憑證，略過"; fi'
```

這幾個指令我沒有另外存輸出，同樣的資訊會在步驟 4 的腳本報告裡看到。

### 步驟 3：用 nmap 和 testssl 掃一個本機 TLS 端點

先在 `pqc-2604` 安裝兩個掃描工具。它們都在 Ubuntu 的 `Universe` 套件庫，不是 `Main`。另外 `testssl.sh` 這個套件裝好之後，實際要執行的指令叫 `testssl`：

```bash
lxc exec pqc-2604 -- bash -c "apt-get update && apt-get install -y testssl.sh nmap"
```

剛建好的容器沒有任何網站服務，所以我用 `openssl` 產生一張 7 天有效的自簽憑證（RSA-2048），再開一個只聽 `127.0.0.1:8443` 的測試 TLS 伺服器：

```bash
lxc exec pqc-2604 -- openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout /tmp/cbom-test.key -out /tmp/cbom-test.crt -days 7 \
  -subj "/CN=cbom-lab.example.com"
lxc exec pqc-2604 -- bash -c "nohup openssl s_server -accept 127.0.0.1:8443 -cert /tmp/cbom-test.crt -key /tmp/cbom-test.key -www >/tmp/s_server.log 2>&1 &"
lxc exec pqc-2604 -- ss -tlnp | grep 8443
```

用 `nmap` 的 `ssl-enum-ciphers` 腳本列出這個端點支援的 TLS 協定與密碼套件，再用 `testssl` 做快速檢查：

```bash
lxc exec pqc-2604 -- nmap --script ssl-enum-ciphers -p 8443 127.0.0.1
lxc exec pqc-2604 -- testssl --fast --quiet 127.0.0.1:8443
```

這兩個工具的完整輸出很長，下一步的腳本會幫我把重點整理起來。

### 步驟 4：用腳本一次產生 CBOM 報告

手動查適合理解原理，但機器多了就太慢，所以我把上面的檢查寫成一支 Python 腳本 `02_cbom_scan.py`。它只用 Python 標準函式庫，不用裝 `pip` 套件，執行後會在終端機顯示摘要，同時把結構化的 JSON 報告寫到 `/tmp/cbom_report.json`。

- 下載：[02_cbom_scan.py](../../../downloads/02_cbom_scan.py)

也可以在容器裡直接下載，再核對 SHA-256 檢查碼：

```bash
lxc exec pqc-2404 -- curl -fsSL https://ikusupuroa.github.io/ClaudeCodeOnTheWeb/downloads/02_cbom_scan.py -o /tmp/02_cbom_scan.py
lxc exec pqc-2604 -- curl -fsSL https://ikusupuroa.github.io/ClaudeCodeOnTheWeb/downloads/02_cbom_scan.py -o /tmp/02_cbom_scan.py
lxc exec pqc-2404 -- sha256sum /tmp/02_cbom_scan.py
```

檢查碼應該是：

```text
4a2027c5e227bade30e369d72cb877027a7671a44c9b2dff0215cdd700a2b5e7
```

我讀過腳本原始碼，它做的事是：

- 檢查 OpenSSL 版本，以及有沒有 ML-KEM、ML-DSA、SLH-DSA。
- 用 `dpkg-query` 列出關鍵套件，用 `which` 和 `ldd` 看 `nginx`、`sshd`、`curl`、`python3`、`go`、`java`、`node` 的連結情況。
- 盤點 SSH 主機公鑰與本機的 X.509 憑證，並標出屬於傳統演算法的項目。
- 列出監聽中的埠。加上 `--scan-local-tls <埠>` 的話，再用 `nmap` 和 `testssl` 探測那個埠。
- 掃描憑證時，它會開啟 `/etc/ssl/private` 等目錄裡的 `.pem` 檔，讀前 64 KB 判斷有沒有憑證標頭，不會把內容寫進報告。

先看過腳本開頭，再分別執行。`pqc-2404` 跑一般盤點，`pqc-2604` 加上 `--scan-local-tls 8443`，把剛才的測試端點也掃進去：

```bash
lxc exec pqc-2404 -- head -n 35 /tmp/02_cbom_scan.py
lxc exec pqc-2404 -- python3 /tmp/02_cbom_scan.py
lxc exec pqc-2604 -- python3 /tmp/02_cbom_scan.py --scan-local-tls 8443
```

> 如果改用 `lxc file push` 推腳本，要重複推同一個檔案到 `/tmp/`，我遇到過 `permission denied`，原因是 Ubuntu 預設開了 `fs.protected_regular=1`。改推到 `/root/`，或推之前先 `rm -f` 舊檔，就不會有這個問題。

下面是兩個容器的輸出。我只留下重點，完整輸出還有每個套件的版本與連結細節。

**Ubuntu 24.04（`pqc-2404`）**

```text
=== 1. 系統與 OpenSSL 基線 ===
[INFO] 作業系統：Ubuntu 24.04.5 LTS (VERSION_ID=24.04, Kernel=7.0.0-48-generic)
[INFO] OpenSSL：OpenSSL 3.0.13 30 Jan 2024 (Library: OpenSSL 3.0.13 30 Jan 2024)
[WARN] ML-KEM 支援：否 | X25519MLKEM768：否
[WARN] ML-DSA 支援：否 | SLH-DSA：否

=== 2. 密碼學相關套件（dpkg-query） ===
[INFO] 共偵測到 6 個已安裝關鍵套件：
  - libssl3t64                 3.0.13-0ubuntu3.16                 [system_crypto_core]
  - openssh-client             1:9.6p1-3ubuntu13.20               [network_service]
  - openssh-server             1:9.6p1-3ubuntu13.20               [network_service]
  - openssh-sftp-server        1:9.6p1-3ubuntu13.20               [network_service]
  - openssl                    3.0.13-0ubuntu3.16                 [system_crypto_core]
  - python3-cryptography       41.0.7-4ubuntu0.4                  [language_binding]

=== 3. 二進位與執行環境依賴（which + ldd） ===
  - nginx    : 未安裝
  [PASS/LIBSSL] sshd     (/usr/sbin/sshd)
  [PASS/LIBSSL] curl     (/usr/bin/curl)
  [PASS/LIBSSL] python3  (/usr/bin/python3)
  - go       : 未安裝
  - java     : 未安裝
  - node     : 未安裝

=== 4. 本機憑證與 SSH 主機金鑰盤點 ===
  - [SSH  ] /etc/ssh/ssh_host_ecdsa_key.pub -> ECDSA (256-bit) [QUANTUM_VULNERABLE_CLASSICAL]
  - [SSH  ] /etc/ssh/ssh_host_ed25519_key.pub -> ED25519 (256-bit) [QUANTUM_VULNERABLE_CLASSICAL]
  - [SSH  ] /etc/ssh/ssh_host_rsa_key.pub -> RSA (3072-bit) [QUANTUM_VULNERABLE_CLASSICAL]

=== 5. 網路端點監聽與 TLS 探測（ss / nmap / testssl） ===
[INFO] 監聽中 TCP 埠位數量：4
  - 0.0.0.0:22                   (port=22) | users:(("systemd",pid=1,fd=68))
[INFO] 端點掃描工具可用性：testssl=未安裝 (testssl.sh) | nmap=未安裝

=== CBOM 總結與建議 ===
  * 系統 OpenSSL 尚未原生支援 ML-KEM / ML-DSA（常見於 Ubuntu 24.04 LTS），建議評估升級至 Ubuntu 26.04 LTS 或以 26.04 Nginx 作為邊界反向代理卸載。
  * 共盤點到 3 筆傳統非對稱憑證／主機公鑰（RSA / ECDSA / Ed25519），須納入 2031 數位簽章遷移清單。
```

**Ubuntu 26.04（`pqc-2604`，加上 `--scan-local-tls 8443`）**

```text
=== 1. 系統與 OpenSSL 基線 ===
[INFO] 作業系統：Ubuntu 26.04.1 LTS (VERSION_ID=26.04, Kernel=7.0.0-48-generic)
[INFO] OpenSSL：OpenSSL 3.5.5 27 Jan 2026 (Library: OpenSSL 3.5.5 27 Jan 2026)
[PASS] ML-KEM 支援：是 | X25519MLKEM768：是
[PASS] ML-DSA 支援：是 | SLH-DSA：是 (12 變體)

=== 2. 密碼學相關套件（dpkg-query） ===
[INFO] 共偵測到 8 個已安裝關鍵套件：
  - libssl3t64                 3.5.5-1ubuntu3.7                   [system_crypto_core]
  - nmap                       7.98+dfsg-1                        [security_tooling_or_hsm]
  - openssh-client             1:10.2p1-2ubuntu3.8                [network_service]
  - openssh-server             1:10.2p1-2ubuntu3.8                [network_service]
  - openssh-sftp-server        1:10.2p1-2ubuntu3.8                [network_service]
  - openssl                    3.5.5-1ubuntu3.7                   [system_crypto_core]
  - python3-cryptography       46.0.5-1ubuntu2.2                  [language_binding]
  - testssl.sh                 3.2.2+dfsg-1                       [security_tooling_or_hsm]

=== 3. 二進位與執行環境依賴（which + ldd） ===
  - nginx    : 未安裝
  [PASS/LIBSSL] sshd     (/usr/sbin/sshd)
  [PASS/LIBSSL] curl     (/usr/bin/curl)
  [PASS/LIBSSL] python3  (/usr/bin/python3)
  - go       : 未安裝
  - java     : 未安裝
  - node     : 未安裝

=== 4. 本機憑證與 SSH 主機金鑰盤點 ===
  - [SSH  ] /etc/ssh/ssh_host_ecdsa_key.pub -> ECDSA (256-bit) [QUANTUM_VULNERABLE_CLASSICAL]
  - [SSH  ] /etc/ssh/ssh_host_ed25519_key.pub -> ED25519 (256-bit) [QUANTUM_VULNERABLE_CLASSICAL]
  - [SSH  ] /etc/ssh/ssh_host_rsa_key.pub -> RSA (3072-bit) [QUANTUM_VULNERABLE_CLASSICAL]

=== 5. 網路端點監聽與 TLS 探測（ss / nmap / testssl） ===
[INFO] 監聽中 TCP 埠位數量：5
  - 127.0.0.1:8443               (port=8443) | users:(("openssl",pid=11801,fd=3))
[INFO] 端點掃描工具可用性：testssl=已安裝 | nmap=已安裝
  - 探測目標 127.0.0.1:8443：
    * nmap 偵測協定：TLSv1.2, TLSv1.3
    * testssl 關鍵項目數：40
      - [OK] SSLv2: not offered
      - [OK] SSLv3: not offered
      - [INFO] TLS1: not offered
      - [INFO] TLS1_1: not offered
      - [OK] TLS1_2: offered
      - [OK] TLS1_3: offered with final

=== CBOM 總結與建議 ===
  * 共盤點到 3 筆傳統非對稱憑證／主機公鑰（RSA / ECDSA / Ed25519），須納入 2031 數位簽章遷移清單。
```

腳本在 26.04 也一樣標出 `sshd`、`curl`、`python3` 動態連結系統 OpenSSL，兩台的 SSH 主機金鑰仍是 ECDSA、Ed25519、RSA 這類傳統演算法，沒有因為 OpenSSL 升級就變成後量子。

JSON 報告寫在各容器的 `/tmp/cbom_report.json`。先看 `metadata` 和 `summary` 兩個欄位：

```bash
lxc exec pqc-2604 -- python3 -c 'import json; d=json.load(open("/tmp/cbom_report.json")); print(json.dumps({"metadata": d["metadata"], "summary": d["summary"]}, ensure_ascii=False, indent=2))'
```

要留作紀錄，就拉回宿主機：

```bash
lxc file pull pqc-2404/tmp/cbom_report.json /tmp/cbom_report_2404.json
lxc file pull pqc-2604/tmp/cbom_report.json /tmp/cbom_report_2604.json
```

### 步驟 5：清理

停掉測試用的 TLS 伺服器，把兩個容器還原回 `clean-base`，等於一次清掉 `testssl.sh`、`nmap` 和 `/tmp/` 裡的暫存檔：

```bash
lxc exec pqc-2604 -- pkill -f "openssl s_server" || true
lxc restore pqc-2404 clean-base
lxc restore pqc-2604 clean-base
lxc stop pqc-2404 pqc-2604
lxc list pqc-
```

### 這一章的小結

- 兩台容器的 `sshd`、`curl`、`python3` 都動態連結系統的 OpenSSL，24.04 升到 26.04 之後，這些程式用的就是 OpenSSL 3.5。
- SSH 主機金鑰在兩個版本都是 ECDSA、Ed25519、RSA，屬於傳統演算法，腳本把它們列進「之後要換」的清單。
- 外部掃描（`nmap`、`testssl`）能看到 TLS 版本與密碼套件，看不到背後的函式庫，也看不到沒有對外開埠的金鑰，所以要搭配主機掃描。
- 這次沒有 Go、Java、Node.js，沒辦法實際看到「自己帶加密」那一類程式在報告裡長什麼樣子。

下一章回到 26.04，實際驗證三件事：ML-DSA 簽章、SSH 的金鑰交換、Nginx 的 TLS 1.3 混合式金鑰交換。
