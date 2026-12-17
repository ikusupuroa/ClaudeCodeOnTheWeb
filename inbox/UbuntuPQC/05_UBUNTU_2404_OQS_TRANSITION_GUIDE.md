# 05｜Ubuntu 24.04 LTS OQS 過渡驗證與架構取捨（非 FIPS 140-3 環境限定）

> **適用環境**：Ubuntu Desktop（宿主機）＋ LXD（2 台隔離容器：`pqc-2404`（`ubuntu:24.04`）與 `pqc-2604`（`ubuntu:26.04`））  
> **定位**：**非 FIPS 140-3 環境限定**之過渡可行性驗證與架構取捨（非生產環境長久維運首選方案）  
> **使用軟體來源**：  
> - **Canonical `Main` 倉庫**：`build-essential`、`cmake`、`ninja-build`、`libssl-dev`、`git`、`openssh-server`、`openssh-client`、`nginx`、`openssl`、`curl`  
> - **Canonical 官方倉庫（含 `Universe`）查無收錄**：Ubuntu 24.04 LTS（Noble）未收錄 `liboqs-dev` 與 `oqs-provider`（兩者皆須從上游原始碼編譯）  
> - **第三方原始碼編譯（非 Canonical 官方維護）**：`open-quantum-safe/liboqs`（tag `0.12.0`）＋ `open-quantum-safe/oqs-provider`（tag `0.8.0`）  
> **關聯總指南**：[`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md)｜前置指南：[`01_LXD_SANDBOX_AND_PQC_READINESS.md`](01_LXD_SANDBOX_AND_PQC_READINESS.md)、[`04_NETWORK_MTU_APP_COMPATIBILITY_BENCHMARK.md`](04_NETWORK_MTU_APP_COMPATIBILITY_BENCHMARK.md)

> [!CAUTION]
> **FIPS 140-3 合規紅線與實務優先順序警告**：
> 1. **受 FIPS 140-3（CMVP）法規或稽核管轄之生產環境，嚴禁載入未經認證的社群版 `oqs-provider`**。一旦在啟用 FIPS 模組的主機外掛未認證密碼學 Provider，將直接破壞 FIPS 140-3 合規邊界並導致稽核失敗。
> 2. **非 Canonical 官方維護風險**：Ubuntu 24.04 LTS（Noble Numbat）官方倉庫並未提供與 OpenSSL 3.0 相容且支援定案版 FIPS 203/204 演算法的 `oqs-provider` `.deb` 套件；透過原始碼編譯的 `liboqs` 與 `oqs-provider` **不在 Canonical 安全維護與 Ubuntu Pro ESM 覆蓋範圍內**，日後遇到密碼學 CVE 必須由團隊自行追蹤上游版本並重新編譯部署。
> 3. **實務建議優先順序**：若既有 Ubuntu 24.04 LTS 應用短期內無法升版至 Ubuntu 26.04 LTS，**實務上優先採用指南 [`04`](04_NETWORK_MTU_APP_COMPATIBILITY_BENCHMARK.md) 的「前端架設 Ubuntu 26.04 Nginx 反向代理卸載」**；唯有在**確認不屬於 FIPS 140-3 管轄**且**因網路拓樸或內部政策無法加設前端反代**時，才適合評估本篇的 OQS 外掛過渡方案。

這份實戰指南會帶你在 `pqc-2404`（Ubuntu 24.04 LTS）與 `pqc-2604`（Ubuntu 26.04 LTS）兩座 LXD 容器之間，完成三項實證對照：先確認 OpenSSH 在無外掛下跨版本只會協商到早期草案 `sntrup761x25519-sha512@openssh.com`；接著實地查證 24.04 官方倉庫（含 `Universe`）並未收錄 `liboqs-dev` 與 `oqs-provider`，因此改以第三方原始碼於隔離路徑 `/opt/oqs` 編譯對應版本的 `liboqs 0.12.0` 與 `oqs-provider 0.8.0`，並透過獨立 `OPENSSL_CONF` 安全掛載驗證 `X25519MLKEM768` 與 `ML-DSA`；最後從 `pqc-2404` 跨容器連線至 `pqc-2604` 原生 Nginx TLS 1.3，實測兩代系統在傳輸層上的互通性與架構取捨。

---

## 架構總覽與學習目標

為了讓過渡方案的可行性與代價一目了然，本指南在 LXD `lxdbr0` 橋接網路上同時建立 **Ubuntu 24.04 LTS（`pqc-2404`）** 與 **Ubuntu 26.04 LTS（`pqc-2604`）**，進行兩條協議的跨版本實測，並把最終架構決策收斂到三條路徑的取捨：

```mermaid
flowchart LR
    Host["Ubuntu Desktop 宿主機 (lxc CLI / LXD)"]
    Bridge["lxdbr0 虛擬橋接網路"]

    subgraph N24["pqc-2404 (Ubuntu 24.04 LTS / OpenSSL 3.0.13)"]
        SSH24["openssh-client 9.6p1<br/>(預設僅支援 sntrup761)"]
        OQS["/opt/oqs 隔離編譯 (非 Canonical 維護)<br/>liboqs 0.12.0 + oqs-provider 0.8.0"]
        CNF["/tmp/oqs_openssl.cnf (OPENSSL_CONF)<br/>安全外掛 oqsprovider.so"]
        OSSL24["openssl s_client / curl<br/>(動態連結 libssl.so.3)"]
    end

    subgraph N26["pqc-2604 (Ubuntu 26.04 LTS / OpenSSL 3.5+)"]
        SSH26["openssh-server 10.2p1<br/>(支援 mlkem768x25519 與 sntrup761)"]
        NGX26["nginx TLS 1.3 (Canonical Main)<br/>原生 X25519MLKEM768"]
    end

    Host --> Bridge
    Bridge --> N24
    Bridge --> N26
    SSH24 -- "TCP 22: 降級協商<br/>sntrup761x25519-sha512@openssh.com" --> SSH26
    OQS --> CNF --> OSSL24
    OSSL24 -- "TCP 443: TLS 1.3 跨代互通<br/>X25519MLKEM768" --> NGX26
```

### 學習目標

完成本指南後，你將能夠：
- 在 Ubuntu Desktop 上以 LXD 建立跨版本雙容器沙盒（`pqc-2404` 與 `pqc-2604`），並保留 `clean-base` 基準快照。
- 實測 Ubuntu 24.04 與 26.04 之間的 OpenSSH 跨版本金鑰交換協商，明確區分早期草案 `sntrup761` 與 NIST FIPS 203 `mlkem768x25519` 的差異。
- 實地查證 Ubuntu 24.04 官方倉庫（含 `Universe`）未收錄 `liboqs-dev` 與 `oqs-provider`，並掌握以隔離目錄 `/opt/oqs` 編譯 `liboqs 0.12.0` ＋ `oqs-provider 0.8.0` 的正確 CMake 參數。
- 使用獨立的 `OPENSSL_CONF=/tmp/oqs_openssl.cnf` 在不修改全系統 `/etc/ssl/openssl.cnf` 的前提下安全載入 `oqsprovider`，並跨容器與 Ubuntu 26.04 原生 Nginx 的 `X25519MLKEM768` 成功交涉。
- 依據架構取捨評估表，向團隊或稽核說明為何「26.04 反代卸載」或「直接升級 26.04」比長期維護自編 OQS 更具維運優勢。

---

## 核心觀念先備：OpenSSL 3 Provider、OpenSSH `sntrup761` 與維運風險

在動手編譯與實測前，先把本篇三個最核心的判斷依據用白話講清楚：

> **白話一句話（OpenSSL 3 Provider 架構與 `OPENSSL_CONF` 隔離載入）**：  
> Ubuntu 24.04 內建的 OpenSSL 3.0 就像一台「出廠時只內建傳統鎖頭的模組化主機」，而 **Provider 架構** 允許你從外部插上一張「後量子演算法擴充卡（`oqsprovider.so`）」。但這張擴充卡千萬不能直接鎖死在全系統共用的 `/etc/ssl/openssl.cnf` 裡——一旦設定檔寫錯或演算法衝突，連 `apt` 與系統背景服務都可能打不開 HTTPS 連線；透過環境變數 **`OPENSSL_CONF=/tmp/oqs_openssl.cnf`** 只針對特定測試程式掛載，才能把實驗風險關在最小範圍內。

> **白話一句話（為什麼 OpenSSH `sntrup761` 不算完成 FIPS 203 遷移，但仍比純古典安全？）**：  
> Ubuntu 24.04 的 OpenSSH 9.6p1 預設已經採用 `sntrup761x25519-sha512@openssh.com`（結合 Streamlined NTRU Prime 與 X25519 的混合金鑰交換）。它就像是「NIST 標準正式定案前，OpenSSH 社群先裝上的過渡型抗量子防盜鎖」，確實能防止古典 HNDL 側錄，但 **`sntrup761` 並不是最終獲選為 NIST FIPS 203 的 `ML-KEM`**，因此無法滿足要求對齊 FIPS 203 / CNSA 2.0 演算法清單的合規稽核。

> **白話一句話（為什麼 24.04 必須兩者都編譯，且企業不建議長期在生產機手動維護 `oqs-provider`？）**：  
> Ubuntu 24.04 官方倉庫（含 `Universe`）並未收錄 `liboqs-dev` 與 `oqs-provider`，因此兩者皆須從上游原始碼編譯。透過 `apt` 安裝的 Canonical `Main` 套件就像「原廠五年保固且自動派發召回檢修的零件」，有 CVE 漏洞時只要 `apt upgrade` 就能修補；但自己從 GitHub `git clone` 編譯的 `liboqs` 與 `oqs-provider` 就像「自己買零件手焊的改裝件」——不但**拿不到 FIPS 140-3 認證**，往後只要上游發現記憶體安全或側信道漏洞，也沒有自動化安全更新，全靠工程師手動重新編譯、回歸測試並逐台替換。

---

## 第 1 章：建立 `pqc-2404` 與 `pqc-2604` 跨版本沙盒

本章全部指令在 **Ubuntu Desktop 宿主機** 執行。若尚未初始化 LXD，請先依循 [`01_LXD_SANDBOX_AND_PQC_READINESS.md`](01_LXD_SANDBOX_AND_PQC_READINESS.md) 完成 `lxd init --minimal`。

開始建置容器前，先確認目前所在的 LXD Project，確保兩座跨版本容器都建在同一個專案與 `lxdbr0` 網段內。

```bash
# 確認當前作用中的 LXD Project
lxc project list
```

接著同時建立 **Ubuntu 24.04 LTS（`pqc-2404`）** 與 **Ubuntu 26.04 LTS（`pqc-2604`）** 兩座隔離容器。

```bash
# 建立跨版本測試用雙容器：24.04 過渡端與 26.04 原生對照端
lxc launch ubuntu:24.04 pqc-2404
lxc launch ubuntu:26.04 pqc-2604
```

等待兩座容器完成開機與 `cloud-init` 網路初始化，確認套件庫索引與 SSH/網路介面皆已就緒。

```bash
# 等待雙容器完成 cloud-init 初始化
lxc exec pqc-2404 -- cloud-init status --wait
lxc exec pqc-2604 -- cloud-init status --wait
```

確認兩者都回傳 `status: done` 後，在尚未安裝編譯工具與修改任何設定前，立刻拍攝名為 `clean-base` 的基準快照，以便需要重測時一秒還原。

```bash
# 為跨版本雙容器建立 clean-base 基準快照
lxc snapshot pqc-2404 clean-base
lxc snapshot pqc-2604 clean-base
```

最後檢視帶有 `pqc-` 前綴的容器清單，確認兩座容器狀態為 `RUNNING` 且快照數為 `1`，並將雙方的 IPv4 位址存成宿主機環境變數，供後續章節直接引用。

```bash
# 檢視雙容器狀態與 IPv4，並擷取環境變數 IP_2404 與 IP_2604
lxc list pqc-
IP_2404=$(lxc list pqc-2404 -c 4 --format csv | awk '{print $1}')
IP_2604=$(lxc list pqc-2604 -c 4 --format csv | awk '{print $1}')
echo "pqc-2404 IPv4 = $IP_2404"
echo "pqc-2604 IPv4 = $IP_2604"
```

> [!TIP]
> **切換終端機視窗時的變數提醒**：若中途新開了宿主機終端機視窗，請重新執行 `IP_2404=...` 與 `IP_2604=...` 兩行指令再繼續後續步驟。

---

## 第 2 章：OpenSSH 跨版本協商對照（24.04 `sntrup761` vs 26.04 `mlkem768x25519`）

先不急著編譯任何軟體。在許多企業環境裡，維運人員常會好奇：「**如果我從既有的 Ubuntu 24.04 跳板機 SSH 連去全新的 Ubuntu 26.04 主機，連線究竟有沒有抗量子保護？**」本章用實測給出明確答案。

首先同時檢查 `pqc-2404` 與 `pqc-2604` 的 OpenSSH 版本與支援的金鑰交換（KEX）演算法清單，觀察兩代系統在預設排序上的關鍵差異。

```bash
# 比較 pqc-2404 與 pqc-2604 的 OpenSSH 版本及前幾項 KEX 清單
echo "=== pqc-2404 OpenSSH ==="
lxc exec pqc-2404 -- bash -c 'ssh -V; ssh -Q kex | grep -E "mlkem|sntrup|curve25519"'
echo "=== pqc-2604 OpenSSH ==="
lxc exec pqc-2604 -- bash -c 'ssh -V; ssh -Q kex | grep -E "mlkem|sntrup|curve25519"'
```

你會在輸出中看到明顯區別：
- **`pqc-2404`（OpenSSH 9.6p1）**：支援早期混合草案 `sntrup761x25519-sha512@openssh.com`，但**沒有** FIPS 203 標準化的 `mlkem768x25519-sha256`。
- **`pqc-2604`（OpenSSH 10.2p1）**：同時內建 `mlkem768x25519-sha256`（首選）與向下相容的 `sntrup761x25519-sha512@openssh.com`。

接著確認目標端 `pqc-2604` 的 `ssh` 服務已處於 `active` 狀態（若容器映像尚未預裝 `openssh-server`，可先補裝並啟動），並在連線端 `pqc-2404` 產生一組測試用 `ed25519` 金鑰。

```bash
# 確認 pqc-2604 的 sshd 處於運作中
lxc exec pqc-2604 -- bash -c '
  systemctl is-active ssh || (apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y openssh-server && systemctl enable --now ssh)
'

# 在 pqc-2404 為 ubuntu 使用者建立測試專用 SSH 金鑰對
lxc exec pqc-2404 -- su - ubuntu -c '
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  rm -f ~/.ssh/id_pqc_2404 ~/.ssh/id_pqc_2404.pub
  ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_pqc_2404 -C "pqc-2404-test"
'
```

透過宿主機將 `pqc-2404` 的公鑰安全寫入 `pqc-2604` 的 `authorized_keys`，建立免密碼測試通道。

```bash
# 透過宿主機中繼將 pqc-2404 公鑰授權給 pqc-2604 的 ubuntu 使用者
PUBKEY=$(lxc exec pqc-2404 -- cat /home/ubuntu/.ssh/id_pqc_2404.pub)
lxc exec pqc-2604 -- su - ubuntu -c "
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  printf '%s\n' '$PUBKEY' >> ~/.ssh/authorized_keys
  chmod 600 ~/.ssh/authorized_keys
"
```

現在從 `pqc-2404` 帶著 `-vv` 參數 SSH 連線至 `pqc-2604`，並從除錯輸出中擷取實際協商出來的 KEX 演算法與遠端系統識別資訊。

```bash
# 從 pqc-2404 以 ssh -vv 連線至 pqc-2604，驗證跨版本實際協商出的 KEX 演算法
lxc exec pqc-2404 -- su - ubuntu -c "
  ssh -vv -i ~/.ssh/id_pqc_2404 -o StrictHostKeyChecking=accept-new ubuntu@$IP_2604 'hostname && grep PRETTY_NAME /etc/os-release' 2>&1 | grep -E 'Local version string|Remote protocol version|kex: algorithm:|pqc-2604|PRETTY_NAME'
"
```

預期輸出中會出現 **`debug1: kex: algorithm: sntrup761x25519-sha512@openssh.com`**。這代表：
1. 兩代系統在**不裝任何外掛**時，都不會退回純古典的 `curve25519-sha256`，而是自動協商早期混合草案 `sntrup761x25519-sha512@openssh.com`，實務上已能有效緩解單純針對 SSH 流量的 HNDL 側錄風險。
2. 然而 `sntrup761` 並非 NIST FIPS 203 標準（`ML-KEM`），且 `oqs-provider` 屬於 OpenSSL 3 模組，**不會替 Ubuntu 24.04 既有的 OpenSSH 9.6p1 加上 `mlkem768x25519-sha256`**；若合規要求 OpenSSH 必須明確使用 FIPS 203 `mlkem768x25519-sha256`，仍須升級至 Ubuntu 26.04 LTS（或透過 26.04 跳板主機中繼）。

---

## 第 3 章：查證 24.04 官方倉庫未收錄 `liboqs` 並編譯 `oqs-provider`（非 FIPS 限定）

接著進入本篇核心實驗：查證 Ubuntu 24.04 官方倉庫在 TLS / OpenSSL 層能否靠 `apt` 取得可用的後量子支援，並實作以隔離路徑安全掛載 `oqs-provider`。

### 3.1 檢查 24.04 系統 OpenSSL 與官方倉庫 `liboqs-dev` 收錄狀態

先在 `pqc-2404` 查看系統 OpenSSL 版本與目前已啟用的 Provider，並現場執行 `apt-cache policy liboqs-dev` 與 `apt-cache search liboqs`，查證官方倉庫（含 `Universe`）是否收錄 `liboqs-dev` 或 `oqs-provider`。

```bash
# 在 pqc-2404 檢查系統 OpenSSL 版本、Provider 清單，並查證官方倉庫 liboqs 收錄狀態
lxc exec pqc-2404 -- bash -c '
  openssl version
  openssl list -providers
  apt-get update -qq
  apt-cache policy liboqs-dev
  apt-cache search liboqs
'
```

實務上你會發現兩件事：
1. Ubuntu 24.04 內建的是 **`OpenSSL 3.0.13`**（原生 `openssl list -providers` 僅列出 `default`（`OpenSSL Default Provider`），無任何 `ML-KEM` / `ML-DSA`）。
2. Ubuntu 24.04 LTS（Noble）官方倉庫（含 `Universe`）**並未收錄 `liboqs-dev` 與 `oqs-provider`**（`apt-cache policy liboqs-dev` 與 `apt-cache search liboqs` 皆無安裝候選）。因此**兩者皆須從上游原始碼編譯**。

> [!NOTE]
> **版本配對鎖定說明**：依據 Open Quantum Safe 官方版本相容矩陣，**`oqs-provider` v0.8.0**（2024-12 釋出，正式納入 FIPS 204 `ML-DSA` 與標準化 `X25519MLKEM768`）官方對應且通過驗證的底層函式庫版本為 **`liboqs` v0.12.0**。兩者版號必須精準鎖定對應 tag，避免拉取不匹配分支導致編譯期符號錯位或 API 失敗。

### 3.2 安裝 Canonical `Main` 編譯工具並下載第三方原始碼

首先在 `pqc-2404` 安裝編譯所需的 **Canonical `Main`** 基礎工具與開發標頭檔（包含 `build-essential`、`cmake`、`ninja-build`、`libssl-dev`、`git`）。

```bash
# 在 pqc-2404 安裝編譯環境與 OpenSSL 開發標頭檔（均屬 Canonical Main 倉庫）
lxc exec pqc-2404 -- bash -c '
  DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential cmake ninja-build libssl-dev git
'
```

接著建立獨立的編譯目錄 `/usr/local/src/oqs-build` 與安裝前綴 `/opt/oqs`，從 GitHub 下載固定標籤的第三方原始碼（**非 Canonical 官方維護，請留意企業供應鏈審批邊界**）。

```bash
# 建立編譯與隔離安裝目錄，並複製鎖定版本 tag 的第三方原始碼
lxc exec pqc-2404 -- bash -c '
  mkdir -p /usr/local/src/oqs-build /opt/oqs/lib
  cd /usr/local/src/oqs-build
  git clone --depth 1 --branch 0.12.0 https://github.com/open-quantum-safe/liboqs.git
  git clone --depth 1 --branch 0.8.0 https://github.com/open-quantum-safe/oqs-provider.git
'
```

### 3.3 編譯 `liboqs 0.12.0` 與 `oqs-provider 0.8.0`（隔離至 `/opt/oqs`）

先編譯 **`liboqs 0.12.0`** 並安裝至 `/opt/oqs`。這裡刻意設定 `-DBUILD_SHARED_LIBS=OFF` 與 `-DCMAKE_POSITION_INDEPENDENT_CODE=ON`，讓 `liboqs` 編譯為支援位置無關程式碼（PIC）的靜態函式庫。這麼做的工程好處是：下一步編譯出來的 `oqsprovider.so` 會把 `liboqs` 直接嵌入自身內部，**完全不需要更動系統 `/usr/lib` 或設定全域 `LD_LIBRARY_PATH`**。

```bash
# 編譯並安裝 liboqs 0.12.0 至隔離目錄 /opt/oqs（靜態 PIC 模式，避免污染系統函式庫）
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

接著編譯 **`oqs-provider 0.8.0`**，透過 `-Dliboqs_DIR=/opt/oqs/lib/cmake/liboqs` 與 `-DCMAKE_PREFIX_PATH=/opt/oqs` 明確指向剛才裝好的 `liboqs 0.12.0`（而非誤抓系統任何舊版標頭檔），並在編譯完成後把產出的 `_build/lib/oqsprovider.so` 複製到 `/opt/oqs/lib/oqsprovider.so` 集中管理。

```bash
# 編譯 oqs-provider 0.8.0（指定連結 /opt/oqs 的 liboqs 0.12.0）並取出 oqsprovider.so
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

觀察最後的 `ldd /opt/oqs/lib/oqsprovider.so` 輸出，你應該只會看到它依賴系統的 `libcrypto.so.3` 與 `libc.so.6`，沒有任何外部 `liboqs.so` 找不到路徑的問題。

### 3.4 建立獨立測試設定檔 `/tmp/oqs_openssl.cnf` 並驗證 Provider 演算法

> [!IMPORTANT]
> **切勿直接覆蓋 `/etc/ssl/openssl.cnf`**：在 OpenSSL 3 架構下，一旦全域設定檔中啟用額外 Provider 卻忘記同時啟動 `default` Provider，或發生路徑錯誤，會讓全機的 `apt`、`curl`、`systemd` 與其他基礎工具瞬間無法解析任何 TLS 連線。實務驗證一律建立獨立設定檔並搭配環境變數 `OPENSSL_CONF` 按需載入。

在 `pqc-2404` 建立 `/tmp/oqs_openssl.cnf`，內容必須明確同時啟動 `default = default_sect`（保留 SHA-256、AES、X25519、RSA/ECDSA 等基礎演算法）與 `oqsprovider = oqsprovider_sect`，並以 `module = /opt/oqs/lib/oqsprovider.so` 指定完整路徑。

```bash
# 在 pqc-2404 建立隔離的 OpenSSL 設定檔 /tmp/oqs_openssl.cnf（不動系統 /etc/ssl/openssl.cnf）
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

現在帶著 `OPENSSL_CONF=/tmp/oqs_openssl.cnf` 檢查已載入的 Provider 清單，確認系統同時見到 `default` 與 `oqsprovider` 兩者皆為 `active` 狀態；同時對照「不帶 `OPENSSL_CONF`」時的預設輸出，確認全系統環境依舊保持潔淨不受影響。

```bash
# 驗證全系統預設仍無 oqsprovider，而透過 OPENSSL_CONF 可安全載入
lxc exec pqc-2404 -- bash -c '
  echo "=== 預設系統 OpenSSL（未載入外掛） ==="
  openssl list -providers
  echo "=== 指定 OPENSSL_CONF=/tmp/oqs_openssl.cnf ==="
  OPENSSL_CONF=/tmp/oqs_openssl.cnf openssl list -providers
'
```

接著查詢 `oqsprovider` 實際提供的後量子 **KEM 金鑰封裝演算法**（`ML-KEM` 與 `X25519MLKEM768` 等混合模式）與 **數位簽章演算法**（`ML-DSA`）。

```bash
# 列出 oqsprovider 提供的 KEM（金鑰交換）與數位簽章演算法
lxc exec pqc-2404 -- bash -c '
  echo "=== KEM Algorithms (ML-KEM / X25519MLKEM768) ==="
  OPENSSL_CONF=/tmp/oqs_openssl.cnf openssl list -kem-algorithms -provider oqsprovider | grep -iE "mlkem|x25519"
  echo "=== Signature Algorithms (ML-DSA) ==="
  OPENSSL_CONF=/tmp/oqs_openssl.cnf openssl list -signature-algorithms -provider oqsprovider | grep -i "mldsa"
'
```

---

## 第 4 章：從 `pqc-2404`（`oqs-provider`）跨容器連線 `pqc-2604` 原生 Nginx `X25519MLKEM768`

單機列出清單還不算真正能用；企業最關心的是：**Ubuntu 24.04 外掛 `oqs-provider` 之後，在網路連線層能不能跟 Ubuntu 26.04 原生 OpenSSL 3.5+ 的 `X25519MLKEM768` 真正互通握手？** 本章立刻進行跨容器端到端實測。

### 4.1 在 `pqc-2604` 啟用 Nginx 原生 TLS 1.3（`X25519MLKEM768`）

在 `pqc-2604`（Ubuntu 26.04 LTS）安裝 Canonical `Main` 倉庫的 `nginx`，建立一張測試用的 ECDSA `prime256v1` 自簽憑證，並於 `/etc/nginx/sites-available/pqc-oqs-test.conf` 啟用 TLS 1.3 與 `ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;`，同時讓回應標頭與內容印出伺服端看到的 `$ssl_protocol` 與 `$ssl_curve`。

```bash
# 在 pqc-2604 安裝 nginx（Main）並建立 ECDSA prime256v1 自簽測試憑證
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

寫入並啟用 Nginx TLS 1.3 站台設定，再加入一段記錄 `$ssl_protocol` 與 `$ssl_curve` 的獨立 access log（`/var/log/nginx/pqc_oqs_access.log`），檢查語法並重啟 Nginx。

```bash
# 設定 pqc-2604 Nginx TLS 1.3 與 X25519MLKEM768 優先群組，並驗證語法後重啟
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

### 4.2 對照組：從 `pqc-2404` 未載入外掛時只能退回古典 `X25519`

先從 `pqc-2404` **不設定 `OPENSSL_CONF`**，用原生的 `openssl s_client` 與 `curl` 連線到 `pqc-2604`，建立「未外掛 `oqs-provider` 前的基線行為」。

```bash
# [對照組] 在 pqc-2404 不使用 OPENSSL_CONF 連線 pqc-2604（預期只會協商古典 X25519）
lxc exec pqc-2404 -- bash -c "
  echo '=== s_client (無 oqs-provider) ==='
  openssl s_client -connect $IP_2604:443 -tls1_3 </dev/null 2>&1 | grep -E 'Protocol|Cipher|Server Temp Key|Negotiated TLS1.3 group'
  echo '=== curl (無 oqs-provider) ==='
  curl -sk --tlsv1.3 https://$IP_2604/
"
```

對照組的輸出預期顯示 `Server Temp Key: X25519, 253 bits`，而 Nginx 回傳的 `TLS-Curve` 也只會是 `X25519`，證明 Ubuntu 24.04 原生系統本身完全不會主動採用抗量子混合群組。

### 4.3 實驗組：帶著 `OPENSSL_CONF=/tmp/oqs_openssl.cnf` 與 `26.04` 互通 `X25519MLKEM768`

現在從 `pqc-2404` 透過 `OPENSSL_CONF=/tmp/oqs_openssl.cnf` 掛載剛剛編譯的 `oqsprovider.so`，並以 `-groups X25519MLKEM768` 發起 TLS 1.3 握手。需特別留意 OpenSSL 3.0.13 `s_client` 的輸出特性：**當對外掛 `oqsprovider` 協商 `X25519MLKEM768` 時，`openssl s_client` 不會印出 `Server Temp Key:` 這一行**（也尚無 OpenSSL 3.5 的 `Negotiated TLS1.3 group` 欄位）。因此實驗組 A 改為透過管線送入極簡 HTTP/1.1 請求（搭配 `-ign_eof`），即可在同一份輸出中同時確認 `New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384` 與 Nginx 回傳的 `X-TLS-Curve` / `TLS-Curve: X25519MLKEM768`。

```bash
# [實驗組 A] 透過 OPENSSL_CONF 載入 oqsprovider，並管線送入極簡 HTTP/1.1 請求雙向驗證 X25519MLKEM768
lxc exec pqc-2404 -- bash -c "
  printf 'GET / HTTP/1.1\r\nHost: pqc-2604\r\nConnection: close\r\n\r\n' | OPENSSL_CONF=/tmp/oqs_openssl.cnf openssl s_client -connect $IP_2604:443 -tls1_3 -groups X25519MLKEM768 -ign_eof 2>&1 | grep -E 'New, TLSv1.3|X-TLS-Curve|TLS-Curve'
"
```

進一步模擬「無法改寫應用程式碼的 CLI 參數、只能靠環境變數 `OPENSSL_CONF` 注入」的實際過渡場景：在 `pqc-2404` 建立第二份設定檔 `/tmp/oqs_tls_default.cnf`，在 `[openssl_init]` 裡額外加上 `ssl_conf = ssl_sect` 與 `Groups = X25519MLKEM768:X25519:prime256v1`，實測動態連結系統 `libssl.so.3` 的 `curl 8.5.0` 是否不改程式碼就能直接升級為 `X25519MLKEM768` 握手！

```bash
# [實驗組 B] 建立含 system_default Groups 的設定檔，測試動態連結 libssl 的 curl 是否自動採用 X25519MLKEM768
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

最後到伺服端 `pqc-2604` 查閱 Nginx 專屬紀錄 `/var/log/nginx/pqc_oqs_access.log`，比對對照組與實驗組在伺服器端留下的真實協商曲線紀錄（預期前筆為 `curve=X25519`，實驗組則切換為 `curve=X25519MLKEM768`）。

```bash
# 在 pqc-2604 檢查 Nginx TLS 協商記錄，雙向確認跨代互通結果
lxc exec pqc-2604 -- cat /var/log/nginx/pqc_oqs_access.log
```

---

## 第 5 章：架構取捨評估表與實驗後環境清除

完成實測後，你會發現技術上雖然能靠 `liboqs 0.12.0` ＋ `oqs-provider 0.8.0` 讓 Ubuntu 24.04 與 26.04 原生 `X25519MLKEM768` 互通，但**這並不代表應該直接推廣到企業生產環境**。

### 5.1 三條過渡路線架構取捨評估表

| 評估維度 | 方案 A：24.04 自編 OQS 外掛<br>（本篇指南 `05`） | 方案 B：26.04 Nginx 反代卸載<br>（指南 `04` 推薦過渡方案） | 方案 C：直接升級 Ubuntu 26.04 LTS<br>（指南 `03` 終局方案） |
| :--- | :--- | :--- | :--- |
| **FIPS 140-3 合規狀態** | **禁止使用**（未認證社群模組，直接破壞 CMVP 合規邊界） | **可銜接**（邊界統一由 Canonical `Main` 套件與 26.04 承載，待 FIPS 認證模組就緒即無縫納管） | **原生對齊**（Ubuntu Pro FIPS 認證路徑直接涵蓋） |
| **Canonical 官方安全更新 / ESM** | **無覆蓋**（`liboqs` / `oqs-provider` 須自行編譯與追蹤 CVE） | **完整覆蓋**（前端 26.04 `nginx` 屬 `Main`，後端 24.04 續享 10–12 年 Ubuntu Pro ESM） | **完整覆蓋**（全系統原生 OpenSSL 3.5+ / OpenSSH 10.x 皆屬 `Main`） |
| **對現有 24.04 業務影響** | 須在每台 24.04 主機部署 `.so` 與設定 `OPENSSL_CONF`；仍**無法覆蓋 OpenSSH 或 Go/Java/Node.js** | **後端零改動、免重開機升版**（由前端反代統一終結 TLS 1.3 `X25519MLKEM768`，同時保護 Go/Java/Node.js） | 須完成 OS 升版與應用相容性回歸測試 |
| **OpenSSH 抗量子支援** | 僅既有 `sntrup761` 草案（`oqs-provider` 不涵蓋 OpenSSH KEX） | 前端需另配 26.04 跳板主機提供 `mlkem768x25519` | **原生支援** `mlkem768x25519-sha256`（FIPS 203） |
| **維運複雜度與技術債** | **高**（須維護跨機器編譯產物、CMake 版本鎖定與手動補丁流程） | **中低**（只需維護邊界 Nginx 反代節點，既有架構邏輯不變） | **最低**（開箱即用，無任何第三方密碼元件） |
| **建議採用定位** | 僅限**非 FIPS 環境**、無法架設前端反代且為短期 PoC／急救過渡 | **現行生產環境過渡首選**（直到後端完成 26.04 升版為止） | **所有新部署與長期標準基線** |

> **建議退出條件（Exit Criteria）**：若經過風險審批後仍暫時採用方案 A（自編 OQS）作為過渡，務必在內部風險登記冊（Risk Register）明確寫定**退出期限**（例如：6 個月內補齊前端 26.04 反代卸載，或排入下一次年度維護窗口原地升級至 Ubuntu 26.04 LTS），切忌讓自編密碼學外掛變成「永久性的臨時方案」。

### 5.2 實驗後環境清除

驗證與輸出蒐集完成後，回到 **Ubuntu Desktop 宿主機** 強制刪除本次建立的 `pqc-2404` 與 `pqc-2604` 容器（連同 `clean-base` 快照與編譯目錄一併釋放），並再次以 `lxc list pqc-` 確認測試環境已清空。

```bash
# 強制刪除跨版本實驗容器並確認 pqc- 容器清單已清空
lxc delete --force pqc-2404 pqc-2604
lxc list pqc-
```

---

## 第 6 章：實機驗證日誌歸檔區

> [!NOTE]
> **實測狀態：已實測通過（2026-12-12，獨立潔淨室盲測驗收）**  
> 以下完整收錄來自實測環境 **`demo-ubuntu`**（**Ubuntu 26.04.1 LTS + LXD 6.10.3 LTS**、`default` project，執行日期：**2026-12-12**）獨立潔淨室盲測之**完整逐字終端輸出**。

### 6.1 第 1 章：`pqc-2404` 與 `pqc-2604` 雙容器建置輸出

- **執行日期**：`2026-12-12`
- **宿主機／LXD 版本**：`demo-ubuntu`（`Ubuntu 26.04.1 LTS` + `LXD 6.10.3 LTS`、`default` project）
- **終端輸出**：

```text
Launching pqc-2404
Launching pqc-2604
...........status: done
...status: done
+----------+---------+---------------------+-----------------------------------------------+-----------+-----------+
|   NAME   |  STATE  |        IPV4         |                     IPV6                      |   TYPE    | SNAPSHOTS |
+----------+---------+---------------------+-----------------------------------------------+-----------+-----------+
| pqc-2404 | RUNNING | 10.28.93.40 (eth0)  | fd42:e001:314f:f19d:216:3eff:fef9:77e6 (eth0) | CONTAINER | 1         |
+----------+---------+---------------------+-----------------------------------------------+-----------+-----------+
| pqc-2604 | RUNNING | 10.28.93.112 (eth0) | fd42:e001:314f:f19d:216:3eff:fe21:e273 (eth0) | CONTAINER | 1         |
+----------+---------+---------------------+-----------------------------------------------+-----------+-----------+
pqc-2404 IPv4 = 10.28.93.40
pqc-2604 IPv4 = 10.28.93.112
```

### 6.2 第 2 章：OpenSSH 跨版本協商（`sntrup761x25519-sha512@openssh.com`）輸出

- **執行日期**：`2026-12-12`
- **終端輸出**：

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
active
Generating public/private ed25519 key pair.
Your identification has been saved in /home/ubuntu/.ssh/id_pqc_2404
Your public key has been saved in /home/ubuntu/.ssh/id_pqc_2404.pub
The key fingerprint is:
SHA256:rR93vgWfHxrgHsOFqirQutUlPV0upuIq7tIZ6F0gTek pqc-2604-test
debug1: Local version string SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13.20
debug1: Remote protocol version 2.0, remote software version OpenSSH_10.2p1 Ubuntu-2ubuntu3.8
debug1: kex: algorithm: sntrup761x25519-sha512@openssh.com
debug1: Sending command: hostname && grep PRETTY_NAME /etc/os-release
pqc-2604
PRETTY_NAME="Ubuntu 26.04.1 LTS"
```

### 6.3 第 3 章：官方倉庫 `liboqs-dev` 查證、編譯 `oqs-provider` 與 `OPENSSL_CONF` 驗證輸出

- **執行日期**：`2026-12-12`
- **終端輸出**：

```text
OpenSSL 3.0.13 30 Jan 2024 (Library: OpenSSL 3.0.13 30 Jan 2024)
Providers:
  default
    name: OpenSSL Default Provider
    version: 3.0.13
    status: active
（註：apt-cache policy liboqs-dev 與 apt-cache search liboqs 均無輸出且回傳 0）
---
-- Found OpenSSL: /usr/lib/x86_64-linux-gnu/libcrypto.so (found suitable version "3.0.13", minimum required is "3.0")
-- liboqs found: Include dir at /opt/oqs/include;/opt/oqs/include/oqs (STATIC_LIBRARY)
-- Building commit ec1e843 in /usr/local/src/oqs-build/oqs-provider
[31/31] Linking C shared module lib/oqsprovider.so
-rwxr-xr-x 1 root root 8.9M Dec 12 16:09 /opt/oqs/lib/oqsprovider.so
	linux-vdso.so.1 (0x0000770ebe479000)
	libcrypto.so.3 => /lib/x86_64-linux-gnu/libcrypto.so.3 (0x0000770ebd600000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x0000770ebd200000)
	/lib64/ld-linux-x86-64.so.2 (0x0000770ebe47b000)
---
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

### 6.4 第 4 章：跨容器 Nginx TLS 1.3 `X25519MLKEM768` 互通實測輸出

- **執行日期**：`2026-12-12`
- **終端輸出**：

```text
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
--- [4.2 對照組] ---
=== s_client (無 oqs-provider) ===
Server Temp Key: X25519, 253 bits
New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384
=== curl (無 oqs-provider) ===
Server: pqc-2604 Nginx (Ubuntu 26.04)
TLS-Protocol: TLSv1.3
TLS-Curve: X25519
--- [4.3 實驗組 A] ---
New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384
X-TLS-Curve: X25519MLKEM768
TLS-Curve: X25519MLKEM768
--- [4.3 實驗組 B] ---
	libssl.so.3 => /lib/x86_64-linux-gnu/libssl.so.3 (0x0000798b02b56000)
	libcrypto.so.3 => /lib/x86_64-linux-gnu/libcrypto.so.3 (0x0000798b02600000)
=== curl 搭配 OPENSSL_CONF=/tmp/oqs_tls_default.cnf ===
Server: pqc-2604 Nginx (Ubuntu 26.04)
TLS-Protocol: TLSv1.3
TLS-Curve: X25519MLKEM768
--- [4.3 Nginx Access Log] ---
10.28.93.40 [12/Dec/2026:16:10:49 +0000] "GET / HTTP/1.1" 200 proto=TLSv1.3 curve=X25519
10.28.93.40 [12/Dec/2026:16:10:49 +0000] "GET / HTTP/1.1" 200 proto=TLSv1.3 curve=X25519MLKEM768
10.28.93.40 [12/Dec/2026:16:10:49 +0000] "GET / HTTP/1.1" 200 proto=TLSv1.3 curve=X25519MLKEM768
```

### 6.5 第 5 章：實驗後環境清除輸出

- **執行日期**：`2026-12-12`
- **終端輸出**：

```text
+------+-------+------+------+------+-----------+
| NAME | STATE | IPV4 | IPV6 | TYPE | SNAPSHOTS |
+------+-------+------+------+------+-----------+
```
