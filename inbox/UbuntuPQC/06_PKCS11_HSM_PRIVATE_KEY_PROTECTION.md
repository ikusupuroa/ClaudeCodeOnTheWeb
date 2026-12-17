# 06｜PKCS#11 私鑰不落地保護與混合 PQC TLS：SoftHSM2、pkcs11-provider 與實體 HSM / DR 實戰

> **適用環境**：Ubuntu Desktop（宿主機）＋ LXD（2 台 `ubuntu:26.04` 隔離容器：`pqc-hsm-2604` 與 `pqc-cli-2604`）  
> **使用軟體來源**：`softhsm2`（`Universe`）、`pkcs11-provider`（`Universe`）、`opensc`（`Universe`）、`p11-kit`／`p11-kit-modules`（`Main`）、`nginx`（`Main`）、`openssl`（`Main`），無任何第三方軟體源  
> **關聯總指南**：[`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md)｜前置指南：[`03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md`](03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md)

這份實戰指南會帶你在兩座乾淨的 **Ubuntu 26.04 LTS（Resolute Raccoon）** 容器之間，用零硬體採購成本、完全來自 Canonical 套件庫的軟體元件，從頭驗證「**私鑰不落地（Non-exportable Private Key）**」結合「**後量子混合金鑰交換（`X25519MLKEM768`）**」的企業級架構：由 `softhsm2` 模擬 **HSM（Hardware Security Module，硬體安全模組）** 保管不可匯出的古典 ECDSA 憑證私鑰，透過 `p11-kit` 與 OpenSSL 3.5+ 的 `pkcs11-provider` 串接 **Nginx `1.28.3`**，並同時補齊實體 HSM 無痛抽換與 **DR（Disaster Recovery，災難復原）** 規劃。

---

## 架構總覽與學習目標

本篇沿用與指南 `03` 相同的雙容器跨網路拓樸，在宿主機的 LXD `lxdbr0` 橋接網路上分別部署 **`pqc-hsm-2604`（模擬 HSM 與 Nginx 伺服器）** 與 **`pqc-cli-2604`（用戶端）**，驗證加密流量如何同時達成「傳輸防側錄（抗量子 KEM）」與「伺服器私鑰防竊（PKCS#11 不落地）」：

```mermaid
flowchart LR
    Host["Ubuntu Desktop 宿主機 (lxc CLI / LXD)"]
    Bridge["lxdbr0 虛擬橋接網路 (LAN / NAT)"]

    subgraph CLI["pqc-cli-2604 (Ubuntu 26.04 用戶端)"]
        Client["openssl s_client & curl"]
    end

    subgraph HSM["pqc-hsm-2604 (Ubuntu 26.04 伺服器)"]
        NGX["Nginx 1.28.3 (Main: TLS 1.3 X25519MLKEM768)"]
        URI["URI-in-PEM 指標檔 (僅含 pkcs11 URI)"]
        PROV["OpenSSL 3.5+ pkcs11-provider (Universe)"]
        P11KIT["p11-kit / p11-kit-proxy.so (Main)"]
        TOKEN["SoftHSM2 2.6.1 (Universe) / 實體 HSM"]
    end

    Host --> Bridge
    Bridge --> CLI
    Bridge --> HSM
    Client <-- "TCP 443: TLS 1.3 X25519MLKEM768 + ECDSA 驗章" --> NGX
    NGX -- "ssl_certificate_key 讀取" --> URI
    URI -- "OSSL_DECODER 解析 URI" --> PROV
    PROV -- "PKCS#11 API 呼叫簽章" --> P11KIT
    P11KIT -- "抽換層 (模組路由)" --> TOKEN
```

### 學習目標

完成本指南後，你將能夠：
- 在 Ubuntu Desktop 上建置 `pqc-hsm-2604` 與 `pqc-cli-2604` 雙容器隔離沙盒，並於安裝前建立 `clean-base` 基準快照。
- 理解 Ubuntu 26.04 將舊版 `libengine-pkcs11-openssl` 退居 `Universe` 傳統相容定位後，如何全面改用 OpenSSL 3.5+ 的 **`pkcs11-provider`** 搭配 **`p11-kit`** 與 **`softhsm2`**。
- 使用 `softhsm2-util` 與 `pkcs11-tool` 產生**不可匯出（`CKA_EXTRACTABLE=FALSE`）**的 ECDSA `prime256v1` 金鑰，並實測驗證無法將私鑰讀出硬碟。
- 避開 Ubuntu 26.04 內建 Nginx `1.28.3` 尚不支援 `store:pkcs11:...` 的限制，透過 **`URI-in-PEM` 指標檔（`-----BEGIN PKCS#11 PROVIDER URI-----`）** 讓 Nginx 順利驅動 HSM 簽章。
- 解決實務上最常見的 `www-data` 權限與 `systemd` 環境變數遺失地雷，避免出現「`nginx -t` 成功、但 `systemctl restart nginx` 失敗」的狀況。
- 掌握企業實務中「**實體 HSM 無痛抽換（不動 Nginx）**」、「**PIN 檔案保護**」與「**金鑰災難復原（DR）**」的架構設計與權衡比較。

---

## 核心觀念先備：私鑰不落地、26.04 技術分工與 URI-in-PEM

動手輸入指令之前，先用白話把這套架構的運作分工與四個關鍵設計釐清，能幫你避開 90% 的除錯時間：

> **白話一句話（為什麼「私鑰不落地」這麼重要？）**：  
> 把伺服器憑證的私鑰檔案（`.key`）直接放在 `/etc/nginx/ssl/` 硬碟裡，就像把公司大印直接壓在櫃檯抽屜裡——只要駭客取得一次主機讀檔權限或從備份快照偷走檔案，就能複製這顆大印去外面假冒你的網站。改用 **PKCS#11（Public-Key Cryptography Standards #11，公鑰密碼學標準第 11 號）** 搭配 **HSM（硬體安全模組）** 後，應用程式只負責「把要蓋章的文件（TLS 握手雜湊值）遞進保險箱窗口，請保險箱蓋完章遞出來」，**私鑰本尊永遠不離開安全模組邊界，硬碟上也絕對找不到任何私鑰位元組**。

> **白話一句話（為什麼目前 `softhsm2 2.6.1` 只保護古典 ECDSA 私鑰，而由 Nginx TLS 1.3 提供 `X25519MLKEM768` 抗量子保護？）**：  
> 這是一條**務實的過渡分工界線**：Ubuntu 26.04 所收錄的 `softhsm2`（`2.6.1` 版）目前只實作了古典 RSA 與 ECDSA 演算法，**尚未支援 PKCS#11 3.2 規格的 `ML-DSA`（FIPS 204）或 `ML-KEM`（FIPS 203）原生金鑰**。因此本篇驗證的不是「在 SoftHSM2 裡產生後量子金鑰」，而是企業現階段（2026–2030）最穩健的混合防護架構：**由 PKCS#11／HSM 保護古典 ECDSA `prime256v1` 憑證私鑰不被竊取，同時由前端 Nginx `1.28.3` 與 OpenSSL 3.5+ 在 TLS 1.3 連線層執行 `X25519MLKEM768` 混合金鑰交換，徹底阻斷 HNDL（先竊取後解密）側錄威脅**。

> **白話一句話（什麼是 `URI-in-PEM` 指標檔？為什麼 Nginx `1.28.3` 不能直接寫 `store:pkcs11:...`？）**：  
> OpenSSL 3.5+ 已將舊時代的 ENGINE API 標記為棄用（deprecated）；Ubuntu 26.04 雖仍在 `Universe` 保留傳統相容套件 `libengine-pkcs11-openssl`（`0.4.18-1`），但現代部署已全面改採 OpenSSL 3.x 的 **Provider（提供者）架構**（即 `pkcs11-provider`）。但 Nginx 直到 **`1.29.0+`** 才開始在 `ssl_certificate_key` 原生支援 `store:pkcs11:...` 語法；而 Ubuntu 26.04 官方 `Main` 倉庫收錄的穩定版是 **Nginx `1.28.3`**，只認得傳統 PEM 檔案路徑。為了解決這個銜接落差，`pkcs11-provider` 提供了 **`URI-in-PEM`（URI 封裝 PEM）** 機制——產生一個開頭為 `-----BEGIN PKCS#11 PROVIDER URI-----` 的輕量級指標檔，裡面**只寫了指向 HSM 金鑰的 `pkcs11:` 位址（不含任何私鑰資料）**。Nginx 像往常一樣把這個檔案交給 OpenSSL 讀取，OpenSSL 底層的 `pkcs11-provider` 看到標頭後就會自動接手，轉向 HSM 呼叫簽章。

> **白話一句話（為什麼還要多一層 `p11-kit` 與 `systemd` 環境變數注入？）**：  
> 1. **`p11-kit` 就像驅動程式的萬用轉接頭**：如果讓 OpenSSL 設定直接寫死 SoftHSM2 的 `.so` 路徑，未來採購實體 HSM 時所有服務都要改設定；讓 `pkcs11-provider` 統一指向系統級的 `p11-kit-proxy.so`（`Main`），抽換底層 HSM 時就只要改 `p11-kit` 模組註冊，Nginx 完全不用動。  
> 2. **`systemd` 環境變數注入能救命**：你在 SSH 終端機裡手動 `export OPENSSL_CONF=...` 測試 `nginx -t` 一定會過，但一旦執行 `systemctl restart nginx`，`systemd` 會在乾淨的隔離環境啟動服務，把你手動 `export` 的變數全部清空，導致服務直接失敗。因此必須透過 `/etc/systemd/system/nginx.service.d/pkcs11.conf`（Drop-in 覆寫檔）把環境變數永久寫進服務單元。

---

## 第 1 章：建立 `pqc-hsm-2604` 與 `pqc-cli-2604` 雙容器沙盒

本章全部指令都在 **Ubuntu Desktop 宿主機** 執行。如果先前尚未初始化 LXD，請先參考 [`01_LXD_SANDBOX_AND_PQC_READINESS.md`](01_LXD_SANDBOX_AND_PQC_READINESS.md) 完成 `lxd init --minimal`。

開始建置前，先確認目前作用中的 LXD Project（一般為 `default`），避免容器建錯專案空間。

```bash
# 確認當前所在的 LXD Project
lxc project list
```

接著從 Canonical 官方 `ubuntu:26.04` 映像檔啟動伺服器端 `pqc-hsm-2604` 與用戶端 `pqc-cli-2604`。

```bash
# 建立 Ubuntu 26.04 雙容器沙盒（HSM 伺服器端與用戶端）
lxc launch ubuntu:26.04 pqc-hsm-2604
lxc launch ubuntu:26.04 pqc-cli-2604
```

等待兩座容器的 `cloud-init` 網路與系統初始化完全就緒後，再進行快照與後續軟體安裝，避免發生 APT 鎖定衝突或網路尚未通暢的假性錯誤。

```bash
# 務必等待兩座容器的 cloud-init 完全就緒
lxc exec pqc-hsm-2604 -- cloud-init status --wait
lxc exec pqc-cli-2604 -- cloud-init status --wait
```

在安裝任何測試套件前，為兩座容器建立名為 `clean-base` 的乾淨基準快照，方便隨時一鍵重測。

```bash
# 為雙容器建立 clean-base 基準快照
lxc snapshot pqc-hsm-2604 clean-base
lxc snapshot pqc-cli-2604 clean-base
```

確認雙容器皆為 `RUNNING`、快照數為 `1`，並擷取 `pqc-hsm-2604` 的 IPv4 位址供後續章節使用。

```bash
# 以 pqc- 前綴過濾確認雙容器狀態，並擷取伺服器端 IPv4
lxc list pqc-
HSM_IP=$(lxc list pqc-hsm-2604 -c 4 --format csv | awk '{print $1}')
echo "pqc-hsm-2604 IPv4 = $HSM_IP"
```

---

## 第 2 章：安裝 PKCS#11 元件並建立 SoftHSM2 不可匯出金鑰

本章操作都在 `pqc-hsm-2604` 與 `pqc-cli-2604` 內進行，目標是備妥 PKCS#11 工具鏈、初始化軟體 Token，並產生一把「絕對不可匯出」的 ECDSA `prime256v1` 金鑰。

### 2.1 安裝套件與查驗 Ubuntu 26.04 軟體庫狀態

先在 `pqc-hsm-2604` 更新索引並安裝所需套件（僅採用 Canonical 官方 `Main` 與 `Universe` 倉庫，不安裝舊版 `libengine-pkcs11-openssl`）。

```bash
# 在 pqc-hsm-2604 安裝 PKCS#11、SoftHSM2、Nginx 與 OpenSSL 相關套件
lxc exec pqc-hsm-2604 -- bash -c "
  apt-get update &&
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    softhsm2 pkcs11-provider opensc p11-kit p11-kit-modules nginx openssl
"
```

同樣在用戶端 `pqc-cli-2604` 確認 `openssl` 與 `curl`（皆屬 `Main`）已更新至最新狀態，供第 4 章端到端握手測試使用。

```bash
# 在 pqc-cli-2604 確認用戶端測試工具就緒
lxc exec pqc-cli-2604 -- bash -c "
  apt-get update &&
  DEBIAN_FRONTEND=noninteractive apt-get install -y openssl curl
"
```

接著在 `pqc-hsm-2604` 查驗各套件的版本、Canonical 倉庫歸屬（`Main` vs `Universe`），確認未安裝舊版 `libengine-pkcs11-openssl`（該套件僅保留於 `Universe` 供傳統相容），並核對三個核心 `.so` 函式庫檔案確實存在於標準 Multiarch（多架構）路徑。

```bash
# 查驗關鍵套件版本、倉庫歸屬與共用函式庫實際路徑
lxc exec pqc-hsm-2604 -- bash -c "
  apt-cache policy nginx openssl p11-kit softhsm2 pkcs11-provider opensc libengine-pkcs11-openssl | grep -E '^[a-z0-9-]+:|Installed:|Candidate:|archive.ubuntu.com'
  ls -l \
    /usr/lib/x86_64-linux-gnu/ossl-modules/pkcs11.so \
    /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so \
    /usr/lib/x86_64-linux-gnu/softhsm/libsofthsm2.so
"
```

### 2.2 確認 `p11-kit` 自動掛載 SoftHSM2 模組

Ubuntu 26.04 安裝 `softhsm2` 時，預設會在 `/usr/share/p11-kit/modules/softhsm2.module` 註冊模組定義檔。透過 `p11-kit list-modules` 確認 `p11-kit` 已經能自動看見 SoftHSM2。

```bash
# 檢查 p11-kit 是否已註冊並載入 softhsm2 模組
lxc exec pqc-hsm-2604 -- bash -c "
  cat /usr/share/p11-kit/modules/softhsm2.module
  p11-kit list-modules | grep -A 5 -E 'softhsm|module:'
"
```

### 2.3 設定 SoftHSM2、建立受保護的 PIN 檔與初始化 Token

> **安全實踐提醒**：在真實企業環境中，切勿直接在 shell 指令列中把密碼／PIN 寫在 `pkcs11:` URI 參數裡（例如 `?pin-value=...`），否則密碼會殘留在 `~/.bash_history` 與 `ps` 行程清單中。較佳做法是將 User PIN 存入受權限保護的純文字檔，再讓 `pkcs11-provider` 透過 `file:` 讀取。

先建立 `/etc/nginx/ssl/` 目錄與專屬的 User PIN 檔（示範用 PIN：`123456`、`SO PIN`：`654321`；注意 `pin.txt` 結尾不留多餘空白行），並檢視 `/etc/softhsm/softhsm2.conf` 確認 Token 儲存目錄為 `/var/lib/softhsm/tokens`。

```bash
# 建立 Nginx SSL 目錄、PIN 保護檔並確認 SoftHSM2 設定
lxc exec pqc-hsm-2604 -- bash -c "
  mkdir -p /etc/nginx/ssl
  printf '123456' > /etc/nginx/ssl/pin.txt
  cat /etc/softhsm/softhsm2.conf
"
```

接著使用 `softhsm2-util` 初始化一個名為 `pqc-nginx-token` 的軟體 Token，並用 `softhsm2-util --show-slots` 確認 Token 已掛載成功。

```bash
# 初始化 SoftHSM2 Token（Label: pqc-nginx-token）
lxc exec pqc-hsm-2604 -- bash -c "
  softhsm2-util --init-token --free --label 'pqc-nginx-token' --so-pin 654321 --pin 123456
  softhsm2-util --show-slots
"
```

### 2.4 產生不可匯出的 ECDSA `prime256v1` 金鑰並驗證無法讀出

使用 `opensc` 提供的 `pkcs11-tool`，直接透過 `p11-kit-proxy.so` 在 `pqc-nginx-token` 內產生一把 ECDSA `prime256v1`（`secp256r1`）金鑰對（`--id 01`、`--label pqc-nginx-ecdsa`）。因為金鑰是在 Token 內部產生，且預設不開啟 `CKA_EXTRACTABLE`（可匯出屬性），私鑰從誕生起就不會接觸作業系統檔案系統。

```bash
# 透過 p11-kit-proxy.so 在 Token 內直接產生 ECDSA prime256v1 金鑰對
lxc exec pqc-hsm-2604 -- bash -c "
  pkcs11-tool --module /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so \
    --token-label 'pqc-nginx-token' \
    --login --pin 123456 \
    --keypairgen --key-type EC:prime256v1 \
    --id 01 --label 'pqc-nginx-ecdsa'
  pkcs11-tool --module /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so \
    --token-label 'pqc-nginx-token' \
    --login --pin 123456 \
    --list-objects
"
```

為了眼見為憑，除了透過 `--list-objects` 確認該私鑰屬性已標記為 `Access: sensitive, always sensitive, never extractable`，現在也刻意嘗試用 `pkcs11-tool --read-object --type privkey` 強行讀取剛剛產生的私鑰，驗證工具端會直接拒絕讀取私鑰值（OpenSC `0.27.0` 會回報 `sorry, reading private keys not (yet) supported`）。

```bash
# 實測「私鑰不落地」：嘗試強行讀出私鑰本體（預期工具拒絕讀取私鑰值）
lxc exec pqc-hsm-2604 -- bash -c "
  pkcs11-tool --module /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so \
    --token-label 'pqc-nginx-token' \
    --login --pin 123456 \
    --read-object --type privkey --label 'pqc-nginx-ecdsa'
"
```

### 2.5 處理 `www-data` 執行權限地雷

這是實機部署最容易踩到的坑之一：方才的 Token 初始化與金鑰產生是由 `root` 執行的，而 **Nginx 的 Worker 行程預設是以 `www-data` 身份運行**（`pkcs11-provider` 初始化或存取 Token 檔案與讀取 PIN 檔時皆須具備對應權限）。若不提前調整群組與目錄權限，稍後會出現 `nginx -t` 正常、啟動服務卻讀取不到 Token 的問題。

```bash
# 將 www-data 加入 softhsm 群組，並確保 Token 目錄（含 SetGID）與 PIN 檔權限正確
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

---

## 第 3 章：設定 OpenSSL 3.5+ `pkcs11-provider` 與產出 `URI-in-PEM` 指標檔

完成底層 Token 與權限準備後，接下來要打通 OpenSSL 3.5+ 與 PKCS#11 之間的橋樑，並為 Nginx `1.28.3` 產出專用的 `URI-in-PEM` 指標檔。

### 3.1 建立隔離式 OpenSSL Provider 設定檔 `/etc/ssl/openssl-pkcs11.cnf`

為了不污染系統預設的 `/etc/ssl/openssl.cnf`（避免 `apt`、背景程式等無關工具意外初始化 SoftHSM2），我們建立一份獨立設定檔 `/etc/ssl/openssl-pkcs11.cnf`，同時啟用 `default` 與 `pkcs11` 兩個 Provider，並設定四個關鍵參數：
- `pkcs11-module-path = /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so`：統一透過 `p11-kit` 存取底層 HSM。
- `pkcs11-module-token-pin = file:/etc/nginx/ssl/pin.txt`：自動從受保護的檔案讀取 User PIN，實現無人工介入重啟。
- `pkcs11-module-encode-provider-uri-to-pem = true`：允許 `openssl pkey` 將不可匯出的 PKCS#11 金鑰編碼輸出成 `-----BEGIN PKCS#11 PROVIDER URI-----` 指標檔。
- `pkcs11-module-quirks = no-deinit`：避免 Ubuntu 26.04 的 OpenSSL `3.5.5` 搭配 `pkcs11-provider 1.2.0` 與 `softhsm2 2.6.1` 在 CLI 結束卸載（`C_Finalize`／`dlclose`）階段發生 `Segmentation fault (core dumped)`（Exit Code `139`），確保 `openssl pkey` 與 `openssl req` 正常結束並回傳 `0`。

```bash
# 建立隔離式 OpenSSL PKCS#11 Provider 設定檔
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

### 3.2 驗證 OpenSSL 3.5+ 成功載入 `pkcs11-provider` 並辨識 Token 金鑰

透過環境變數 `OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf` 測試 OpenSSL 是否正確載入 `pkcs11` Provider，並以標準 RFC 7512 PKCS#11 URI 查詢金鑰公開資訊。

```bash
# 驗證 OpenSSL 載入 pkcs11 provider 並可透過 URI 檢視 Token 金鑰
lxc exec pqc-hsm-2604 -- bash -c "
  OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf openssl list -providers
  OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf openssl pkey \
    -in 'pkcs11:token=pqc-nginx-token;object=pqc-nginx-ecdsa;type=private' \
    -noout -text
"
```

### 3.3 產出 `URI-in-PEM` 指標檔（不含任何私鑰本體）

因為前面已啟用 `pkcs11-module-encode-provider-uri-to-pem = true`，現在只要用 `openssl pkey` 指定 `-in "pkcs11:..."` 並輸出到 `/etc/nginx/ssl/pqc-hsm-key.pem`，`pkcs11-provider` 就會自動寫出一份只包含 PKCS#11 URI 的指標檔。接著我們用 `cat` 檢查檔案內容，並測試在**不載入 `pkcs11-provider`**（即使用系統預設 `/etc/ssl/openssl.cnf`）時是否無法被解析——證明檔案內真的沒有任何傳統私鑰資料。

```bash
# 產出 URI-in-PEM 指標檔，檢視內容並驗證其無法在無 pkcs11-provider 下獨立使用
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

### 3.4 以 Token 內私鑰直接簽發伺服器測試憑證

接下來使用 `openssl req -new -x509` 並將 `-key` 指向 `URI-in-PEM` 指標檔（或直接填 `pkcs11:` URI），讓 OpenSSL 透過 `pkcs11-provider` 請求 SoftHSM2 用內部私鑰完成憑證自簽（簽發包含 `pqc-hsm-2604` IPv4 位址的 SAN 憑證 `/etc/nginx/ssl/pqc-hsm-cert.pem`）。

```bash
# 透過 pkcs11-provider 呼叫 SoftHSM2 內部私鑰簽發含 SAN IP 的測試憑證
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

---

## 第 4 章：整合 Nginx `1.28.3`（TLS 1.3 `X25519MLKEM768`）與 Systemd 環境注入

這一步要讓 **Nginx `1.28.3`** 在 `systemd` 控管下穩定載入 `URI-in-PEM` 指標檔，同時於 TLS 1.3 連線層啟用抗量子混合金鑰交換 `X25519MLKEM768`。

### 4.1 建立 Nginx TLS 1.3 混合 PQC ＋ PKCS#11 站台設定

先寫入 `/etc/nginx/sites-available/pqc-hsm` 並停用 `default` 站台。注意設定重點：
- `ssl_certificate_key` **必須指向 `/etc/nginx/ssl/pqc-hsm-key.pem`（URI-in-PEM 指標檔）**；Ubuntu 26.04 收錄的 Nginx `1.28.3` 若寫成 `store:pkcs11:...` 會直接報錯，該語法要到 Nginx `1.29.0+` 才支援。
- `ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;`：同時優先提供 NIST Level 3（`X25519MLKEM768`）與 CNSA 2.0 Level 5（`SecP384r1MLKEM1024`）抗量子混合群組，並保留 `prime256v1` 相容曲線。

```bash
# 建立 Nginx 站台設定並啟用 TLS 1.3 混合 PQC 與 URI-in-PEM 金鑰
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

先嘗試在帶有 `OPENSSL_CONF` 的手動 Shell 中執行 `nginx -t` 測試設定檔語法。此時 `nginx -t` 會通過，但若直接跑 `systemctl restart nginx` 尚未設定 Drop-in 前就會失敗——我們先驗證 `nginx -t` 語法本身沒問題。

```bash
# 驗證帶有 OPENSSL_CONF 時的 Nginx 設定檔語法
lxc exec pqc-hsm-2604 -- bash -c "
  OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf SOFTHSM2_CONF=/etc/softhsm/softhsm2.conf nginx -t
"
```

### 4.2 建立 Systemd Drop-in 注入環境變數（破解 `nginx -t` 過、服務卻起不來）

建立 `/etc/systemd/system/nginx.service.d/pkcs11.conf`，將 `OPENSSL_CONF` 與 `SOFTHSM2_CONF` 正式注入 `nginx.service` 的執行環境，再重載 `systemd` 並重啟 Nginx。

```bash
# 建立 systemd drop-in 注入 OPENSSL_CONF 與 SOFTHSM2_CONF 並重啟 Nginx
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

### 4.3 跨容器端到端混合 PQC + HSM 握手實測

回到 **Ubuntu Desktop 宿主機**，從用戶端容器 `pqc-cli-2604` 對 `pqc-hsm-2604` 的 `$HSM_IP:443` 發起連線：
1. 使用 `curl -k` 驗證 HTTPS 回應文字正常。
2. 使用 `openssl s_client -tls1_3 -groups X25519MLKEM768` 驗證同時達成 **TLS 1.3 `X25519MLKEM768` 抗量子混合金鑰交換** 與 **ECDSA 256-bit（HSM 託管）憑證簽章**。

```bash
# 從用戶端容器 pqc-cli-2604 進行跨容器 HTTPS 與 TLS 1.3 X25519MLKEM768 握手實測
HSM_IP=$(lxc list pqc-hsm-2604 -c 4 --format csv | awk '{print $1}')
lxc exec pqc-cli-2604 -- bash -c "
  echo '=== 4.3.1 curl HTTPS 回應測試 ==='
  curl -ks https://$HSM_IP/
  echo '=== 4.3.2 OpenSSL s_client 混合群組交涉測試 ==='
  openssl s_client -connect $HSM_IP:443 -tls1_3 -groups X25519MLKEM768 </dev/null 2>&1 \
    | grep -E 'Protocol|Cipher|Negotiated TLS1.3 group|Peer signature type|Server public key'
"
```

### 4.4 反向負面測試：證實 Nginx 真的依賴 HSM Token 簽章

為了百分之百確定 Nginx 不是偷偷從某個快取或本機金鑰檔案載入私鑰，我們做一個簡短的破壞性測試：暫時將 `/etc/nginx/ssl/pin.txt` 改名為 `pin.txt.bak`（使 `pkcs11-provider` 無法登入 SoftHSM2 Token），嘗試重啟 Nginx，預期必定失敗；隨後立刻復原並重啟確認恢復正常。

```bash
# 反向驗證：暫時移除 PIN 檔後重啟 Nginx（預期失敗），隨後復原驗證服務恢復
lxc exec pqc-hsm-2604 -- bash -c "
  mv /etc/nginx/ssl/pin.txt /etc/nginx/ssl/pin.txt.bak
  systemctl restart nginx 2>&1 || echo '[預期結果] 缺乏 Token PIN 無法存取 HSM，Nginx 啟動失敗'
  mv /etc/nginx/ssl/pin.txt.bak /etc/nginx/ssl/pin.txt
  systemctl restart nginx
  systemctl is-active nginx
"
```

---

## 第 5 章：企業實務規劃 — 實體 HSM 抽換與金鑰災難復原（DR）

在沙盒完成「私鑰不落地 + 混合 PQC TLS」驗證後，推向生產環境時最常被管理層與資安稽核追問兩個問題：**「之後真的買了實體 HSM 要怎麼換？」** 與 **「HSM 整台燒掉或 PIN 遺失時怎麼救？」**

### 5.1 實體 HSM 無感抽換：只改 `p11-kit` 或 `pkcs11-module-path`，不動 Nginx

因為本架構在 Nginx 與底層密碼模組之間隔了 **`URI-in-PEM` → `pkcs11-provider` → `p11-kit`** 三層標準介面，從軟體模擬（SoftHSM2）遷移到實體 HSM 時，**`nginx.conf`、站台設定與應用程式碼一行都不必修改**：

1. **安裝實體 HSM 廠商提供的 PKCS#11 驅動程式 `.so`**（例如 Thales Luna `libCryptoki2_64.so`、Entrust nShield `libcknfast.so`、Utimaco `libcs_pkcs11_R3.so` 或 YubiHSM `yubihsm_pkcs11.so`）。
2. **切換方式 A（推薦，`p11-kit` 層抽換）**：在 `/etc/pkcs11/modules/` 新增廠商 `.module` 設定檔（指向廠商 `.so`），並停用或移除測試用 `softhsm2.module`，`/etc/ssl/openssl-pkcs11.cnf` 完全維持指向 `p11-kit-proxy.so`。
3. **切換方式 B（直接替換 `pkcs11-module-path`）**：若環境不使用 `p11-kit` 代理，僅需修改 `/etc/ssl/openssl-pkcs11.cnf` 的 `pkcs11-module-path = /opt/vendor/lib/libhsm_pkcs11.so` 並重載服務。
4. **確保 URI 識別一致**：於實體 HSM 預先匯入或產生相同 `token` Label 與 `object` Label 的金鑰，或重新執行一次第 3.3 節指令更新 `URI-in-PEM` 指標檔即可。

| 比較項目 | SoftHSM2 模擬環境（本指南 PoC） | 實體 HSM 生產環境（Production） |
| :--- | :--- | :--- |
| **底層驅動模組** | `/usr/lib/x86_64-linux-gnu/softhsm/libsofthsm2.so` | 廠商專用 `.so`（透過 `p11-kit` 或 `pkcs11-module-path` 抽換） |
| **私鑰實體存放處** | `/var/lib/softhsm/tokens/`（宿主機硬碟檔案，僅適合架構 PoC） | FIPS 140-3 Level 3 防竄改硬體晶片內部記憶體 |
| **PQC 演算法支援度** | `softhsm2 2.6.1` 僅支援古典 RSA/ECDSA；PQC 由 Nginx TLS 層分擔 | 新世代商用 HSM 韌體陸續支援 PKCS#11 3.2 `ML-DSA` / `ML-KEM` |
| **Nginx 站台設定異動** | — | **零異動**（沿用相同的 `URI-in-PEM` 檔案路徑與 TLS 1.3 設定） |

### 5.2 PIN 檔案保護強化與金鑰災難復原（DR）策略比較

使用 `pkcs11-module-token-pin = file:/etc/nginx/ssl/pin.txt` 能讓 Nginx 在無人值守（例如主機重開機或 `certbot` 續約重載）時自動解鎖 Token，但若缺乏配套防護，攻擊者取得 `root` 權限仍可能同時讀出 `pin.txt` 與連線操作 HSM。實務上須搭配以下防護與 DR 策略：

- **PIN 檔案存取硬化**：嚴格設定 `chown root:www-data`、`chmod 0440`（唯讀），禁止寫入任何版本控制系統（Git）；進階生產環境建議將 PIN 檔掛載於純記憶體 `tmpfs`，或改用 `systemd` 的 `LoadCredential=` 機制於啟動期動態注入，減少靜態磁碟殘留。
- **權責分離（SO PIN vs User PIN）**：`SO PIN`（Security Officer，安全管理員 PIN）只用於初始化與輪替設定並離線鎖入實體金庫；日常 Nginx 僅使用最小權限的 `User PIN`。
- **金鑰災難復原（DR）與高可用（HA）設計**：HSM 內的私鑰依規定「不可匯出明文」，因此傳統 `cp` 或快照備份檔案無法還原硬體金鑰，必須從以下四種企業方案中依 RTO/RPO 選擇：

| DR / 備援策略 | 運作機制 | 優點與 RTO / RPO | 限制與適用建議 |
| :--- | :--- | :--- | :--- |
| **1. HSM Cluster 主動－主動（HA）同步** | 兩台以上實體 HSM 透過加密專線自動鏡像金鑰物件與狀態 | **RTO 秒級、RPO = 0**；單台故障自動無縫切換，維運無感 | 硬件與授權成本最高；金融交易核心與大型 PKI Root/Issuing CA 必備 |
| **2. M-of-N 門檻切分離線加密封裝備份** | 透過實體 HSM 的 Key Wrapping（金鑰封裝）將私鑰加密後匯出，並由 `M-of-N` 智慧卡持有人共同保管解鎖授權 | **零明文外洩風險**；即使單一機房全毀，仍可在備援硬體重建原身分私鑰 | 復原需人工插卡核對（RTO 小時級）；適合長效期 Root CA、程式碼簽章等不可替換之高價值金鑰 |
| **3. 結合短效憑證與 ACME 自動重簽（無狀態 DR）** | **不備份終端伺服器（Leaf）私鑰**；節點故障時由新主機重新在本地 HSM 產生新私鑰，透過 ACME 自動領取新憑證（見指南 `07`） | **無需跨區同步私鑰、擴展性最高**；徹底消除私鑰備份外洩面 | 依賴內部 PKI／ACME 服務本身具備 HA；**最推薦用於前端 Nginx／API 閘道微服務集群** |
| **4. SoftHSM2 目錄備份（僅限實驗／非機敏測試）** | 直接備份 `/var/lib/softhsm/tokens/` 與 `/etc/softhsm/softhsm2.conf` | 零硬體成本，LXD 快照即可秒級還原 | **不具備硬體防竄改保護**；嚴禁宣稱符合高機敏合規或用於正式生產環境 Root CA |

---

## 第 6 章：實驗後環境清除

完成所有步驟實測並收集完終端機輸出後，回到 **Ubuntu Desktop 宿主機** 強制刪除本次建立的 `pqc-hsm-2604` 與 `pqc-cli-2604` 兩座容器（含其快照與儲存空間），並以 `lxc list pqc-` 確認已完全清除。

```bash
# 強制刪除本次實驗用雙容器並確認清單已清空
lxc delete --force pqc-hsm-2604 pqc-cli-2604
lxc list pqc-
```

---

## 第 7 章：實機驗證日誌

> 以下輸出皆採集自遠端 Ubuntu `26.04.1 LTS` 測試主機（`demo-ubuntu`）之 LXD `6.10.3 LTS` 隔離容器實測，逐字保留原始終端機輸出，未做任何人工美化或編造（僅依前綴 `pqc-` 過濾無關實例與專案）。

### 7.1 第 1 章：雙容器建置與 `clean-base` 快照輸出

- **執行日期**：2026-12-13
- **宿主機／LXD 版本**：`demo-ubuntu`｜`Ubuntu 26.04.1 LTS (Resolute Raccoon)`｜`LXD Client/Server 6.10.3 LTS`（Project：`default`）
- **終端輸出**：

```text
Launching pqc-hsm-2604
Launching pqc-cli-2604
status: done
status: done
+--------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
|     NAME     |  STATE  |        IPV4         |                     IPV6                      |   TYPE    | SNAPSHOTS |
+--------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
| pqc-cli-2604 | RUNNING | 10.28.93.140 (eth0) | fd42:e001:314f:f19d:216:3eff:fe41:6344 (eth0) | CONTAINER | 1         |
+--------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
| pqc-hsm-2604 | RUNNING | 10.28.93.215 (eth0) | fd42:e001:314f:f19d:216:3eff:fe30:b141 (eth0) | CONTAINER | 1         |
+--------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
pqc-hsm-2604 IPv4 = 10.28.93.215
```

### 7.2 第 2 章：套件安裝、SoftHSM2 初始化、不可匯出驗證與 `www-data` 權限輸出

- **執行日期**：2026-12-13
- **終端輸出**：

```text
nginx:
  Installed: 1.28.3-2ubuntu1.14
  Candidate: 1.28.3-2ubuntu1.14
        500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
openssl:
  Installed: 3.5.5-1ubuntu3.8
  Candidate: 3.5.5-1ubuntu3.8
        500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
p11-kit:
  Installed: 0.26.2-2
  Candidate: 0.26.2-2
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
softhsm2:
  Installed: 2.6.1-3
  Candidate: 2.6.1-3
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
pkcs11-provider:
  Installed: 1.2.0-1
  Candidate: 1.2.0-1
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
opensc:
  Installed: 0.27.0~rc1-1
  Candidate: 0.27.0~rc1-1
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
libengine-pkcs11-openssl:
  Installed: (none)
  Candidate: 0.4.18-1
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
-rw-r--r-- 1 root root 577824 Feb 19  2026 /usr/lib/x86_64-linux-gnu/ossl-modules/pkcs11.so
lrwxrwxrwx 1 root root     19 Feb 21  2026 /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so -> libp11-kit.so.0.4.8
-rw-r--r-- 1 root root 941088 Jul  9  2025 /usr/lib/x86_64-linux-gnu/softhsm/libsofthsm2.so
# This file describes how to load the pk11 module
# See: http://p11-glue.freedesktop.org/doc/p11-kit/config.html

module: /usr/lib/x86_64-linux-gnu/softhsm/libsofthsm2.so
module: p11-kit-trust
    path: /usr/lib/x86_64-linux-gnu/pkcs11/p11-kit-trust.so
    uri: pkcs11:library-description=PKCS%2311%20Kit%20Trust%20Module;library-manufacturer=PKCS%2311%20Kit
    library-description: PKCS#11 Kit Trust Module
    library-manufacturer: PKCS#11 Kit
    library-version: 0.26
--
module: opensc-pkcs11
    path: /usr/lib/x86_64-linux-gnu/pkcs11/opensc-pkcs11.so
    uri: pkcs11:library-description=OpenSC%20smartcard%20framework;library-manufacturer=OpenSC%20Project
    library-description: OpenSC smartcard framework
    library-manufacturer: OpenSC Project
    library-version: 0.27
module: softhsm2
    path: /usr/lib/x86_64-linux-gnu/softhsm/libsofthsm2.so
    uri: pkcs11:library-description=Implementation%20of%20PKCS11;library-manufacturer=SoftHSM
    library-description: Implementation of PKCS11
    library-manufacturer: SoftHSM
    library-version: 2.6
    token: 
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
Slot 0 has a free/uninitialized token.
The token has been initialized and is reassigned to slot 565080020
Available slots:
Slot 565080020
    Slot info:
        Description:      SoftHSM slot ID 0x21ae6fd4                                      
        Manufacturer ID:  SoftHSM project                 
        Hardware version: 2.6
        Firmware version: 2.6
        Token present:    yes
    Token info:
        Manufacturer ID:  SoftHSM project                 
        Model:            SoftHSM v2      
        Hardware version: 2.6
        Firmware version: 2.6
        Serial number:    e839028d21ae6fd4
        Initialized:      yes
        User PIN init.:   yes
        Label:            pqc-nginx-token                 
Slot 1
    Slot info:
        Description:      SoftHSM slot ID 0x1                                             
        Manufacturer ID:  SoftHSM project                 
        Hardware version: 2.6
        Firmware version: 2.6
        Token present:    yes
    Token info:
        Manufacturer ID:  SoftHSM project                 
        Model:            SoftHSM v2      
        Hardware version: 2.6
        Firmware version: 2.6
        Serial number:                    
        Initialized:      no
        User PIN init.:   no
        Label:                                            
Key pair generated:
Private Key Object; EC
  label:      pqc-nginx-ecdsa
  ID:         01
  Usage:      decrypt, sign, signRecover, unwrap, derive
  Access:     sensitive, always sensitive, never extractable, local
  uri:        pkcs11:model=SoftHSM%20v2;manufacturer=SoftHSM%20project;serial=e839028d21ae6fd4;token=pqc-nginx-token;id=%01;object=pqc-nginx-ecdsa;type=private
Public Key Object; EC  EC_POINT 256 bits
  EC_POINT:   044104bd7d804fde6b0d6f482b3f4ef835fda14e9bc06f1e468ed055c84c8c0bd37e9341453afd13719745a57e4073e977980b987270d4e53cf4e6030479c478c103aa
  EC_PARAMS:  06082a8648ce3d030107 ("prime256v1" OID:"1.2.840.10045.3.1.7")
  label:      pqc-nginx-ecdsa
  ID:         01
  Usage:      encrypt, verify, verifyRecover, wrap, derive
  Access:     local
  uri:        pkcs11:model=SoftHSM%20v2;manufacturer=SoftHSM%20project;serial=e839028d21ae6fd4;token=pqc-nginx-token;id=%01;object=pqc-nginx-ecdsa;type=public
Private Key Object; EC
  label:      pqc-nginx-ecdsa
  ID:         01
  Usage:      decrypt, sign, signRecover, unwrap, derive
  Access:     sensitive, always sensitive, never extractable, local
  uri:        pkcs11:model=SoftHSM%20v2;manufacturer=SoftHSM%20project;serial=e839028d21ae6fd4;token=pqc-nginx-token;id=%01;object=pqc-nginx-ecdsa;type=private
Public Key Object; EC  EC_POINT 256 bits
  EC_POINT:   044104bd7d804fde6b0d6f482b3f4ef835fda14e9bc06f1e468ed055c84c8c0bd37e9341453afd13719745a57e4073e977980b987270d4e53cf4e6030479c478c103aa
  EC_PARAMS:  06082a8648ce3d030107 ("prime256v1" OID:"1.2.840.10045.3.1.7")
  label:      pqc-nginx-ecdsa
  ID:         01
  Usage:      encrypt, verify, verifyRecover, wrap, derive
  Access:     local
  uri:        pkcs11:model=SoftHSM%20v2;manufacturer=SoftHSM%20project;serial=e839028d21ae6fd4;token=pqc-nginx-token;id=%01;object=pqc-nginx-ecdsa;type=public
sorry, reading private keys not (yet) supported
uid=33(www-data) gid=33(www-data) groups=33(www-data),986(softhsm)
-rw-r----- 1 root www-data    6 Dec 12 16:47 /etc/nginx/ssl/pin.txt
drwxrws--- 3 root softhsm  4096 Dec 12 16:47 /var/lib/softhsm/tokens
```

### 7.3 第 3 章：`pkcs11-provider` 載入、`URI-in-PEM` 產出與自簽憑證輸出

- **執行日期**：2026-12-13
- **終端輸出**：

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
URI pkcs11:model=SoftHSM%20v2;manufacturer=SoftHSM%20project;serial=e839028d21ae6fd4;token=pqc-nginx-token;id=%01;object=pqc-nginx-ecdsa;type=private
-----BEGIN PKCS#11 PROVIDER URI-----
MIGvGhlQS0NTIzExIFByb3ZpZGVyIFVSSSB2MS4wDIGRcGtjczExOm1vZGVsPVNv
ZnRIU00lMjB2MjttYW51ZmFjdHVyZXI9U29mdEhTTSUyMHByb2plY3Q7c2VyaWFs
PWU4MzkwMjhkMjFhZTZmZDQ7dG9rZW49cHFjLW5naW54LXRva2VuO2lkPSUwMTtv
YmplY3Q9cHFjLW5naW54LWVjZHNhO3R5cGU9cHJpdmF0ZQ==
-----END PKCS#11 PROVIDER URI-----
--- 未載入 pkcs11-provider 解析測試（預期失敗）---
Could not find private key of key from /etc/nginx/ssl/pqc-hsm-key.pem
4037E3497A770000:error:1608010C:STORE routines:ossl_store_handle_load_result:unsupported:../crypto/store/store_result.c:160:provider=default
4037E3497A770000:error:1608010C:STORE routines:ossl_store_handle_load_result:unsupported:../crypto/store/store_result.c:160:provider=default
4037E3497A770000:error:1E08010C:DECODER routines:OSSL_DECODER_from_bio:unsupported:../crypto/encode_decode/decoder_lib.c:104:No supported data to decode. Input structure: EncryptedPrivateKeyInfo
4037E3497A770000:error:1608010C:STORE routines:ossl_store_handle_load_result:unsupported:../crypto/store/store_result.c:160:provider=default
[預期結果] 無 pkcs11-provider 無法解析 URI-in-PEM，檔案內無私鑰本體
    DNS:pqc-hsm-2604, IP Address:10.28.93.215
        Subject: CN=pqc-hsm-2604
            Public Key Algorithm: id-ecPublicKey
                DNS:pqc-hsm-2604, IP Address:10.28.93.215
```

### 7.4 第 4 章：Nginx `1.28.3` Systemd Drop-in、跨容器 `X25519MLKEM768` 握手與負面測試輸出

- **執行日期**：2026-12-13
- **終端輸出**：

```text
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
active
Environment=OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf SOFTHSM2_CONF=/etc/softhsm/softhsm2.conf
=== 4.3.1 curl HTTPS 回應測試 ===
Ubuntu 26.04 Nginx 1.28.3 + PKCS#11 HSM + X25519MLKEM768 OK
=== 4.3.2 OpenSSL s_client 混合群組交涉測試 ===
Peer signature type: ecdsa_secp256r1_sha256
Negotiated TLS1.3 group: X25519MLKEM768
New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384
Protocol: TLSv1.3
Server public key is 256 bit
Job for nginx.service failed because the control process exited with error code.
See "systemctl status nginx.service" and "journalctl -xeu nginx.service" for details.
[預期結果] 缺乏 Token PIN 無法存取 HSM，Nginx 啟動失敗
active
```

### 7.5 第 6 章：實驗後環境清除輸出

- **執行日期**：2026-12-13
- **終端輸出**：

```text
+------+-------+------+------+------+-----------+
| NAME | STATE | IPV4 | IPV6 | TYPE | SNAPSHOTS |
+------+-------+------+------+------+-----------+
```
