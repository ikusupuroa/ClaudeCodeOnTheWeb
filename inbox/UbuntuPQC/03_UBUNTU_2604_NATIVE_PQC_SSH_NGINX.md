# 03｜Ubuntu 26.04 LTS 原生 PQC 實戰：OpenSSL 3.5+、OpenSSH 與 Nginx 混合交涉

> **適用環境**：Ubuntu Desktop（宿主機）＋ LXD（2 台 `ubuntu:26.04` 隔離容器：`pqc-srv-2604` 與 `pqc-cli-2604`）  
> **使用軟體來源**：全數採用 Canonical `Main` 倉庫套件（`openssl`、`openssh-server`、`openssh-client`、`nginx`、`curl`，無需任何第三方套件或 `Universe` 套件）  
> **關聯總指南**：[`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md)｜前置指南：[`01_LXD_SANDBOX_AND_PQC_READINESS.md`](01_LXD_SANDBOX_AND_PQC_READINESS.md)

這份實戰指南會帶你在兩座乾淨的 **Ubuntu 26.04 LTS（Resolute Raccoon）** 容器之間，只用 Canonical `Main` 倉庫內建的原生軟體，從零完成三項企業最核心的 **PQC（Post-Quantum Cryptography，後量子密碼學）** 實機驗證：OpenSSL 3.5+ `ML-DSA` 數位簽章驗章、OpenSSH `mlkem768x25519-sha256` 混合金鑰交換，以及 Nginx TLS 1.3 同時兼顧 **NIST Level 3**（`X25519MLKEM768`）與 **NSA CNSA 2.0 Level 5**（`SecP384r1MLKEM1024`）的端到端交涉測試。

---

## 架構總覽與學習目標

為了貼近真實機房裡「用戶端跨網路連線至伺服器」的情境，本篇不在單一主機上自己連自己，而是在同一台 Ubuntu Desktop 宿主機上透過 LXD `lxdbr0` 虛擬橋接網路，串起 **`pqc-cli-2604`（用戶端）** 與 **`pqc-srv-2604`（伺服器端）** 進行跨容器端到端握手驗證：

```mermaid
flowchart LR
    Host["Ubuntu Desktop 宿主機 (lxc CLI / LXD)"]
    Bridge["lxdbr0 虛擬橋接網路 (LAN / NAT)"]

    subgraph CLI["pqc-cli-2604 (Ubuntu 26.04 用戶端)"]
        SSH_C["openssh-client (ssh -vv)"]
        TLS_C["openssl s_client & curl"]
    end

    subgraph SRV["pqc-srv-2604 (Ubuntu 26.04 伺服器)"]
        OSSL["OpenSSL 3.5+ (ML-DSA-65 / ML-DSA-87 簽章驗章)"]
        SSHD["openssh-server (mlkem768x25519-sha256)"]
        NGX["nginx TLS 1.3 (X25519MLKEM768 / SecP384r1MLKEM1024)"]
    end

    Host --> Bridge
    Bridge --> CLI
    Bridge --> SRV
    SSH_C -- "TCP 22: KEX mlkem768x25519-sha256" --> SSHD
    TLS_C -- "TCP 443: TLS 1.3 Level 3 / Level 5 混合握手" --> NGX
```

### 學習目標

完成本指南後，你將能夠：
- 在 Ubuntu Desktop 上使用 LXD 同時建置 `pqc-srv-2604` 與 `pqc-cli-2604` 雙容器網路沙盒，並取得固定測試 IPv4 與 `clean-base` 還原點。
- 使用 Ubuntu 26.04 原生 OpenSSL 3.5+（`Main`）產生 **FIPS 204 `ML-DSA-65`** 與 **`ML-DSA-87`** 金鑰，並實測檔案簽章、驗章與竄改偵測。
- 檢查並驗證 OpenSSH 10.x 的 `mlkem768x25519-sha256` 預設金鑰交換清單，實際透過金鑰登入擷取 `ssh -vv` 交涉成功的終端證據。
- 在 Nginx（`Main`）正確設定 TLS 1.3 與 `ssl_ecdh_curve`，避開舊版 TLS 硬化範本意外關閉 PQC 的地雷，並以 `openssl s_client` 實測 **Level 3** 與 **CNSA 2.0 Level 5** 混合群組交涉結果。

---

## 核心觀念先備：Level 3 vs CNSA 2.0 Level 5 與 Nginx 硬化陷阱

在開始輸入指令前，先把實務上最容易搞混的三個觀念用白話釐清：

> **白話一句話（混合金鑰交換與加密分級：Level 3 vs CNSA 2.0 Level 5）**：  
> **NIST Level 3**（如 TLS 用的 `X25519MLKEM768`、簽章用的 `ML-DSA-65`）就像是「現代銀行金庫的標準防爆門」，安全性相當於 AES-192，兼顧效能、封包大小與主流瀏覽器相容性，是目前一般商業網站與企業內網的首選；**NSA CNSA 2.0 Level 5**（如 `SecP384r1MLKEM1024`、`ML-DSA-87`）則是「核子指揮中心等級的加厚裝甲門」，安全性對齊 AES-256，專供國防、情報與超高機敏專網使用，代價是金鑰與握手封包更大、CPU 運算成本也較高。

> **白話一句話（為什麼舊版 `ssl_ecdh_curve` 硬化設定會不小心把 PQC 關掉？）**：  
> Ubuntu 26.04 內建的 OpenSSL 3.5+ 與 Nginx 在預設值 `ssl_ecdh_curve auto;` 下，本來就已經把 `X25519MLKEM768` 放進可用清單裡；但許多企業沿用多年的「舊版 TLS 資安硬化範本」（例如明確寫死 `ssl_ecdh_curve secp384r1;` 或 `X25519:prime256v1;`），就等於拿一張只寫了傳統鎖型號的菜單蓋掉系統預設菜單，**結果把已經內建好的抗量子門鎖硬生生關在門外**。

> **白話一句話（Nginx 為什麼還是用 ECDSA `prime256v1` 憑證，而不是純 `ML-DSA` 憑證？）**：  
> 現階段（2026–2030 年）防禦 **HNDL（先竊取後解密）** 的關鍵在「**金鑰交換（KEM）**」，只要連線通道使用 `X25519MLKEM768` 混入金鑰交換，旁路側錄者即使把密文囤到未來也解不開。憑證簽章沿用傳統 ECDSA `prime256v1`（同時確保 `ssl_ecdh_curve` 保留 `prime256v1`）才能讓現有作業系統與瀏覽器信任鏈正常通過驗證；純 `ML-DSA` 憑證鏈的體積衝擊與測試則留待指南 `08` 專門驗證。

---

## 第 1 章：建立 `pqc-srv-2604` 與 `pqc-cli-2604` 雙容器沙盒

本章全部指令都在 **Ubuntu Desktop 宿主機** 執行。如果先前尚未初始化 LXD，請先參考 [`01_LXD_SANDBOX_AND_PQC_READINESS.md`](01_LXD_SANDBOX_AND_PQC_READINESS.md) 完成 `lxd init --minimal`。

開始建置容器前，先確認目前所在的 LXD Project（一般預設為 `default`），避免容器開到其他隔離專案底下。

```bash
# 確認當前所在的 LXD Project（標記 (current) 者為目前作用中專案）
lxc project list
```

接著從 Canonical 官方 `ubuntu:26.04` 映像檔同時建立伺服器端 `pqc-srv-2604` 與用戶端 `pqc-cli-2604` 兩座獨立容器。

```bash
# 建立 Ubuntu 26.04 雙容器沙盒（伺服器端與用戶端）
lxc launch ubuntu:26.04 pqc-srv-2604
lxc launch ubuntu:26.04 pqc-cli-2604
```

等待兩座容器完成開機與 `cloud-init` 網路初始化，再拍攝基準快照，才能確保後續還原時網路與套件庫狀態都是乾淨完整的。

```bash
# 等待兩座容器的 cloud-init 初始化完全就緒
lxc exec pqc-srv-2604 -- cloud-init status --wait
lxc exec pqc-cli-2604 -- cloud-init status --wait
```

確認 `cloud-init` 顯示 `status: done` 後，在尚未安裝或修改任何設定前，立刻為兩座容器建立名為 `clean-base` 的乾淨快照。

```bash
# 為雙容器建立 clean-base 基準快照
lxc snapshot pqc-srv-2604 clean-base
lxc snapshot pqc-cli-2604 clean-base
```

最後檢視容器清單，確認兩座容器狀態皆為 `RUNNING`、快照數皆為 `1`，並記下或以變數擷取 `pqc-srv-2604` 的 IPv4 位址供後續章節連線測試使用。

```bash
# 檢視雙容器狀態與 IPv4，並將伺服器端 IPv4 存成宿主機環境變數 SRV_IP
lxc list pqc-
SRV_IP=$(lxc list pqc-srv-2604 -c 4 --format csv | awk '{print $1}')
echo "pqc-srv-2604 IPv4 = $SRV_IP"
```

> [!TIP]
> **確認宿主機變數與容器名稱**：後續章節若在宿主機切換了新的終端機視窗，記得重新執行一次 `SRV_IP=$(lxc list pqc-srv-2604 -c 4 --format csv | awk '{print $1}')`，或直接將下方指令中的 `<SRV_IP>` 替換成實際查到的 `10.x.x.x` 位址。

---

## 第 2 章：OpenSSL 3.5+ 原生 `ML-DSA` 金鑰產生與簽章驗章

Ubuntu 26.04 LTS 內建 OpenSSL 3.5+（`Main`），不需外掛任何第三方 Provider，開箱就能執行 **FIPS 204 `ML-DSA`** 數位簽章。本章我們在 `pqc-srv-2604` 容器內，實測商業主流 **NIST Level 3（`ML-DSA-65`）** 與最高強度 **CNSA 2.0 Level 5（`ML-DSA-87`）** 的金鑰產生、簽章與驗章流程。

> [!NOTE]
> **OpenSSL 3.5+ `ML-DSA` 單次簽章（One-shot）特性**：`ML-DSA` 原生直接對完整訊息做運算，不像傳統 RSA/ECDSA 須先在外層切成 SHA-256 雜湊，因此在執行 `openssl pkeyutl -sign` 與 `-verify` 時，**必須透過 `-in <檔案路徑>` 傳入實際檔案**（不支援直接從標準輸入 stdin 串流），讓 OpenSSL 能先讀取檔案長度。

首先進入 `pqc-srv-2604` 建立一個乾淨的暫存測試目錄 `/tmp/mldsa-lab`，並確認系統的 OpenSSL 版本與支援的 `ML-DSA` 演算法清單。

```bash
# 在 pqc-srv-2604 建立實驗目錄並確認 OpenSSL 版本與 ML-DSA 演算法
lxc exec pqc-srv-2604 -- bash -c '
  mkdir -p /tmp/mldsa-lab
  openssl version
  openssl list -signature-algorithms | grep -i "ML-DSA"
'
```

接著分別產生 **Level 3（`ML-DSA-65`）** 與 **Level 5（`ML-DSA-87`）** 的私鑰，並從各自私鑰匯出對應的 PEM 格式公鑰。

```bash
# 產生 ML-DSA-65 與 ML-DSA-87 私鑰並匯出公鑰
lxc exec pqc-srv-2604 -- bash -c '
  cd /tmp/mldsa-lab
  openssl genpkey -algorithm ML-DSA-65 -out mldsa65_priv.pem
  openssl pkey -in mldsa65_priv.pem -pubout -out mldsa65_pub.pem

  openssl genpkey -algorithm ML-DSA-87 -out mldsa87_priv.pem
  openssl pkey -in mldsa87_priv.pem -pubout -out mldsa87_pub.pem

  ls -lh mldsa*.pem
'
```

建立一份測試用交易電文 `/tmp/mldsa-lab/message.txt`，並使用 `ML-DSA-65` 與 `ML-DSA-87` 私鑰對該檔案進行簽章，順便觀察兩種安全等級產出的簽章檔案大小差異（Level 5 簽章體積會明顯比 Level 3 更大）。

```bash
# 建立測試檔案並分別使用 ML-DSA-65 與 ML-DSA-87 簽章
lxc exec pqc-srv-2604 -- bash -c '
  cd /tmp/mldsa-lab
  printf "Ubuntu 26.04 LTS Native PQC ML-DSA Test Payload\n" > message.txt
  openssl pkeyutl -sign -inkey mldsa65_priv.pem -in message.txt -out message_65.sig
  openssl pkeyutl -sign -inkey mldsa87_priv.pem -in message.txt -out message_87.sig
  ls -lh message.txt message_*.sig
'
```

現在用對應的公鑰執行驗章，兩筆指令預期都會回傳 `Signature Verified Successfully`。

```bash
# 使用公鑰驗證 ML-DSA-65 與 ML-DSA-87 簽章是否有效
lxc exec pqc-srv-2604 -- bash -c '
  cd /tmp/mldsa-lab
  echo "=== Verify ML-DSA-65 ==="
  openssl pkeyutl -verify -pubin -inkey mldsa65_pub.pem -sigfile message_65.sig -in message.txt
  echo "=== Verify ML-DSA-87 ==="
  openssl pkeyutl -verify -pubin -inkey mldsa87_pub.pem -sigfile message_87.sig -in message.txt
'
```

為了確認驗章機制真的能抓出竄改行為，我們複製一份內容被修改 1 個位元的檔案 `message_tampered.txt` 再跑一次 `ML-DSA-65` 驗章，預期應回報驗證失敗（`Signature Verification Failure`）。

```bash
# 負向驗證：竄改檔案內容後再次驗章，確認會拒絕通過
lxc exec pqc-srv-2604 -- bash -c '
  cd /tmp/mldsa-lab
  printf "Ubuntu 26.04 LTS Native PQC ML-DSA Test PayloAd\n" > message_tampered.txt
  openssl pkeyutl -verify -pubin -inkey mldsa65_pub.pem -sigfile message_65.sig -in message_tampered.txt || echo "[預期結果] 檔案遭竄改，ML-DSA 驗章失敗"
'
```

---

## 第 3 章：OpenSSH `mlkem768x25519-sha256` 端到端交涉驗證

Ubuntu 26.04 LTS 預載 **OpenSSH 10.x**（`openssh-server` 與 `openssh-client` 皆屬 `Main`），已把 **NIST 標準混合金鑰交換 `mlkem768x25519-sha256`** 納入預設首位交涉演算法，不需要手動修改任何複雜設定檔，遠端 SSH 連線就能自動防禦 HNDL 側錄。

首先檢查 `pqc-srv-2604` 上 `sshd` 目前實際載入的 `kexalgorithms`（金鑰交換演算法優先順序），確認 `mlkem768x25519-sha256` 已經啟用且排在清單最前面，並確認 `ssh` 服務正常運行。

```bash
# 檢查 pqc-srv-2604 的 sshd 實際金鑰交換演算法設定與服務狀態
lxc exec pqc-srv-2604 -- bash -c '
  sshd -V 2>&1 | head -n 2
  sshd -T | grep -i "^kexalgorithms"
  systemctl is-active ssh
'
```

為了讓 `pqc-cli-2604` 能在不依賴密碼的情況下直接用 SSH 連進 `pqc-srv-2604`，我們在 `pqc-cli-2604` 的 `ubuntu` 使用者家目錄產生一組測試用 SSH 金鑰（此處登入身分驗證為 Ed25519 金鑰；我們要觀察的是連線交涉階段的 **KEX 通道金鑰交換**）。

```bash
# 在 pqc-cli-2604 產生無密碼測試用 SSH 金鑰對
lxc exec pqc-cli-2604 -- su - ubuntu -c '
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_pqc_test -C "pqc-cli-2604-test"
'
```

接著從宿主機把 `pqc-cli-2604` 剛剛產生的公鑰寫入 `pqc-srv-2604` 的 `/home/ubuntu/.ssh/authorized_keys`，並設定正確的權限與擁有者。

```bash
# 將 pqc-cli-2604 的測試公鑰授權寫入 pqc-srv-2604
PUBKEY=$(lxc exec pqc-cli-2604 -- cat /home/ubuntu/.ssh/id_pqc_test.pub)
lxc exec pqc-srv-2604 -- bash -c "
  mkdir -p /home/ubuntu/.ssh
  printf '%s\n' '$PUBKEY' > /home/ubuntu/.ssh/authorized_keys
  chmod 700 /home/ubuntu/.ssh
  chmod 600 /home/ubuntu/.ssh/authorized_keys
  chown -R ubuntu:ubuntu /home/ubuntu/.ssh
"
```

現在從 `pqc-cli-2604` 以非互動模式（`-o BatchMode=yes`）搭配詳細除錯輸出（`-vv`）連線至 `pqc-srv-2604`，並從協商記錄中篩選出 `kex: algorithm:` 與實際連線成功後回傳的主機名稱。

```bash
# 從 pqc-cli-2604 發起 SSH 連線並擷取 mlkem768x25519-sha256 交涉證據
lxc exec pqc-cli-2604 -- su - ubuntu -c "
  ssh -vv -o BatchMode=yes -o StrictHostKeyChecking=accept-new -i ~/.ssh/id_pqc_test ubuntu@$SRV_IP 'hostname && grep PRETTY_NAME /etc/os-release' 2>&1 | grep -E 'OpenSSH_|kex: algorithm:|pqc-srv-2604|PRETTY_NAME'
"
```

若你在實測輸出中看到類似 `debug1: kex: algorithm: mlkem768x25519-sha256` 的字樣，就代表用戶端與伺服器端在零額外設定下，已經成功透過 NIST 標準的混合抗量子金鑰交換建立加密通道。

---

## 第 4 章：Nginx TLS 1.3 混合金鑰交換（Level 3 vs CNSA 2.0 Level 5）

Nginx 在 Ubuntu 26.04 LTS 屬於 `Main` 倉庫套件，直接動態連結系統的 `libssl.so.3`（OpenSSL 3.5+）。本章我們會在 `pqc-srv-2604` 部署 Nginx，明確配置同時支援 **NIST Level 3（`X25519MLKEM768`）** 與 **CNSA 2.0 Level 5（`SecP384r1MLKEM1024`）** 的 TLS 1.3 站台，並從 `pqc-cli-2604` 逐一驗證協商結果。

### 4.1 安裝 `nginx`（`Main`）並驗證動態連結庫

先在 `pqc-srv-2604` 更新套件索引並安裝 `nginx`，確認套件來源位於 `main` 區段，且 `nginx` 二進位檔確實動態連結系統 `libssl.so.3`。

```bash
# 在 pqc-srv-2604 安裝 Main 倉庫的 nginx 並確認 libssl 動態連結
lxc exec pqc-srv-2604 -- bash -c '
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y nginx
  apt-cache policy nginx | grep -E "Installed:|Candidate:|http"
  ldd /usr/sbin/nginx | grep -E "libssl|libcrypto"
'
```

### 4.2 產生 ECDSA `prime256v1` 自簽憑證

在目前過渡階段，伺服器仍使用瀏覽器與既有客戶端皆能信任的 ECDSA `prime256v1` 憑證來驗證伺服器身分，再搭配 TLS 1.3 混合金鑰交換來防範 HNDL 側錄。我們在 `pqc-srv-2604` 產生一張 365 天效期的自簽測試憑證（將 `SAN` 設為 `pqc-srv-2604` 與其實際 IPv4 位址）。

```bash
# 在 pqc-srv-2604 產生 ECDSA prime256v1 自簽憑證與私鑰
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

### 4.3 設定 Nginx TLS 1.3 與 `ssl_ecdh_curve`（避開舊硬化設定陷阱）

接下來建立測試站台設定檔 `/etc/nginx/sites-available/pqc-tls.conf`，關鍵在於這兩行設定：

- `ssl_protocols TLSv1.3;`：強制只開啟 TLS 1.3（後量子混合群組 `X25519MLKEM768` 與 `SecP384r1MLKEM1024` 僅定義於 TLS 1.3）。
- `ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;`：把 **Level 3 混合群組（`X25519MLKEM768`）** 擺在預設首選，同時納入 **CNSA 2.0 Level 5 混合群組（`SecP384r1MLKEM1024`）**，並保留傳統 `X25519` 與憑證本身所需的 `prime256v1` 曲線（注意：若不保留 `prime256v1`，OpenSSL 在載入或驗證 ECDSA `prime256v1` 憑證相容性時可能受限，且舊型用戶端也無法正常降級連線）。

> [!WARNING]
> **避開舊版 TLS 硬化設定陷阱**：千萬不要在 `/etc/nginx/nginx.conf`、`snippets/` 或自動化 Ansible 範本中殘留 `ssl_ecdh_curve secp384r1;` 或 `ssl_ecdh_curve X25519:prime256v1;` 這類舊式寫法。一旦出現這類單列傳統曲線的設定，就會直接覆蓋掉 OpenSSL 3.5+ 預設的 `X25519MLKEM768`，讓網站看起來一切正常，實際上卻完全失去後量子通道保護。

寫入站台設定並建立軟連結啟用站台，接著執行 `nginx -t` 檢查語法後重啟 Nginx 服務。

```bash
# 建立並啟用 Nginx PQC TLS 1.3 測試站台，檢查語法後重啟服務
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

### 4.4 從 `pqc-cli-2604` 實測 Level 3 與 CNSA 2.0 Level 5 握手

先確認 `pqc-cli-2604` 內已有 `curl` 與 `openssl`（兩者皆屬 `Main`），接著用 `curl` 確認 `https://<SRV_IP>/` 確實能取得 `200 OK` 回應。

```bash
# 確認 pqc-cli-2604 具備 curl（若無則安裝 Main 套件）並測試 HTTPS 回應
lxc exec pqc-cli-2604 -- bash -c "
  command -v curl >/dev/null || (apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y curl)
  curl -sk --tlsv1.3 https://$SRV_IP/
"
```

現在使用 `openssl s_client` 進行兩組關鍵測試：

**測試 A（NIST Level 3 混合群組：`X25519MLKEM768`）**——模擬 Chrome、Firefox 或 OpenSSL 3.5+ 預設的商業級用戶端請求，預期輸出應包含 `Negotiated TLS1.3 group: X25519MLKEM768`。

```bash
# 測試 A：驗證 NIST Level 3 混合群組 X25519MLKEM768 交涉
lxc exec pqc-cli-2604 -- bash -c "
  openssl s_client -connect $SRV_IP:443 -tls1_3 -groups X25519MLKEM768 </dev/null 2>&1 | grep -E 'Protocol|Cipher|Negotiated TLS1.3 group|Server public key'
"
```

**測試 B（CNSA 2.0 Level 5 混合群組：`SecP384r1MLKEM1024`）**——模擬要求最高安全強度的國防或高機敏專網用戶端請求，預期輸出應包含 `Negotiated TLS1.3 group: SecP384r1MLKEM1024`。

```bash
# 測試 B：驗證 CNSA 2.0 Level 5 混合群組 SecP384r1MLKEM1024 交涉
lxc exec pqc-cli-2604 -- bash -c "
  openssl s_client -connect $SRV_IP:443 -tls1_3 -groups SecP384r1MLKEM1024 </dev/null 2>&1 | grep -E 'Protocol|Cipher|Negotiated TLS1.3 group|Server public key'
"
```

**測試 C（舊版 `ssl_ecdh_curve` 覆蓋陷阱對照）**——若想親眼確認第 4.3 節提到的硬化地雷，可把剛才設定檔裡的 `ssl_ecdh_curve` 暫時改成傳統 `X25519:prime256v1;`，重載 Nginx 後再跑測試 A，就會看到交涉群組不再是 `X25519MLKEM768`（甚至在只允許該群組時直接握手失敗）；驗證後別忘了改回包含 PQC 的設定（或直接進入第 5 章清除沙盒）。

---

## 第 5 章：實驗後環境清除

完成所有實測並收集完終端機輸出後，在 **Ubuntu Desktop 宿主機** 強制刪除本次建立的 `pqc-srv-2604` 與 `pqc-cli-2604` 雙容器（含其快照與儲存空間），讓宿主機維持乾淨狀態。

```bash
# 強制刪除本次實驗用雙容器並確認清單已清空
lxc delete --force pqc-srv-2604 pqc-cli-2604
lxc list pqc-
```

> [!TIP]
> 若你打算接著實作下一篇（`04` 篇 MTU 與反代壓測）而想暫時保留容器，也可以改用 `lxc restore pqc-srv-2604 clean-base` 與 `lxc stop pqc-srv-2604 pqc-cli-2604` 暫存狀態，但若需完全釋放空間則以 `lxc delete --force` 為準。

---

## 第 6 章：實機驗證日誌歸檔區

> [!NOTE]
> **實測狀態：已實測通過（2026-12-12，獨立潔淨室盲測驗收）**  
> 以下完整收錄來自實測環境 **`demo-ubuntu`**（**Ubuntu 26.04.1 LTS + LXD 6.10.3 LTS**、`default` project，執行日期：**2026-12-12**）獨立潔淨室盲測之**完整逐字終端輸出**。

### 6.1 第 1 章：雙容器建置與 IPv4 就緒輸出

- **執行日期**：2026-12-12
- **宿主機／LXD 版本**：`demo-ubuntu`（Ubuntu 26.04.1 LTS + LXD 6.10.3 LTS，`default` project）
- **終端輸出**：

```text
+-------------------+--------+----------+-----------------+-----------------+----------+---------------+---------------------+---------+
|       NAME        | IMAGES | PROFILES | STORAGE VOLUMES | STORAGE BUCKETS | NETWORKS | NETWORK ZONES |     DESCRIPTION     | USED BY |
+-------------------+--------+----------+-----------------+-----------------+----------+---------------+---------------------+---------+
| default (current) | YES    | YES      | YES             | YES             | YES      | YES           | Default LXD project | 26      |
+-------------------+--------+----------+-----------------+-----------------+----------+---------------+---------------------+---------+
Launching pqc-srv-2604
Launching pqc-cli-2604
status: done
status: done
+------------------+---------+---------------------+-----------------------------------------------+-----------------+-----------+
|       NAME       |  STATE  |        IPV4         |                     IPV6                      |      TYPE       | SNAPSHOTS |
+------------------+---------+---------------------+-----------------------------------------------+-----------------+-----------+
| pqc-cli-2604     | RUNNING | 10.28.93.206 (eth0) | fd42:e001:314f:f19d:216:3eff:fefd:b485 (eth0) | CONTAINER       | 1         |
+------------------+---------+---------------------+-----------------------------------------------+-----------------+-----------+
| pqc-srv-2604     | RUNNING | 10.28.93.94 (eth0)  | fd42:e001:314f:f19d:216:3eff:fe1f:fc3 (eth0)  | CONTAINER       | 1         |
+------------------+---------+---------------------+-----------------------------------------------+-----------------+-----------+
pqc-srv-2604 IPv4 = 10.28.93.94
```

### 6.2 第 2 章：OpenSSL 3.5+ `ML-DSA-65` / `ML-DSA-87` 簽章與驗章輸出

- **執行日期**：2026-12-12
- **終端輸出**：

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

### 6.3 第 3 章：OpenSSH `mlkem768x25519-sha256` 交涉輸出

- **執行日期**：2026-12-12
- **終端輸出**：

```text
OpenSSH_10.2p1 Ubuntu-2ubuntu3.8, OpenSSL 3.5.5 27 Jan 2026
kexalgorithms mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521
active
Generating public/private ed25519 key pair.
Your identification has been saved in /home/ubuntu/.ssh/id_pqc_test
Your public key has been saved in /home/ubuntu/.ssh/id_pqc_test.pub
The key fingerprint is:
SHA256:Gu19nSknTQ8xVwWLnQRHw+v4fq+2sOf1Fxr2zk6sdF8 pqc-cli-2604-test
The key's randomart image is:
+--[ED25519 256]--+
|            .+*.+|
|             =.+.|
|            . *..|
|       .      .+ |
|      . S    oo  |
|       + .  .*o* |
|      . . . *oX+E|
|           ..BOo*|
|            .*BB*|
+----[SHA256]-----+
debug1: OpenSSH_10.2p1 Ubuntu-2ubuntu3.8, OpenSSL 3.5.5 27 Jan 2026
debug1: Local version string SSH-2.0-OpenSSH_10.2p1 Ubuntu-2ubuntu3.8
debug1: Remote protocol version 2.0, remote software version OpenSSH_10.2p1 Ubuntu-2ubuntu3.8
debug1: compat_banner: match: OpenSSH_10.2p1 Ubuntu-2ubuntu3.8 pat OpenSSH* compat 0x04000000
debug1: kex: algorithm: mlkem768x25519-sha256
debug1: Sending command: hostname && grep PRETTY_NAME /etc/os-release
pqc-srv-2604
PRETTY_NAME="Ubuntu 26.04.1 LTS"
```

### 6.4 第 4 章：Nginx TLS 1.3 `X25519MLKEM768` 與 `SecP384r1MLKEM1024` 交涉輸出

- **執行日期**：2026-12-12
- **終端輸出**：

```text
  Installed: 1.28.3-2ubuntu1.14
  Candidate: 1.28.3-2ubuntu1.14
        500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
        500 http://security.ubuntu.com/ubuntu resolute-security/main amd64 Packages
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
	libssl.so.3 => /usr/lib/x86_64-linux-gnu/libssl.so.3 (0x000073635ba43000)
	libcrypto.so.3 => /usr/lib/x86_64-linux-gnu/libcrypto.so.3 (0x000073635b400000)
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
=== 4.4 curl test ===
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
    Protocol  : TLSv1.3
    Cipher    : TLS_AES_256_GCM_SHA384
    Protocol  : TLSv1.3
    Cipher    : TLS_AES_256_GCM_SHA384
```

### 6.5 第 5 章：實驗後環境清除輸出

- **執行日期**：2026-12-12
- **終端輸出**：

```text
+------+-------+------+------+------+-----------+
| NAME | STATE | IPV4 | IPV6 | TYPE | SNAPSHOTS |
+------+-------+------+------+------+-----------+
```
