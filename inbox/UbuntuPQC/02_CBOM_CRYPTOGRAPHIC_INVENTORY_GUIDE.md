# 02｜CBOM 密碼學資產盤點：主機深度掃描與 TLS 端點稽核實戰

> **適用環境**：Ubuntu Desktop（宿主機）＋ LXD（系統容器管理程式）  
> **使用軟體來源**：`openssl`、`dpkg-query`（`dpkg`）、`iproute2`（`ss`）、`python3`（以上皆屬 `Main`）；`testssl.sh`、`nmap`（`Universe`）  
> **配套腳本**：[`scripts/02_cbom_scan.py`](scripts/02_cbom_scan.py)（GitHub Repo：[`ikusupuroaj/ubuntu-pqc-lab`](https://github.com/ikusupuroaj/ubuntu-pqc-lab)）  
> **關聯總指南**：[`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md)｜前置指南：[`01_LXD_SANDBOX_AND_PQC_READINESS.md`](01_LXD_SANDBOX_AND_PQC_READINESS.md)

在動手升級伺服器或部署後量子演算法之前，第一步必須先搞清楚「家裡到底有哪些鎖、哪些鎖換作業系統就會自動更新、哪些鎖藏在應用程式裡面換不到」。這份指南延續第 `01` 篇建好的 `pqc-2404` 與 `pqc-2604` 雙容器沙盒，帶你結合 Ubuntu `Main` 內建指令與 `Universe` 網路掃描工具，實作出可對齊 **OMB M-26-15** 規範的結構化 **CBOM（Cryptographic Bill of Materials，密碼學軟體材料清單）** 盤點流程。

---

## 架構總覽與學習目標

整個盤點流程採用**「本機主機與執行環境掃描（`Main`）」＋「網路端點 TLS 探測（`Universe`）」**的兩層式架構，最後把兩邊的結果整合成單一份可讀摘要與 JSON 格式的 CBOM 報告：

```mermaid
flowchart TB
    subgraph L1["第一層：主機與執行環境深度盤點（Ubuntu Main 內建工具）"]
        A1["OS 與 OpenSSL 基線<br/>(/etc/os-release + openssl list)"]
        A2["密碼學與執行環境套件<br/>(dpkg-query)"]
        A3["動態連結 vs 獨立加密堆疊<br/>(which + ldd)"]
        A4["本機憑證與 SSH 主機金鑰<br/>(openssl x509 + ssh-keygen)"]
    end

    subgraph L2["第二層：網路端點 TLS 探測（Ubuntu Universe 工具）"]
        B1["TCP 監聽埠位清查<br/>(ss -tlnp)"]
        B2["TLS 端點協定與演算法探測<br/>(testssl + nmap ssl-enum-ciphers)"]
    end

    Script["scripts/02_cbom_scan.py<br/>(Python 3 標準函式庫)"]
    Report["產出交付物<br/>終端摘要 ＋ /tmp/cbom_report.json"]

    L1 --> Script
    L2 --> Script
    Script --> Report
```

### 學習目標

完成本指南後，你將能夠：
- 講清楚 **CBOM（密碼學軟體材料清單）** 的核心目的，以及為什麼單靠網路掃描器無法滿足 PQC 盤點稽核。
- 使用 `dpkg-query`、`ldd`、`ss`、`ssh-keygen` 與 `openssl x509` 等 Ubuntu `Main` 內建工具，手動揪出本機系統的加密套件、傳統憑證與 **Go / Java / Node.js** 獨立加密堆疊。
- 在隔離容器內安裝 Canonical `Universe` 倉庫的 `testssl.sh` 與 `nmap`，對本機 TLS 服務執行端點密碼套件與協定版本檢查。
- 透過 GitHub 下載或離線推入執行自動化盤點腳本 [`scripts/02_cbom_scan.py`](scripts/02_cbom_scan.py)，產出並匯出結構化 `/tmp/cbom_report.json` 報告。

---

## 1. 核心觀念：什麼是 CBOM？為什麼不能只靠網路掃描？

> **白話一句話**：**CBOM（密碼學軟體材料清單）** 就像是「整棟辦公大樓的門鎖與鑰匙總清冊」——它不只列出大門裝了幾號鎖，還把倉庫、機房與每個抽屜裡頭用的舊式彈子鎖、電子鎖與備用鑰匙通通造冊。**單靠 `testssl.sh` 或 `nmap` 從外面掃描，就像只站在馬路邊看大門的鎖，根本看不到大樓裡面 Go / Java / Node.js 或容器內自己打包的獨立加密庫，也掃不到還沒對外開埠的 SSH 金鑰與本機憑證**。

在實務的 PQC 遷移專案中，兩層盤點缺一不可：
1. **網路端點掃描（看表面防線）**：能即時驗證對外服務實際協商出來的 TLS 版本（例如是否還開著 TLS 1.1）、Cipher Suite（密碼套件）與憑證鏈，但抓不到背後是誰在提供加密能力。
2. **主機與執行環境掃描（看真實體質）**：透過 `ldd` 與 `dpkg-query` 可以立刻分出兩類服務：
   - **動態連結系統 `libssl`／`libcrypto`（例如 `nginx`、`sshd`、`curl`、`python3`）**：升級至 Ubuntu 26.04 LTS 後可望免改程式碼直接受惠。
   - **獨立加密堆疊（例如 `go` 的 `crypto/tls`、`java` 的 JSSE、`node` 或舊版容器映像檔）**：即使作業系統升到 26.04，這類程式依然照走自己的舊加密庫，必須標註為 **HVA（High Value Assets，高價值資產）／反向代理卸載（Reverse Proxy Offload）優先對象**。

---

## 2. 啟動雙容器環境並確認 `clean-base` 快照

本篇直接沿用指南 [`01_LXD_SANDBOX_AND_PQC_READINESS.md`](01_LXD_SANDBOX_AND_PQC_READINESS.md) 建立的 `pqc-2404` 與 `pqc-2604` 容器。先在 Ubuntu Desktop 宿主機確認兩座容器目前的狀態與快照數量：

```bash
# 查看 pqc-2404 與 pqc-2604 的運行狀態與快照數量
lxc list pqc-
```

如果兩座容器在上次實驗結束後已經停止（狀態為 `STOPPED`），先將它們啟動起來：

```bash
# 啟動 Ubuntu 24.04 與 26.04 測試容器
lxc start pqc-2404 pqc-2604
```

等待幾秒讓容器取得網路位址後，分別確認兩座容器內確實保留了 `clean-base` 乾淨基準快照，確保等一下安裝測試工具後能隨時一秒還原：

```bash
# 確認兩座容器的 clean-base 快照存在且 IPv4 位址就緒
lxc list pqc-
lxc info pqc-2404 | grep -A 5 "Snapshots:"
lxc info pqc-2604 | grep -A 5 "Snapshots:"
```

---

## 3. 本機手動盤點基礎指令（純 `Main` 工具鏈）

在跑自動化腳本之前，先用 Ubuntu `Main` 倉庫原本就內建的工具親手查一遍，這樣你才會看懂後面的 JSON 報告欄位是怎麼來的。本節所有指令都不需要額外安裝任何套件。

### 3.1 使用 `dpkg-query` 盤點密碼學與執行環境套件

首先清查系統裡已安裝的加密函式庫、遠端登入服務與常見語言執行環境（未安裝的套件會自動略過，只印出確實存在的項目）：

```bash
# 查詢 pqc-2604 內已安裝的密碼學、服務與語言執行環境套件版本
lxc exec pqc-2604 -- dpkg-query -W -f='${Package}\t${Version}\t${db:Status-Abbrev}\n' \
  'openssl' 'libssl*' 'openssh-*' 'nginx*' 'python3-cryptography' 'golang-*' 'openjdk-*' 'docker.io' 'softhsm2' 2>/dev/null | awk '$3 == "ii"'
```

你也可以在 `pqc-2404` 執行相同指令對照版本差異，會清楚看到 `libssl3t64`（24.04 為 `3.0.x` vs 26.04 為 `3.5.x`）與 `openssh-server` 的版本落差。

### 3.2 使用 `ldd` 區分系統 `libssl` 與獨立加密堆疊

接著針對系統上已有的二進位檔檢查動態連結相依性，確認哪些服務會跟著系統 OpenSSL 一起獲得 PQC 能力：

```bash
# 檢查 sshd 與 curl 是否動態連結系統的 libssl / libcrypto
lxc exec pqc-2604 -- bash -c 'for b in /usr/sbin/sshd /usr/bin/curl; do echo "=== $b ==="; ldd "$b" | grep -E "libssl|libcrypto" || echo "未連結系統 OpenSSL"; done'
```

> [!TIP]
> **Python 與 Go / Java 的判別盲點**：如果主機上有安裝 `python3`，直接對 `/usr/bin/python3` 跑 `ldd` 可能看不到 `libssl`，因為 Ubuntu 上的 Python 是透過 `_ssl` C 擴充模組動態載入系統 `libssl.so.3`；相反地，`go`（靜態編譯 `crypto/tls`）與 `java`（使用獨立 JSSE 加密引擎）都不吃系統 `libssl` 升級，因此必須列為反代卸載或獨立升級對象。

### 3.3 使用 `ss -tlnp` 清查本機監聽中的 TCP 埠位

掌握套件與執行檔之後，接著看系統目前到底打開了哪些 TCP 網路埠位對外或對內提供服務：

```bash
# 列出 pqc-2404 與 pqc-2604 目前監聽中的 TCP 埠位與對應程序
lxc exec pqc-2404 -- ss -tlnp
lxc exec pqc-2604 -- ss -tlnp
```

- 在乾淨的 LXD 容器中，通常會看到 `systemd-resolved`（Port 53）或 `sshd`（Port 22）等預設服務；若是在生產主機上執行，就能藉此抓出藏在非標準埠位（例如 `8080`、`8443`、`9000`）的應用服務。

### 3.4 盤點本機 SSH 主機公鑰與 X.509 憑證演算法

最後檢查主機上的公鑰與憑證檔案目前使用的是哪一種簽章演算法與金鑰長度。先看 OpenSSH 主機公鑰：

```bash
# 使用 ssh-keygen 檢查兩座容器的 SSH 主機公鑰演算法與金鑰長度
lxc exec pqc-2604 -- bash -c 'for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf "$f"; done'
```

再檢查 `/etc/ssl/certs` 內是否有本機自行簽發或額外匯入的非系統憑證（以下指令先排除指向 `/usr/share/ca-certificates/mozilla/` 的上百張預設瀏覽器根憑證，並檢查如 `ssl-cert-snakeoil.pem` 等本機憑證）：

```bash
# 列出 /etc/ssl/certs 中非 Mozilla 預設根憑證的本機憑證檔案
lxc exec pqc-2604 -- bash -c 'find /etc/ssl/certs -maxdepth 1 \( -name "*.pem" -o -name "*.crt" \) | while read -r f; do target=$(readlink -f "$f"); case "$target" in /usr/share/ca-certificates/mozilla/*) ;; *) echo "$f -> $target";; esac; done'
```

如果系統中存在某張本機憑證（例如 `/etc/ssl/certs/ssl-cert-snakeoil.pem` 或自訂的 `/etc/nginx/tls.crt`），就可以用 `openssl x509` 直接讀出它的簽章演算法、公鑰強度與到期時間：

```bash
# 示範：若本機存在憑證檔，以 openssl x509 讀取主體、效期與公鑰演算法（無檔案時提示略過）
lxc exec pqc-2604 -- bash -c 'if [ -r /etc/ssl/certs/ssl-cert-snakeoil.pem ]; then openssl x509 -in /etc/ssl/certs/ssl-cert-snakeoil.pem -noout -subject -issuer -dates -text | grep -E "subject=|issuer=|notBefore=|notAfter=|Public Key Algorithm:|Public-Key:|Signature Algorithm:"; else echo "目前無預設 snakeoil 憑證"; fi'
```

---

## 4. 安裝 Canonical `Universe` 網路掃描工具並測試 TLS 端點

確認完主機內部體質後，接著補上第二層的網路端點探測能力。我們只在測試容器 `pqc-2604`（不污染宿主機）安裝 Canonical `Universe` 倉庫裡的 **`testssl.sh`** 與 **`nmap`**。

> [!NOTE]
> **企業合規提醒（`Main` vs `Universe`）**  
> `testssl.sh` 與 `nmap` 位於 Ubuntu **`Universe`** 倉庫（預設由社群維護，須搭配 **Ubuntu Pro** 訂閱才會納入 ESM 延伸安全維護覆蓋）；此外，在 Ubuntu 上安裝 `testssl.sh` 套件後，實際執行的指令名稱是 **`testssl`**（位於 `/usr/bin/testssl`），而不是 `testssl.sh`。

先在 `pqc-2604` 更新套件索引並安裝這兩套工具：

```bash
# 於 pqc-2604 容器安裝 Universe 倉庫的 testssl.sh 與 nmap
lxc exec pqc-2604 -- bash -c "apt-get update && apt-get install -y testssl.sh nmap"
```

由於剛建好的乾淨容器尚未部署 Nginx 或其他網站服務，為了在不弄亂系統設定的前提下實測端點掃描，我們直接用 Ubuntu `Main` 內建的 `openssl` 在 `/tmp/` 產生一張臨時自簽憑證，並啟動一個只監聽本機 `127.0.0.1:8443` 的測試用 TLS 伺服器：

```bash
# 在 pqc-2604 的 /tmp/ 建立臨時自簽憑證（RSA-2048）供端點掃描測試
lxc exec pqc-2604 -- openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout /tmp/cbom-test.key -out /tmp/cbom-test.crt -days 7 \
  -subj "/CN=cbom-lab.local"
```

接著在容器背景啟動臨時 `openssl s_server`（監聽 `127.0.0.1:8443`，並加上 `-www` 參數讓連線時回傳簡易狀態頁）：

```bash
# 於背景啟動臨時 TLS 測試端點（127.0.0.1:8443）
lxc exec pqc-2604 -- bash -c "nohup openssl s_server -accept 127.0.0.1:8443 -cert /tmp/cbom-test.crt -key /tmp/cbom-test.key -www >/tmp/s_server.log 2>&1 &"
```

確認 `127.0.0.1:8443` 已經確實進入監聽狀態：

```bash
# 確認 8443 埠位已開始監聽
lxc exec pqc-2604 -- ss -tlnp | grep 8443
```

現在就可以用 **`nmap`** 的 `ssl-enum-ciphers` 腳本快速列舉該端點支援的 TLS 協定與密碼套件：

```bash
# 使用 nmap 掃描 127.0.0.1:8443 支援的 TLS 協定與密碼套件
lxc exec pqc-2604 -- nmap --script ssl-enum-ciphers -p 8443 127.0.0.1
```

接著再使用 **`testssl`** 進行快速診斷（注意：Ubuntu 安裝 `testssl.sh` 套件後的實際執行檔名稱為 `/usr/bin/testssl`，並非 `testssl.sh`；加上 `--fast --quiet` 可縮短掃描時間並省略啟動版面宣告）：

```bash
# 使用 testssl 對本機測試端點執行快速密碼套件與憑證檢查
lxc exec pqc-2604 -- testssl --fast --quiet 127.0.0.1:8443
```

---

## 5. 執行自動化 CBOM 盤點腳本 `02_cbom_scan.py`

手動逐條查驗適合理解原理，但面對數十台主機與稽核清冊需求時，就需要交給標準化腳本一次產出終端摘要與 JSON 報告。[`scripts/02_cbom_scan.py`](scripts/02_cbom_scan.py) 完全使用 Python 3 標準函式庫撰寫（零第三方 `pip` 套件依賴），執行後會自動把結構化報告寫入 `/tmp/cbom_report.json`。

### 方式 A（線上環境推薦）：從 GitHub 下載腳本後執行

同樣依循「下載 → 檢視 → 執行」的安全作業習慣，先從 GitHub Repo（[`ikusupuroaj/ubuntu-pqc-lab`](https://github.com/ikusupuroaj/ubuntu-pqc-lab)）將腳本下載到 `pqc-2404` 與 `pqc-2604` 的 `/tmp/` 目錄：

```bash
# 從 GitHub Raw 下載自動化 CBOM 盤點腳本至兩座容器的 /tmp/
lxc exec pqc-2404 -- curl -fsSL https://raw.githubusercontent.com/ikusupuroaj/ubuntu-pqc-lab/main/scripts/02_cbom_scan.py -o /tmp/02_cbom_scan.py
lxc exec pqc-2604 -- curl -fsSL https://raw.githubusercontent.com/ikusupuroaj/ubuntu-pqc-lab/main/scripts/02_cbom_scan.py -o /tmp/02_cbom_scan.py
```

下載後先檢視腳本前 35 行內容，確認檔案完整且無異常內容：

```bash
# 檢視下載後的腳本開頭內容（亦可改用 less 完整瀏覽）
lxc exec pqc-2404 -- head -n 35 /tmp/02_cbom_scan.py
lxc exec pqc-2604 -- head -n 35 /tmp/02_cbom_scan.py
```

確認無誤後，先在 `pqc-2404` 執行純主機層 CBOM 盤點，再在 `pqc-2604` 加上 `--scan-local-tls 8443` 參數，一併把剛剛啟動的本機 TLS 測試端點納入掃描：

```bash
# 於 pqc-2404 執行標準 CBOM 盤點，並於 pqc-2604 附加掃描本機 8443 TLS 端點
lxc exec pqc-2404 -- python3 /tmp/02_cbom_scan.py
lxc exec pqc-2604 -- python3 /tmp/02_cbom_scan.py --scan-local-tls 8443
```

> [!NOTE]
> **若未來將 Repo 設為 Private（私人儲存庫）**：`raw.githubusercontent.com` 將無法匿名下載。屆時請改為在 `curl` 加上授權標頭（例如 `-H "Authorization: Bearer <GITHUB_TOKEN>"`），或改採下方的「**方式 B**」由宿主機直接推入腳本。

### 方式 B（離線／氣隙環境備案）：從本機推入腳本

若測試環境無法連上網際網路，或腳本尚未推送至遠端 GitHub 儲存庫，請在 Ubuntu Desktop 宿主機切換到本專案目錄，用 `lxc file push` 將 `scripts/02_cbom_scan.py` 推入兩座容器的 `/root/` 目錄：

> [!NOTE]
> **為何推入 `/root/` 而非 `/tmp/`？**  
> 因 Ubuntu 預設啟用 `fs.protected_regular=1`，若在 `/tmp/`（具 sticky bit 的世界可寫目錄）重複覆寫已存在檔案會遇到 `permission denied` 錯誤，故建議直接放入 `/root/`，或於重新推檔前先以 `rm -f` 刪除 `/tmp/` 舊檔。

```bash
# 從宿主機將 CBOM 盤點腳本推入 pqc-2404 與 pqc-2604 容器的 /root/
lxc file push scripts/02_cbom_scan.py pqc-2404/root/02_cbom_scan.py
lxc file push scripts/02_cbom_scan.py pqc-2604/root/02_cbom_scan.py
```

接著同樣在兩座容器內執行 `python3 /root/02_cbom_scan.py`：

```bash
# 於兩座容器內執行推入的 CBOM 盤點腳本
lxc exec pqc-2404 -- python3 /root/02_cbom_scan.py
lxc exec pqc-2604 -- python3 /root/02_cbom_scan.py --scan-local-tls 8443
```

### 檢視與匯出 `/tmp/cbom_report.json`

腳本執行完畢後，會在各自容器的 `/tmp/cbom_report.json` 寫入結構化盤點結果。你可以先在終端機檢視 JSON 結構中的 `summary` 與關鍵欄位：

```bash
# 使用 Python 內建 json.tool 格式化檢視 pqc-2604 的 CBOM 報告摘要區段
lxc exec pqc-2604 -- python3 -c 'import json; d=json.load(open("/tmp/cbom_report.json")); print(json.dumps({"metadata": d["metadata"], "summary": d["summary"]}, ensure_ascii=False, indent=2))'
```

如果需要將兩座容器的 CBOM 清冊保留到宿主機作為稽核證據，直接用 `lxc file pull` 拉回本機即可：

```bash
# 將兩座容器產出的 JSON CBOM 報告拉回宿主機 /tmp/ 保存
lxc file pull pqc-2404/tmp/cbom_report.json /tmp/cbom_report_2404.json
lxc file pull pqc-2604/tmp/cbom_report.json /tmp/cbom_report_2604.json
```

---

## 6. 實驗完畢後的清理、快照還原與資源管理

盤點實驗完成並確認報告已拉回宿主機保存後，先將 `pqc-2604` 背景的臨時 `openssl s_server` 停止，並把兩座容器一秒還原回 `clean-base` 乾淨快照（徹底清除測試安裝的 `testssl.sh`、`nmap` 與 `/tmp/` 暫存檔）：

```bash
# 停止臨時 TLS 測試服務，並將兩座容器還原至乾淨的 clean-base 快照
lxc exec pqc-2604 -- pkill -f "openssl s_server" || true
lxc restore pqc-2404 clean-base
lxc restore pqc-2604 clean-base
```

接著可選擇將兩座測試容器停止，釋放 Ubuntu Desktop 的記憶體與 CPU 資源，並以 `lxc list pqc-` 確認快照與停止狀態：

```bash
# 停止容器並確認狀態與 clean-base 快照維持完整
lxc stop pqc-2404 pqc-2604
lxc list pqc-
```

---

## 7. 實機驗證日誌歸檔區

> **2026-12-14 潔淨室盲測更新**：已將第 3.1 節 `dpkg-query` 過濾指令修正為 `awk '$3 == "ii"'`，並由全新獨立子代理自 GitHub Raw URL 直接下載 `scripts/02_cbom_scan.py` 完成從零潔淨室盲測一次通過（`pqc-2404` 與 `pqc-2604` 測後已透過 `lxc delete --force` 清空）。

> [!NOTE]
> **實測狀態：已實測通過（2026-12-12）**  
> 以下完整收錄來自實測環境 **`demo-ubuntu`**（**Ubuntu 26.04.1 LTS + LXD 6.10.3 LTS**，執行日期：**2026-12-12**）之逐字終端輸出。  
> 註：因 [`scripts/02_cbom_scan.py`](scripts/02_cbom_scan.py) 尚未推送至 GitHub，本次實測係以 `lxc file push` 將腳本推入測試容器執行。

### 7.1 `02_cbom_scan.py` 雙容器整合實測輸出（`pqc-2404` vs `pqc-2604`）

- **執行日期**：2026-12-12
- **宿主機／LXD 版本**：`demo-ubuntu`（Ubuntu 26.04.1 LTS + LXD 6.10.3 LTS）
- **推入方式**：`lxc file push`（推入測試容器執行，`pqc-2604` 並搭配 `--scan-local-tls 8443` 實測 `127.0.0.1:8443`）
- **終端輸出**：

```text
=== 24.04 RETEST ===
====================================================================
 Ubuntu PQC CBOM Inventory Scan (Cryptographic Bill of Materials)
====================================================================
主機名稱：pqc-2404 | 時間：2026-12-11T18:23:36.364486+00:00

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
             版本：OpenSSH_9.6p1 Ubuntu-3ubuntu13.20, OpenSSL 3.0.13 30 Jan 2024
             判定：動態連結系統 OpenSSL（libcrypto.so.3 => /lib/x86_64-linux-gnu/libcrypto.so.3 (0x0000794c29800000)），可隨 OS 升級（如 Ubuntu 26.04）自動受惠
  [PASS/LIBSSL] curl     (/usr/bin/curl)
             版本：curl 8.5.0 (x86_64-pc-linux-gnu) libcurl/8.5.0 OpenSSL/3.0.13 zlib/1.3 brotli/1.1.0 zstd/1.5.5 libidn2/2.3.7 libpsl/0.21.2 (+libidn2/2.3.7) libssh/0.10.6/openssl/zlib nghttp2/1.59.0 librtmp/2.3 OpenLDAP/2.6.10
             判定：動態連結系統 OpenSSL（libssl.so.3 => /lib/x86_64-linux-gnu/libssl.so.3 (0x00007a3426356000)），可隨 OS 升級（如 Ubuntu 26.04）自動受惠
  [PASS/LIBSSL] python3  (/usr/bin/python3)
             版本：Python 3.12.3
             判定：動態連結系統 OpenSSL（libssl.so.3 => /lib/x86_64-linux-gnu/libssl.so.3 (0x00007c280501b000)），可隨 OS 升級（如 Ubuntu 26.04）自動受惠
  - go       : 未安裝
  - java     : 未安裝
  - node     : 未安裝

=== 4. 本機憑證與 SSH 主機金鑰盤點 ===
[INFO] 已略過預設系統 Mozilla CA 連結／匯總檔：122 筆，含系統 CA 匯總檔：/etc/ssl/certs/ca-certificates.crt（掃描上限：50）
  [INFO] 指定自訂路徑未發現額外可讀取的 X.509 憑證檔。
  - [SSH  ] /etc/ssh/ssh_host_ecdsa_key.pub -> ECDSA (256-bit) [QUANTUM_VULNERABLE_CLASSICAL]
  - [SSH  ] /etc/ssh/ssh_host_ed25519_key.pub -> ED25519 (256-bit) [QUANTUM_VULNERABLE_CLASSICAL]
  - [SSH  ] /etc/ssh/ssh_host_rsa_key.pub -> RSA (3072-bit) [QUANTUM_VULNERABLE_CLASSICAL]

=== 5. 網路端點監聽與 TLS 探測（ss / nmap / testssl） ===
[INFO] 監聽中 TCP 埠位數量：4
  - 127.0.0.54:53                (port=53) | users:(("systemd-resolve",pid=160,fd=17))
  - 0.0.0.0:22                   (port=22) | users:(("systemd",pid=1,fd=68))
  - 127.0.0.53%lo:53             (port=53) | users:(("systemd-resolve",pid=160,fd=15))
  - [::]:22                      (port=22) | users:(("systemd",pid=1,fd=69))
[INFO] 端點掃描工具可用性：testssl=未安裝 (testssl.sh) | nmap=未安裝
  [TIP] 若要針對本機監聽埠位執行深層 TLS 探測，可安裝 testssl.sh / nmap 後加上 --scan-local-tls <port>。

=== CBOM 總結與建議 ===
  * 系統 OpenSSL 尚未原生支援 ML-KEM / ML-DSA（常見於 Ubuntu 24.04 LTS），建議評估升級至 Ubuntu 26.04 LTS 或以 26.04 Nginx 作為邊界反向代理卸載。
  * 共盤點到 3 筆傳統非對稱憑證／主機公鑰（RSA / ECDSA / Ed25519），須納入 2031 數位簽章遷移清單。

[DONE] 結構化 JSON CBOM 報告已寫入：/tmp/cbom_report.json
=== 26.04 RETEST ===
====================================================================
 Ubuntu PQC CBOM Inventory Scan (Cryptographic Bill of Materials)
====================================================================
主機名稱：pqc-2604 | 時間：2026-12-11T18:24:30.653674+00:00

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
             版本：OpenSSH_10.2p1 Ubuntu-2ubuntu3.8, OpenSSL 3.5.5 27 Jan 2026
             判定：動態連結系統 OpenSSL（libcrypto.so.3 => /usr/lib/x86_64-linux-gnu/libcrypto.so.3 (0x00007d4e21800000)），可隨 OS 升級（如 Ubuntu 26.04）自動受惠
  [PASS/LIBSSL] curl     (/usr/bin/curl)
             版本：curl 8.18.0 (x86_64-pc-linux-gnu) libcurl/8.18.0 OpenSSL/3.5.5 zlib/1.3.1 brotli/1.2.0 zstd/1.5.7 libidn2/2.3.8 libpsl/0.21.2 libssh2/1.11.1 nghttp2/1.68.0 librtmp/2.3 mit-krb5/1.22.1 OpenLDAP/2.6.10
             判定：動態連結系統 OpenSSL（libssl.so.3 => /usr/lib/x86_64-linux-gnu/libssl.so.3 (0x0000724969de8000)），可隨 OS 升級（如 Ubuntu 26.04）自動受惠
  [PASS/LIBSSL] python3  (/usr/bin/python3)
             版本：Python 3.14.4
             判定：動態連結系統 OpenSSL（libssl.so.3 => /usr/lib/x86_64-linux-gnu/libssl.so.3 (0x00007afeb3bae000)），可隨 OS 升級（如 Ubuntu 26.04）自動受惠
  - go       : 未安裝
  - java     : 未安裝
  - node     : 未安裝

=== 4. 本機憑證與 SSH 主機金鑰盤點 ===
[INFO] 已略過預設系統 Mozilla CA 連結／匯總檔：121 筆，含系統 CA 匯總檔：/etc/ssl/certs/ca-certificates.crt（掃描上限：50）
  [INFO] 指定自訂路徑未發現額外可讀取的 X.509 憑證檔。
  - [SSH  ] /etc/ssh/ssh_host_ecdsa_key.pub -> ECDSA (256-bit) [QUANTUM_VULNERABLE_CLASSICAL]
  - [SSH  ] /etc/ssh/ssh_host_ed25519_key.pub -> ED25519 (256-bit) [QUANTUM_VULNERABLE_CLASSICAL]
  - [SSH  ] /etc/ssh/ssh_host_rsa_key.pub -> RSA (3072-bit) [QUANTUM_VULNERABLE_CLASSICAL]

=== 5. 網路端點監聽與 TLS 探測（ss / nmap / testssl） ===
[INFO] 監聽中 TCP 埠位數量：5
  - 127.0.0.54:53                (port=53) | users:(("systemd-resolve",pid=104,fd=19))
  - 127.0.0.53%lo:53             (port=53) | users:(("systemd-resolve",pid=104,fd=17))
  - 0.0.0.0:22                   (port=22) | users:(("sshd",pid=391,fd=3),("systemd",pid=1,fd=89))
  - 127.0.0.1:8443               (port=8443) | users:(("openssl",pid=11801,fd=3))
  - [::]:22                      (port=22) | users:(("sshd",pid=391,fd=4),("systemd",pid=1,fd=90))
[INFO] 端點掃描工具可用性：testssl=已安裝 | nmap=已安裝
  - 探測目標 127.0.0.1:8443：
    * nmap 偵測協定：TLSv1.2, TLSv1.3
    * testssl 關鍵項目數：40
      - [INFO] pre_128cipher: No 128 cipher limit bug
      - [OK] SSLv2: not offered
      - [OK] SSLv3: not offered
      - [INFO] TLS1: not offered
      - [INFO] TLS1_1: not offered
      - [OK] TLS1_2: offered
      - [OK] TLS1_3: offered with final
      - [INFO] ALPN: not offered
      - [LOW] cipher_order-tls1_2: NOT a cipher order configured
      - [OK] cipher-tls1_2_xc030: TLSv1.2   xc030   ECDHE-RSA-AES256-GCM-SHA384       ECDH 253   AESGCM      256      TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384
      - [LOW] cipher-tls1_2_xc028: TLSv1.2   xc028   ECDHE-RSA-AES256-SHA384           ECDH 253   AES         256      TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA384
      - [LOW] cipher-tls1_2_xc014: TLSv1.2   xc014   ECDHE-RSA-AES256-SHA              ECDH 253   AES         256      TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA
      - [OK] cipher-tls1_2_x9f: TLSv1.2   x9f     DHE-RSA-AES256-GCM-SHA384         DH 2048    AESGCM      256      TLS_DHE_RSA_WITH_AES_256_GCM_SHA384
      - [OK] cipher-tls1_2_xcca8: TLSv1.2   xcca8   ECDHE-RSA-CHACHA20-POLY1305       ECDH 253   ChaCha20    256      TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256
      - [OK] cipher-tls1_2_xccaa: TLSv1.2   xccaa   DHE-RSA-CHACHA20-POLY1305         DH 2048    ChaCha20    256      TLS_DHE_RSA_WITH_CHACHA20_POLY1305_SHA256
      - [LOW] cipher-tls1_2_x6b: TLSv1.2   x6b     DHE-RSA-AES256-SHA256             DH 2048    AES         256      TLS_DHE_RSA_WITH_AES_256_CBC_SHA256
      - [LOW] cipher-tls1_2_x39: TLSv1.2   x39     DHE-RSA-AES256-SHA                DH 2048    AES         256      TLS_DHE_RSA_WITH_AES_256_CBC_SHA
      - [OK] cipher-tls1_2_x9d: TLSv1.2   x9d     AES256-GCM-SHA384                 RSA        AESGCM      256      TLS_RSA_WITH_AES_256_GCM_SHA384
      - [LOW] cipher-tls1_2_x3d: TLSv1.2   x3d     AES256-SHA256                     RSA        AES         256      TLS_RSA_WITH_AES_256_CBC_SHA256
      - [LOW] cipher-tls1_2_x35: TLSv1.2   x35     AES256-SHA                        RSA        AES         256      TLS_RSA_WITH_AES_256_CBC_SHA
      - [OK] cipher-tls1_2_xc02f: TLSv1.2   xc02f   ECDHE-RSA-AES128-GCM-SHA256       ECDH 253   AESGCM      128      TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256
      - [LOW] cipher-tls1_2_xc027: TLSv1.2   xc027   ECDHE-RSA-AES128-SHA256           ECDH 253   AES         128      TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA256
      - [LOW] cipher-tls1_2_xc013: TLSv1.2   xc013   ECDHE-RSA-AES128-SHA              ECDH 253   AES         128      TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA
      - [OK] cipher-tls1_2_x9e: TLSv1.2   x9e     DHE-RSA-AES128-GCM-SHA256         DH 2048    AESGCM      128      TLS_DHE_RSA_WITH_AES_128_GCM_SHA256
      - [LOW] cipher-tls1_2_x67: TLSv1.2   x67     DHE-RSA-AES128-SHA256             DH 2048    AES         128      TLS_DHE_RSA_WITH_AES_128_CBC_SHA256
      - [LOW] cipher-tls1_2_x33: TLSv1.2   x33     DHE-RSA-AES128-SHA                DH 2048    AES         128      TLS_DHE_RSA_WITH_AES_128_CBC_SHA
      - [OK] cipher-tls1_2_x9c: TLSv1.2   x9c     AES128-GCM-SHA256                 RSA        AESGCM      128      TLS_RSA_WITH_AES_128_GCM_SHA256
      - [LOW] cipher-tls1_2_x3c: TLSv1.2   x3c     AES128-SHA256                     RSA        AES         128      TLS_RSA_WITH_AES_128_CBC_SHA256
      - [LOW] cipher-tls1_2_x2f: TLSv1.2   x2f     AES128-SHA                        RSA        AES         128      TLS_RSA_WITH_AES_128_CBC_SHA
      - [INFO] supportedciphers_TLSv1_2: ECDHE-RSA-AES256-GCM-SHA384 ECDHE-RSA-AES256-SHA384 ECDHE-RSA-AES256-SHA DHE-RSA-AES256-GCM-SHA384 ECDHE-RSA-CHACHA20-POLY1305 DHE-RSA-CHACHA20-POLY1305 DHE-RSA-AES256-SHA256 DHE-RSA-AES256-SHA AES256-GCM-SHA384 AES256-SHA256 AES256-SHA ECDHE-RSA-AES128-GCM-SHA256 ECDHE-RSA-AES128-SHA256 ECDHE-RSA-AES128-SHA DHE-RSA-AES128-GCM-SHA256 DHE-RSA-AES128-SHA256 DHE-RSA-AES128-SHA AES128-GCM-SHA256 AES128-SHA256 AES128-SHA

=== CBOM 總結與建議 ===
  * 共盤點到 3 筆傳統非對稱憑證／主機公鑰（RSA / ECDSA / Ed25519），須納入 2031 數位簽章遷移清單。

[DONE] 結構化 JSON CBOM 報告已寫入：/tmp/cbom_report.json
```
