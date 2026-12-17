# 01｜Ubuntu Desktop + LXD 雙版本沙盒建置與 PQC 就緒度基準檢測

> **適用環境**：Ubuntu Desktop（宿主機）＋ LXD（系統容器管理程式）  
> **使用軟體來源**：`lxd-installer`／`lxd` 官方 Snap、`openssl`（`Main`）、`openssh-client`（`Main`）  
> **配套腳本**：[`scripts/01_pqc_readiness_check.sh`](scripts/01_pqc_readiness_check.sh)（GitHub Repo：[`ikusupuroaj/ubuntu-pqc-lab`](https://github.com/ikusupuroaj/ubuntu-pqc-lab)）  
> **關聯總指南**：[`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md)

這份實戰指南會帶你在單一台 Ubuntu Desktop 上，用 LXD 同時拉起 `Ubuntu 24.04 LTS` 與 `Ubuntu 26.04 LTS` 兩座完全隔離的測試容器，先拍好乾淨快照，再手動與自動化比對兩者的後量子密碼學（PQC）就緒度差異。所有操作都不會更動宿主機的系統設定，做壞了也能一秒還原。

---

## 架構總覽與學習目標

在正式動手之前，先看清楚整個實驗環境的結構。Ubuntu Desktop 扮演宿主機角色，透過 LXD 預設建立的虛擬網路橋接器 `lxdbr0`，同時管理 `pqc-2404`（既有舊版基線）與 `pqc-2604`（原生 PQC 基線）兩個系統容器：

```mermaid
flowchart TB
    Host["Ubuntu Desktop 宿主機 (Host / lxc CLI + Snap LXD)"]
    GitHub["GitHub Repo (ikusupuroaj/ubuntu-pqc-lab Raw)"]
    Bridge["lxdbr0 虛擬橋接網路 (NAT + DHCP/DNS)"]
    C24["pqc-2404 容器 (Ubuntu 24.04 LTS / OpenSSL 3.0.x + OpenSSH 9.x)"]
    C26["pqc-2604 容器 (Ubuntu 26.04 LTS / OpenSSL 3.5+ + OpenSSH 10.x)"]
    Script["/tmp/01_pqc_readiness_check.sh (Main 內建工具檢測腳本)"]

    Host --> Bridge
    Bridge --> C24
    Bridge --> C26
    GitHub -- "方式 A：curl 下載並檢視後執行" --> Script
    Host -. "方式 B：離線備案 lxc file push" .-> Script
    Script --> C24
    Script --> C26
```

### 學習目標

完成本指南後，你將能夠：
- 在 Ubuntu Desktop 上安裝、初始化並驗證 LXD 系統容器環境，並處理常見的群組權限與 UFW 防火牆網橋問題。
- 同時部署 `pqc-2404` 與 `pqc-2604` 雙版本隔離容器，並建立可一秒還原的 `clean-base` 基準快照。
- 使用 `openssl` 與 `ssh` 原生指令，親自確認 Ubuntu 24.04 LTS 與 26.04 LTS 在後量子 KEM、數位簽章與 SSH 金鑰交換上的底層斷層。
- 從 GitHub 下載並檢視自動化檢測腳本 `01_pqc_readiness_check.sh`（或於離線環境以 `lxc file push` 推入），在容器內執行並取得標準化的 `[PASS]` / `[WARN]` / `[INFO]` 基準輸出。

---

## 1. 核心觀念：為什麼需要 LXD 雙容器與底層斷層

> **白話一句話**：**LXD 系統容器與快照（Snapshot）** 就像「電腦裡附帶存檔點的獨立小房間」。每個房間都跑著完整的 Ubuntu 作業系統，改設定不會弄髒你原本的桌面環境；實驗做完或改壞設定，只要一行指令就能在 1 秒內回到 `clean-base` 存檔點重新來過。

> **白話一句話**：**Ubuntu 24.04 與 26.04 的底層密碼學斷層**，就像是「舊款安全門框（OpenSSL 3.0.x）」與「新款標準門框（OpenSSL 3.5+）」的差別。Ubuntu 24.04 內建的 OpenSSL 3.0 與 OpenSSH 9.x 誕生於 NIST PQC 正式標準定案之前，原生認識的最多只有早期草案 `sntrup761`；到了 Ubuntu 26.04，系統核心密碼庫升級為 OpenSSL 3.5+ 與新版 OpenSSH，才直接把 NIST 正式標準 `ML-KEM`、`ML-DSA`、`SLH-DSA` 與 `mlkem768x25519` 納為內建基本功。

---

## 2. 在 Ubuntu Desktop 確認／安裝並初始化 LXD

Ubuntu Desktop 預設已內建 Snap 環境，部分版本也會預載 `lxd-installer`（首次呼叫 `lxc` 時引導安裝）。我們先檢查系統是否已經裝好 LXD；如果還沒安裝，直接透過 Canonical 官方 Snap 安裝即可。

```bash
# 檢查是否已安裝 lxd（若未安裝再執行下一行）
snap list lxd || sudo snap install lxd
```

安裝完成後，必須把目前登入的使用者帳號加入 `lxd` 群組，之後操作 `lxc` 指令才不需要每次都加 `sudo`。

```bash
# 確認目前帳號是否在 lxd 群組內，若無則加入並立即套用
getent group lxd | grep -qwF "$USER" || sudo usermod -aG lxd "$USER"
newgrp lxd
```

> [!NOTE]
> **若出現 `Command 'newgrp' not found`**：在較新的精簡環境中，`newgrp` 位於 `util-linux-extra` 套件（可執行 `sudo apt install -y util-linux-extra`），或是直接將目前的 Ubuntu Desktop 登出再重新登入，群組權限就會生效。

接下來執行最小化初始化，讓 LXD 自動建立預設儲存池與 `lxdbr0` 虛擬橋接網路（若之前已初始化過可跳過此步驟）。

```bash
# 以最小化預設值初始化 LXD（僅在全新安裝時執行一次）
lxd init --minimal
```

最後執行 `lxc list pqc-` 確認 LXD 守護行程已經正常回應，畫面應該會顯示一張空白的執行個體表格（代表環境就緒）。

```bash
# 驗證 LXD CLI 與背景服務可正常連線
lxc list pqc-
```

---

## 3. 建立 `pqc-2404` 與 `pqc-2604` 雙容器與基準快照

> [!TIP]
> **確認當前 LXD Project**：若你的宿主機平時有建立多個 LXD Project（例如開發／測試隔離專案），在建立容器前建議先執行 `lxc project list`，確認目前啟用的 Project（標記 `(current)` 者，一般預設為 `default`），避免容器建錯專案空間。

```bash
# 確認當前所在的 LXD Project
lxc project list
```

環境就緒後，我們從 Canonical 官方 `ubuntu:` 映像檔來源同時建立兩座容器：一座是代表現有企業主力的 `pqc-2404`（Ubuntu 24.04 LTS），另一座是代表原生 PQC 平台的 `pqc-2604`（Ubuntu 26.04 LTS）。

```bash
# 建立並啟動 Ubuntu 24.04 LTS 與 Ubuntu 26.04 LTS 隔離容器
lxc launch ubuntu:24.04 pqc-2404
lxc launch ubuntu:26.04 pqc-2604
```

等待幾秒讓容器完成開機與網路取得，接著用 `lxc list pqc-` 確認兩台容器的 `STATE` 都變成 `RUNNING`，且都有取得 `IPV4` 位址。

```bash
# 確認兩台容器的運行狀態與 IPv4 網路分配
lxc list pqc-
```

> [!WARNING]
> **若 `IPV4` 欄位空白（只有 `IPV6`）**：通常代表宿主機開啟了 `ufw` 防火牆並擋住了 `lxdbr0` 的 DHCP 與 NAT 流量。請在宿主機依序執行 `sudo ufw allow in on lxdbr0`、`sudo ufw route allow in on lxdbr0`、`sudo ufw reload`，再執行 `lxc restart pqc-2404 pqc-2604` 即可恢復。

確認兩台容器都能正常運作後，建議先等待兩座容器的 `cloud-init` 雲端初始化與網路配置完全就緒，再建立基準快照；否則太早拍攝快照，日後還原時可能會回到尚未初始化完畢的狀態。

```bash
# 等待兩座容器完成 cloud-init 初始化與網路設定
lxc exec pqc-2404 -- cloud-init status --wait
lxc exec pqc-2604 -- cloud-init status --wait
```

確認 `cloud-init` 完成後，立刻在還沒做任何改動前，為它們各自建立名為 `clean-base` 的乾淨基準快照，方便後續 `02 ~ 08` 篇指南反覆還原重用。

```bash
# 為兩座容器建立乾淨基準快照（供後續各篇實驗隨時還原）
lxc snapshot pqc-2404 clean-base
lxc snapshot pqc-2604 clean-base
```

再次執行 `lxc list pqc-`，確認表格最右側的 `SNAPSHOTS` 欄位已各自顯示為 `1`。

```bash
# 檢視容器清單與快照數量
lxc list pqc-
```

---

## 4. 手動執行 OpenSSL 與 OpenSSH 基準檢查

在跑自動化腳本之前，先用 `lxc exec` 直接在兩台容器內執行原生指令，親眼對比底層密碼學能力的差異。所有檢查指令都只用到 Ubuntu `Main` 內建的 `openssl` 與 `openssh-client`。

先看兩台容器的作業系統與 OpenSSL 版本：

```bash
# 查詢 pqc-2404 與 pqc-2604 的系統與 OpenSSL 版本
lxc exec pqc-2404 -- bash -c "grep PRETTY_NAME /etc/os-release && openssl version"
lxc exec pqc-2604 -- bash -c "grep PRETTY_NAME /etc/os-release && openssl version"
```

- **預期差異**：`pqc-2404` 會顯示 OpenSSL `3.0.x`；`pqc-2604` 則會顯示 OpenSSL `3.5+`。

接著檢查系統支援的 **KEM（金鑰封裝機制）** 演算法，觀察是否包含 NIST FIPS 203 標準的 `ML-KEM` 與混合群組 `X25519MLKEM768`。

```bash
# 檢查 OpenSSL KEM 演算法（注意：24.04 的 OpenSSL 3.0.x 不會列出 ML-KEM）
lxc exec pqc-2404 -- openssl list -kem-algorithms | grep -iE "ML-KEM|MLKEM|X25519MLKEM768" || echo "24.04 未原生支援 ML-KEM"
lxc exec pqc-2604 -- openssl list -kem-algorithms | grep -iE "ML-KEM|MLKEM|X25519MLKEM768"
```

- **預期差異**：`pqc-2404` 的 OpenSSL 3.0.x 尚未內建 NIST PQC，因此查不到 `ML-KEM`（部分 OpenSSL 3.0 環境若不支援該清單選項或無相符項目，就會落入 fallback 提示）；`pqc-2604` 則會清楚列出 `ML-KEM-512`、`ML-KEM-768`、`ML-KEM-1024` 以及 `X25519MLKEM768`（若想看 TLS 1.3 協商群組，也可在 26.04 搭配 `openssl list -tls-groups | grep -i mlkem` 交叉確認）。

再來檢查 **數位簽章（Signature）** 演算法，確認是否具備 FIPS 204（`ML-DSA`）與 FIPS 205（`SLH-DSA`）。

```bash
# 檢查 OpenSSL 後量子數位簽章演算法
lxc exec pqc-2404 -- openssl list -signature-algorithms | grep -iE "ML-DSA|SLH-DSA" || echo "24.04 未原生支援 ML-DSA / SLH-DSA"
lxc exec pqc-2604 -- openssl list -signature-algorithms | grep -iE "ML-DSA|SLH-DSA"
```

- **預期差異**：`pqc-2404` 找不到任何 `ML-DSA` 或 `SLH-DSA`；`pqc-2604` 則會完整列出 `ML-DSA-44`、`ML-DSA-65`、`ML-DSA-87` 與多組 `SLH-DSA` 雜湊簽章變體。

最後檢查 **OpenSSH 用戶端** 支援的金鑰交換（KEX）演算法，比對正式標準 `mlkem768x25519` 與早期草案 `sntrup761`。

```bash
# 檢查 OpenSSH 支援的後量子混合 KEX 演算法
lxc exec pqc-2404 -- bash -c "ssh -V; ssh -Q kex | grep -E 'mlkem|sntrup' || true"
lxc exec pqc-2604 -- bash -c "ssh -V; ssh -Q kex | grep -E 'mlkem|sntrup' || true"
```

- **預期差異**：`pqc-2404` 搭載 OpenSSH 9.x，只看得到早期草案 `sntrup761x25519-sha512`（可能含 `@openssh.com` 後綴），尚未支援 NIST 正式標準；`pqc-2604` 搭載 OpenSSH 10.x，會正式支援並預設優先採用 `mlkem768x25519-sha256`。

---

## 5. 使用自動化就緒度檢測腳本 `01_pqc_readiness_check.sh`

為了把上述檢查項目標準化，並同時確認系統是否已安裝 `nginx` 或 `openssh-server`（以及是否動態連結系統 `libssl`），我們將配套檢測腳本放進兩座容器執行。你可以依照實驗環境是否能連上網際網路，選擇從 GitHub 直接下載，或由宿主機推入本機檔案。

### 方式 A（線上環境推薦）：從 GitHub 下載腳本後執行

基於資安最佳實踐，請**不要**直接把遠端腳本管線導給 shell 執行（例如 `curl ... | bash`），而是拆成「下載 → 檢視 → 執行」的步驟。先透過 `lxc exec` 從 GitHub Repo（[`ikusupuroaj/ubuntu-pqc-lab`](https://github.com/ikusupuroaj/ubuntu-pqc-lab)）將原始腳本下載至兩座容器的 `/tmp/` 目錄：

```bash
# 從 GitHub Raw 下載檢測腳本至 pqc-2404 與 pqc-2604 容器的 /tmp/
lxc exec pqc-2404 -- curl -fsSL https://raw.githubusercontent.com/ikusupuroaj/ubuntu-pqc-lab/main/scripts/01_pqc_readiness_check.sh -o /tmp/01_pqc_readiness_check.sh
lxc exec pqc-2604 -- curl -fsSL https://raw.githubusercontent.com/ikusupuroaj/ubuntu-pqc-lab/main/scripts/01_pqc_readiness_check.sh -o /tmp/01_pqc_readiness_check.sh
```

下載完成後，先用 `head -n 30`（或改用 `less` 完整瀏覽）檢視腳本內容，確認來源與指令無誤：

```bash
# 檢視下載後的腳本前 30 行內容（亦可改用 less 完整瀏覽）
lxc exec pqc-2404 -- head -n 30 /tmp/01_pqc_readiness_check.sh
lxc exec pqc-2604 -- head -n 30 /tmp/01_pqc_readiness_check.sh
```

確認內容沒有問題後，再於兩座容器內透過 `bash` 執行腳本。執行後會輸出結構化的 `[PASS]`、`[WARN]` 與 `[INFO]` 摘要，方便直接複製貼回下方日誌歸檔區：

```bash
# 確認腳本內容無誤後，分別於兩座容器執行 PQC 就緒度檢測
lxc exec pqc-2404 -- bash /tmp/01_pqc_readiness_check.sh
lxc exec pqc-2604 -- bash /tmp/01_pqc_readiness_check.sh
```

> [!NOTE]
> **若未來將 Repo 設為 Private（私人儲存庫）**：`raw.githubusercontent.com` 將無法匿名下載。屆時請改為在 `curl` 加上授權標頭（例如 `-H "Authorization: Bearer <GITHUB_TOKEN>"`），或改採下方的「**方式 B**」由宿主機直接推入腳本。

### 方式 B（離線／氣隙環境備案）：從本機推入腳本

若測試環境處於離線／氣隙（Air-gapped）網路，或該 Repo 已設為 Private 且不便在容器內使用 Token，請在 Ubuntu Desktop 宿主機切換到本專案目錄（或直接指定腳本路徑），以 `lxc file push` 將本機的 `scripts/01_pqc_readiness_check.sh` 推入兩座容器的 `/tmp/` 目錄：

```bash
# 從宿主機將檢測腳本推入 pqc-2404 與 pqc-2604 容器
lxc file push scripts/01_pqc_readiness_check.sh pqc-2404/tmp/01_pqc_readiness_check.sh
lxc file push scripts/01_pqc_readiness_check.sh pqc-2604/tmp/01_pqc_readiness_check.sh
```

推入完成後，同樣透過 `lxc exec` 分別在兩座容器內執行腳本並記錄輸出：

```bash
# 於兩座容器內執行推入的 PQC 就緒度檢測腳本
lxc exec pqc-2404 -- bash /tmp/01_pqc_readiness_check.sh
lxc exec pqc-2604 -- bash /tmp/01_pqc_readiness_check.sh
```

---

## 6. 實驗完畢後的快照還原與資源管理

跑完基準檢測後，如果你剛剛有在容器內測試安裝額外套件，或是想把測試痕跡清乾淨以維持基準環境，隨時可以用 `lxc restore` 還原回 `clean-base` 快照。

```bash
# 將容器一秒還原至乾淨的 clean-base 基準快照
lxc restore pqc-2404 clean-base
lxc restore pqc-2604 clean-base
```

如果暫時不再使用這兩台測試容器（例如準備關機休息，或留待下一篇指南再開機），建議先將容器停止，釋放宿主機記憶體與 CPU 資源。

```bash
# 停止測試容器以釋放 Ubuntu Desktop 記憶體與 CPU 資源
lxc stop pqc-2404 pqc-2604
```

---

## 7. 實機驗證日誌歸檔區

> [!NOTE]
> **實測狀態：已實測通過（2026-12-12）**  
> 以下完整收錄來自實測環境 **`demo-ubuntu`**（**Ubuntu 26.04.1 LTS + LXD 6.10.3 LTS**，執行日期：**2026-12-12**）之逐字終端輸出。

### 7.1 手動檢查輸出（`pqc-2404` vs `pqc-2604`）

- **執行日期**：2026-12-12
- **宿主機／LXD 版本**：`demo-ubuntu`（Ubuntu 26.04.1 LTS + LXD 6.10.3 LTS）
- **終端輸出**：

```text
=== 24.04 MANUAL ===
OpenSSL 3.0.13 30 Jan 2024 (Library: OpenSSL 3.0.13 30 Jan 2024)
  { 1.2.840.113549.1.1.1, 2.5.8.1.1, RSA, rsaEncryption } @ default
sntrup761x25519-sha512@openssh.com
=== 26.04 MANUAL ===
OpenSSL 3.5.5 27 Jan 2026 (Library: OpenSSL 3.5.5 27 Jan 2026)
  { 2.16.840.1.101.3.4.4.1, id-alg-ml-kem-512, ML-KEM-512, MLKEM512 } @ default
  { 2.16.840.1.101.3.4.4.2, id-alg-ml-kem-768, ML-KEM-768, MLKEM768 } @ default
  { 2.16.840.1.101.3.4.4.3, id-alg-ml-kem-1024, ML-KEM-1024, MLKEM1024 } @ default
  X25519MLKEM768 @ default
  X448MLKEM1024 @ default
  SecP256r1MLKEM768 @ default
  SecP384r1MLKEM1024 @ default
  { 2.16.840.1.101.3.4.3.17, id-ml-dsa-44, ML-DSA-44, MLDSA44 } @ default
  { 2.16.840.1.101.3.4.3.18, id-ml-dsa-65, ML-DSA-65, MLDSA65 } @ default
  { 2.16.840.1.101.3.4.3.19, id-ml-dsa-87, ML-DSA-87, MLDSA87 } @ default
  { 2.16.840.1.101.3.4.3.20, id-slh-dsa-sha2-128s, SLH-DSA-SHA2-128s } @ default
  { 2.16.840.1.101.3.4.3.21, id-slh-dsa-sha2-128f, SLH-DSA-SHA2-128f } @ default
  { 2.16.840.1.101.3.4.3.22, id-slh-dsa-sha2-192s, SLH-DSA-SHA2-192s } @ default
  { 2.16.840.1.101.3.4.3.23, id-slh-dsa-sha2-192f, SLH-DSA-SHA2-192f } @ default
  { 2.16.840.1.101.3.4.3.24, id-slh-dsa-sha2-256s, SLH-DSA-SHA2-256s } @ default
  { 2.16.840.1.101.3.4.3.25, id-slh-dsa-sha2-256f, SLH-DSA-SHA2-256f } @ default
  { 2.16.840.1.101.3.4.3.26, id-slh-dsa-shake-128s, SLH-DSA-SHAKE-128s } @ default
sntrup761x25519-sha512
sntrup761x25519-sha512@openssh.com
mlkem768x25519-sha256
```

### 7.2 GitHub 下載與 `01_pqc_readiness_check.sh` 實測輸出

- **執行日期**：2026-12-12
- **宿主機／LXD 版本**：`demo-ubuntu`（Ubuntu 26.04.1 LTS + LXD 6.10.3 LTS）
- **終端輸出**：

```text
=== 24.04 SCRIPT ===
============================================================
 Ubuntu PQC Readiness Check (OS / OpenSSL / OpenSSH / Nginx)
============================================================

=== 1. 作業系統與核心資訊 ===
[INFO] 作業系統：Ubuntu 24.04.5 LTS (VERSION_ID=24.04)
[INFO] 核心版本：7.0.0-48-generic

=== 2. OpenSSL 版本與後量子 KEM 支援 ===
[INFO] OpenSSL 版本：OpenSSL 3.0.13 30 Jan 2024 (Library: OpenSSL 3.0.13 30 Jan 2024)
[WARN] openssl list -kem-algorithms 未包含 ML-KEM
[WARN] openssl list -kem-algorithms（與 -tls-groups）均未包含 X25519MLKEM768

=== 3. OpenSSL 後量子數位簽章支援 ===
[WARN] openssl list -signature-algorithms 未包含 ML-DSA
[WARN] openssl list -signature-algorithms 未包含 SLH-DSA

=== 4. OpenSSH 金鑰交換（KEX）支援 ===
[INFO] OpenSSH 用戶端版本：OpenSSH_9.6p1 Ubuntu-3ubuntu13.20, OpenSSL 3.0.13 30 Jan 2024
[WARN] ssh -Q kex 未包含正式標準 mlkem768x25519
[INFO] ssh -Q kex 包含早期草案混合 KEX：sntrup761x25519-sha512@openssh.com

=== 5. 系統服務與動態函式庫連結檢查（nginx / openssh-server） ===
[INFO] nginx 尚未安裝（略過檢查）
[INFO] openssh-server (sshd) 已安裝（路徑：/usr/sbin/sshd，版本：OpenSSH_9.6p1 Ubuntu-3ubuntu13.20, OpenSSL 3.0.13 30 Jan 2024）
[INFO] openssh-server (sshd) 未直接連結 libssl，但已動態連結系統 libcrypto：libcrypto.so.3 => /lib/x86_64-linux-gnu/libcrypto.so.3 (0x00007a666c800000)

=== 檢測摘要 ===
PASS: 0 | WARN: 5 | INFO: 8
整體判定：部分或全部 NIST 原生 PQC 能力尚未就緒（常見於 Ubuntu 24.04 LTS 基準環境，請依上方 [WARN] 項目對照升級或過渡方案）。
=== 26.04 SCRIPT ===
============================================================
 Ubuntu PQC Readiness Check (OS / OpenSSL / OpenSSH / Nginx)
============================================================

=== 1. 作業系統與核心資訊 ===
[INFO] 作業系統：Ubuntu 26.04.1 LTS (VERSION_ID=26.04)
[INFO] 核心版本：7.0.0-48-generic

=== 2. OpenSSL 版本與後量子 KEM 支援 ===
[INFO] OpenSSL 版本：OpenSSL 3.5.5 27 Jan 2026 (Library: OpenSSL 3.5.5 27 Jan 2026)
[PASS] openssl list -kem-algorithms 支援 ML-KEM：  { 2.16.840.1.101.3.4.4.1, id-alg-ml-kem-512, ML-KEM-512, MLKEM512 } @ default;  { 2.16.840.1.101.3.4.4.2, id-alg-ml-kem-768, ML-KEM-768, MLKEM768 } @ default;  { 2.16.840.1.101.3.4.4.3, id-alg-ml-kem-1024, ML-KEM-1024, MLKEM1024 } @ default;  X25519MLKEM768 @ default;  X448MLKEM1024 @ default;  SecP256r1MLKEM768 @ default;  SecP384r1MLKEM1024 @ default;
[PASS] openssl list -kem-algorithms 支援 X25519MLKEM768

=== 3. OpenSSL 後量子數位簽章支援 ===
[PASS] openssl list -signature-algorithms 支援 ML-DSA：  { 2.16.840.1.101.3.4.3.17, id-ml-dsa-44, ML-DSA-44, MLDSA44 } @ default;  { 2.16.840.1.101.3.4.3.18, id-ml-dsa-65, ML-DSA-65, MLDSA65 } @ default;  { 2.16.840.1.101.3.4.3.19, id-ml-dsa-87, ML-DSA-87, MLDSA87 } @ default;
[PASS] openssl list -signature-algorithms 支援 SLH-DSA（共偵測到 12 筆變體）

=== 4. OpenSSH 金鑰交換（KEX）支援 ===
[INFO] OpenSSH 用戶端版本：OpenSSH_10.2p1 Ubuntu-2ubuntu3.8, OpenSSL 3.5.5 27 Jan 2026
[PASS] ssh -Q kex 支援 NIST 正式標準混合 KEX：mlkem768x25519-sha256
[INFO] ssh -Q kex 包含早期草案混合 KEX：sntrup761x25519-sha512 sntrup761x25519-sha512@openssh.com

=== 5. 系統服務與動態函式庫連結檢查（nginx / openssh-server） ===
[INFO] nginx 尚未安裝（略過檢查）
[INFO] openssh-server (sshd) 已安裝（路徑：/usr/sbin/sshd，版本：OpenSSH_10.2p1 Ubuntu-2ubuntu3.8, OpenSSL 3.5.5 27 Jan 2026）
[INFO] openssh-server (sshd) 未直接連結 libssl，但已動態連結系統 libcrypto：libcrypto.so.3 => /lib/x86_64-linux-gnu/libcrypto.so.3 (0x00007c22d1e00000)

=== 檢測摘要 ===
PASS: 5 | WARN: 0 | INFO: 8
整體判定：原生 PQC 核心演算法就緒（符合 Ubuntu 26.04 LTS / OpenSSL 3.5+ 與 OpenSSH mlkem768x25519 基線）。
```

### 7.3 快照還原與停止狀態驗證輸出

- **執行日期**：2026-12-12
- **宿主機／LXD 版本**：`demo-ubuntu`（Ubuntu 26.04.1 LTS + LXD 6.10.3 LTS）
- **終端輸出**：

```text
ls: cannot access '/tmp/01_pqc_readiness_check.sh': No such file or directory
+----------+---------+------+------+-----------+-----------+
|   NAME   |  STATE  | IPV4 | IPV6 |   TYPE    | SNAPSHOTS |
+----------+---------+------+------+-----------+-----------+
| pqc-2404 | STOPPED |      |      | CONTAINER | 1         |
+----------+---------+------+------+-----------+-----------+
| pqc-2604 | STOPPED |      |      | CONTAINER | 1         |
+----------+---------+------+------+-----------+-----------+
```
