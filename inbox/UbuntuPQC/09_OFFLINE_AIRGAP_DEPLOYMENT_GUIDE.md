# 09｜政府與金融斷網機房（Air-Gapped）PQC 離線準備與部署實戰指南

- **適用對象**：政府機關、國防單位、高機敏金融核心機房與關鍵基礎設施之系統整合商（SI）、資安維運團隊（SecOps / Infra）
- **適用版本**：Ubuntu 26.04 LTS / Ubuntu 24.04 LTS ＋ LXD 5.x / 6.x
- **先備條件**：外網準備機（Staging Host，可連網）與斷網機房目標機（Air-Gapped Host，完全無外網連線）之間具備實體隔離媒體擺渡流程（加密隨身碟／單向光閘／唯讀光碟）
- **銜接指南**：本指南為 [`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md) 與 `01`～`08` 實戰篇之斷網落地延伸，並與自動化驗證腳本 [`scripts/run_pqc_lab.sh`](scripts/run_pqc_lab.sh) 的 `--offline-dir` 參數完全對齊。

---

## 架構總覽與學習目標

在政府與金融機構的實體隔離網路（Air-Gapped Network）中，系統無法連線 Canonical 官方映像伺服器、APT 套件庫、Snap Store 或 GitHub。本指南採取「**外網備料封裝 → 雜湊簽章擺渡 → 斷網匯入驗證**」的三段式供應鏈交付模型，讓 `01`～`08` 全部後量子密碼學（PQC）實驗與生產元件都能在零網際網路條件下完整落地。

```mermaid
flowchart LR
    subgraph Staging["外網準備機 Staging Host (Online)"]
        S1["匯出 LXD Image<br/>(ubuntu:24.04 / 26.04)"]
        S2["下載完整 APT .deb 相依包<br/>+ dpkg-scanpackages"]
        S3["snap download openbao<br/>(.snap + .assert)"]
        S4["打包 ubuntu-pqc-lab<br/>+ 產出 SHA256SUMS"]
    end

    subgraph Media["實體隔離擺渡媒體 (USB / 光碟 / 審計閘道)"]
        M1["ubuntu-pqc-offline/<br/>(images / apt / snaps / repo)"]
    end

    subgraph Airgap["斷網機房目標機 Air-Gapped Host (Offline)"]
        A1["sha256sum 完整性校驗"]
        A2["lxc image import<br/>匯入 24.04 / 26.04"]
        A3["run_pqc_lab.sh --offline-dir<br/>自動掛載本地 APT 與 Snap"]
        A4["完成 01~08 PQC 驗證<br/>與 --cleanup 安全清理"]
    end

    S1 --> M1
    S2 --> M1
    S3 --> M1
    S4 --> M1
    M1 --> A1 --> A2 --> A3 --> A4
```

### 學習目標

完成本指南後，您將能夠：
1. 辨識斷網機房執行 Ubuntu PQC 驗證與部署時會遭遇的 **四大斷網障礙** 與底層原因。
2. 在外網準備機（Staging Host）一次性打包包含 **LXD 映像檔、全相依 APT 本地套件庫、OpenBao Snap 與驗證腳本** 的標準離線媒體包（`ubuntu-pqc-offline/`）。
3. 在無外網環境的目標機完成 `sha256sum` 校驗、`lxc image import`、`snap ack` / `snap install` 與本地 APT 來源掛載。
4. 使用 `./scripts/run_pqc_lab.sh --offline-dir <路徑>` 一鍵驗證 `01`～`08` PQC 能力，並依合規查核表完成清理與稽核留存。

---

## 第 1 章：斷網機房面臨的四大障礙

> **白話一句話**：平常在連網電腦跑得動的自動化指令，進到完全斷網的機房後，只要有任何一個檔案臨時想「上網現抓」，整個流程就會在第一步卡死；我們必須把所有「現場現抓」的動作，提前搬到外網準備機一次打包帶進去。

在連網環境執行 [`01`](01_LXD_SANDBOX_AND_PQC_READINESS.md)～[`08`](08_COMBO_B_PURE_MLDSA_PKI_AND_CRL_LAB.md) 篇指南時，背後仰賴四條對外網路通道。進入 Air-Gapped 機房後，這四條通道會同時中斷：

| 障礙編號 | 依賴項目 | 斷網失敗現象 | 離線解決策略 |
| :---: | :--- | :--- | :--- |
| **障礙 1** | **LXD 容器映像檔**（`ubuntu:24.04` / `26.04`） | `lxc launch ubuntu:26.04` 無法連線 `cloud-images.ubuntu.com` 導致建立失敗 | 於外網機 `lxc image export` 匯出壓縮映像，於內網 `lxc image import` 註冊別名 |
| **障礙 2** | **APT 套件庫**（`nginx`、`softhsm2`、`certbot` 等） | `apt-get update` 與 `apt-get install` 無法連線 `archive.ubuntu.com` | 於外網機潔淨容器用 `--download-only` 取齊全部遞迴 `.deb` 相依包，並以 `dpkg-scanpackages` 建置 `file:` 本地倉 |
| **障礙 3** | **Snap 商店**（`openbao --channel=2/stable`） | `snap install openbao` 無法連線 `api.snapcraft.io` 下載套裝與斷言憑證 | 於外網機執行 `snap download openbao --channel=2/stable` 同時帶走 `.snap` 與 `.assert` 簽章檔 |
| **障礙 4** | **GitHub 腳本與工具下載** | `curl https://raw.githubusercontent.com/...` 連線逾時或 DNS 解析失敗 | 將整份 `ubuntu-pqc-lab`（含 `scripts/`）納入離線媒體包，`run_pqc_lab.sh` 自動優先讀取本地腳本 |

為了讓後續自動化工具與手工操作都能無縫銜接，請統一採用以下標準離線媒體包目錄結構（`ubuntu-pqc-offline/`）：

```text
ubuntu-pqc-offline/
├── SHA256SUMS                    # 全媒體包檔案雜湊校驗清單
├── images/                       # 障礙 1：LXD 映像檔匯出結果
│   ├── ubuntu-24.04-lxd.tar.gz
│   ├── ubuntu-24.04-lxd.tar.gz.root
│   ├── ubuntu-26.04-lxd.tar.gz
│   └── ubuntu-26.04-lxd.tar.gz.root
├── apt/                          # 障礙 2：依 OS 版本分離之本地 APT 套件庫
│   ├── 24.04/
│   │   ├── *.deb
│   │   └── Packages.gz
│   └── 26.04/
│       ├── *.deb
│       └── Packages.gz
├── snaps/                        # 障礙 3：OpenBao Snap 本體與簽章斷言
│   ├── openbao_*.assert
│   └── openbao_*.snap
└── repo/                         # 障礙 4：本技術庫與自動化腳本
    └── scripts/
        ├── 01_pqc_readiness_check.sh
        ├── 02_cbom_scan.py
        └── run_pqc_lab.sh
```

---

## 第 2 章：外網準備機（Staging Host）打包離線媒體包

本章所有指令皆在 **具備網際網路連線的外網準備機（建議為與目標機同架構 `amd64` / `x86_64` 的 Ubuntu 26.04 LTS + LXD 主機）** 執行。

### 2.1 建立標準離線包目錄與安裝打包工具

先建立 `/tmp/ubuntu-pqc-offline` 工作目錄架構，並確認外網機已安裝 `dpkg-dev`（提供 `dpkg-scanpackages` 建立本地 APT 索引）與 `snapd`。

```bash
# 建立離線媒體包目錄架構，並安裝本地 APT 索引建置工具 dpkg-dev
OFFLINE_ROOT="/tmp/ubuntu-pqc-offline"
mkdir -p "${OFFLINE_ROOT}"/{images,apt/24.04,apt/26.04,snaps,repo}
sudo apt-get update && sudo apt-get install -y dpkg-dev git
```

### 2.2 匯出 `ubuntu:24.04` 與 `ubuntu:26.04` LXD 映像檔

> **白話一句話**：`lxc image export` 就像把剛從官方網站下載好的系統光碟母片完整拷貝出來；Ubuntu 官方映像通常會拆成「系統說明檔（`.tar.gz`）」與「檔案系統本體（`.tar.gz.root`）」兩個檔案，搬運時兩者必須成對帶著走。

使用 `lxc image export` 將 `ubuntu:24.04` 與 `ubuntu:26.04` 匯出至 `images/` 目錄（目標為已存在的路徑前綴時，LXD 會依映像格式自動產生單一 `.tar.gz` 或成對的 `.tar.gz` ＋ `.tar.gz.root`）。

```bash
# 從 Canonical ubuntu: remote 匯出 24.04 與 26.04 LXD 容器映像檔
lxc image export ubuntu:24.04 "${OFFLINE_ROOT}/images/ubuntu-24.04-lxd"
lxc image export ubuntu:26.04 "${OFFLINE_ROOT}/images/ubuntu-26.04-lxd"
ls -lh "${OFFLINE_ROOT}/images/"
```

### 2.3 取齊所有 APT `.deb` 相依套件並建置本地套件庫

> **白話一句話**：只用單純的 `apt-get download nginx` 只會抓到 `nginx` 自己這張拼圖，卻會漏掉它背後仰賴的十幾塊小拼圖（例如 `libnginx-mod-*`、`libpcre2`）。最穩妥的做法是開兩座一次性的潔淨容器，請 `apt-get install --download-only` 模擬全新系統把**所有遞迴相依套件**一次抓齊！

先確認需要為 `01`～`08` 準備的套件清單：
- **Ubuntu 26.04 LTS（`apt/26.04`）**：`nginx`、`openssl`、`curl`、`jq`、`tcpdump`、`iproute2`、`apache2-utils`、`golang-go`、`testssl.sh`、`nmap`、`p11-kit`、`softhsm2`、`pkcs11-provider`、`opensc`、`certbot`、`python3-certbot-nginx`
- **Ubuntu 24.04 LTS（`apt/24.04`）**：`curl`、`openssl`、`python3`（供指南 `05` 後端與基準測試）以及（若需在 24.04 離線編譯 `oqs-provider` 時選配）`build-essential`、`cmake`、`ninja-build`、`libssl-dev`

我們利用兩座臨時容器 `pqc-stage-2604` 與 `pqc-stage-2404` 執行 `--download-only`，將 `/var/cache/apt/archives/*.deb` 全部拷貝至離線目錄，再以 `dpkg-scanpackages` 產生索引檔 `Packages.gz`（注意：打包完成後立即刪除這兩座臨時打包容器）。

```bash
# 啟動臨時打包容器下載完整遞迴 .deb 相依套件（絕不留存於系統中）
lxc launch ubuntu:26.04 pqc-stage-2604
lxc launch ubuntu:24.04 pqc-stage-2404
lxc exec pqc-stage-2604 -- cloud-init status --wait
lxc exec pqc-stage-2404 -- cloud-init status --wait

# 在 26.04 潔淨容器下載 01~08 所需全部套件與遞迴相依 .deb
lxc exec pqc-stage-2604 -- bash -c '
  set -e
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --download-only \
    nginx openssl curl jq tcpdump iproute2 apache2-utils golang-go \
    testssl.sh nmap p11-kit softhsm2 pkcs11-provider opensc \
    certbot python3-certbot-nginx
  tar -C /var/cache/apt/archives -cf /tmp/debs-2604.tar .
'
lxc file pull pqc-stage-2604/tmp/debs-2604.tar /tmp/debs-2604.tar
tar -xf /tmp/debs-2604.tar -C "${OFFLINE_ROOT}/apt/26.04" --wildcards '*.deb'

# 在 24.04 潔淨容器下載 24.04 基礎套件與遞迴相依 .deb
lxc exec pqc-stage-2404 -- bash -c '
  set -e
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --download-only \
    curl openssl python3 build-essential cmake ninja-build libssl-dev
  tar -C /var/cache/apt/archives -cf /tmp/debs-2404.tar .
'
lxc file pull pqc-stage-2404/tmp/debs-2404.tar /tmp/debs-2404.tar
tar -xf /tmp/debs-2404.tar -C "${OFFLINE_ROOT}/apt/24.04" --wildcards '*.deb'

# 刪除臨時打包容器與暫存壓縮檔
lxc delete --force pqc-stage-2604 pqc-stage-2404
rm -f /tmp/debs-2604.tar /tmp/debs-2404.tar
```

接著在兩個 `apt/<版本>/` 目錄下使用 `dpkg-scanpackages` 生成 `Packages.gz` 索引，讓斷網機房內的 `apt` 可以直接把它們當成合法套件庫讀取。

```bash
# 為 24.04 與 26.04 本地套件庫建立 Packages.gz 索引檔
(cd "${OFFLINE_ROOT}/apt/24.04" && dpkg-scanpackages . /dev/null | gzip -9c > Packages.gz)
(cd "${OFFLINE_ROOT}/apt/26.04" && dpkg-scanpackages . /dev/null | gzip -9c > Packages.gz)
ls -lh "${OFFLINE_ROOT}/apt/24.04/Packages.gz" "${OFFLINE_ROOT}/apt/26.04/Packages.gz"
```

> [!TIP]
> **若需於斷網環境執行指南 `05` 的 `oqs-provider` 原始碼編譯**：該指南僅於無法使用 26.04 反代卸載的非 FIPS 過渡場景才需編譯；若要離線支援，請在外網機先 `git clone --depth 1 --branch 0.12.0 https://github.com/open-quantum-safe/liboqs.git` 與 `--branch 0.8.0 https://github.com/open-quantum-safe/oqs-provider.git` 一併放入 `repo/oqs-src/`。

### 2.4 下載 `openbao` Snap（`.snap` 與 `.assert` 斷言憑證）

> **白話一句話**：斷網環境安裝 Snap 一定要帶兩個檔案：`.snap` 是軟體壓縮包本體，`.assert` 則是 Canonical 官方蓋過章的「數位保證書」。沒有 `.assert`，斷網系統就無法驗證這個 Snap 是不是被動過手腳。

使用 `snap download` 指定 `--channel=2/stable` 下載 `openbao`，並連同其依賴的基礎 Runtime（若目標容器已具備 `core22`/`core24` 則僅需 `openbao`，為求保險可同時確認 `snap info openbao` 所需的 `base` 並視需要一併下載）。

```bash
# 下載 openbao Snap (2/stable) 及其簽章斷言檔案至 snaps/
(cd "${OFFLINE_ROOT}/snaps" && snap download openbao --channel=2/stable)
ls -lh "${OFFLINE_ROOT}/snaps/"
```

### 2.5 打包技術庫腳本與產生 `SHA256SUMS` 校驗清單

將本專案 `scripts/`（包含 `run_pqc_lab.sh`、`01_pqc_readiness_check.sh`、`02_cbom_scan.py`）複製到 `repo/`，並對整包離線媒體產生 `SHA256SUMS`，供攜入機房後驗證傳輸無損與防竄改。

```bash
# 複製本技術庫（或 scripts/）至 repo/ 並產出全媒體包 SHA256SUMS
cp -r /path/to/ubuntu-pqc-lab/* "${OFFLINE_ROOT}/repo/"
(cd "${OFFLINE_ROOT}" && find . -type f ! -name 'SHA256SUMS' | sort | xargs sha256sum > SHA256SUMS)
head -n 20 "${OFFLINE_ROOT}/SHA256SUMS"
```

完成後，將整個 `/tmp/ubuntu-pqc-offline` 目錄壓縮成單一封存檔，或直接拷貝至經過資安掃描核准的擺渡媒體（例如加密隨身碟或光閘目錄）：

```bash
# 打包為單一離線交付壓縮檔（便於光閘擺渡與媒體稽核）
tar -C /tmp -czf /tmp/ubuntu-pqc-offline-bundle.tar.gz ubuntu-pqc-offline
sha256sum /tmp/ubuntu-pqc-offline-bundle.tar.gz
```

---

## 第 3 章：攜入斷網機房後之完整匯入與驗證步驟

本章所有指令皆在 **完全斷網（Air-Gapped）的目標機** 上執行。假設離線交付壓縮檔已透過合規擺渡機制放入 `/opt/ubuntu-pqc-offline-bundle.tar.gz`。

### 3.1 解壓縮與 `SHA256SUMS` 完整性驗算

進入目標機後，第一件事必須是核對 `SHA256SUMS`，確保光閘傳輸或隨身碟讀取過程未發生位元損毀。

```bash
# 解壓縮離線媒體包並驗證全檔案 SHA-256 校驗碼
sudo mkdir -p /opt
sudo tar -xzf /opt/ubuntu-pqc-offline-bundle.tar.gz -C /opt
(cd /opt/ubuntu-pqc-offline && sha256sum -c SHA256SUMS)
```

確認所有檔案皆顯示 `: OK` 後，再進行後續匯入作業。

### 3.2 匯入 LXD 映像檔（`lxc image import`）

將 `images/` 中的 Ubuntu 24.04 與 26.04 LXD 映像檔匯入本地 LXD 映像倉庫，並分別賦予明確別名 `pqc-offline-2404` 與 `pqc-offline-2604`（注意：若為雙檔格式，必須同時傳入 `.tar.gz` 與 `.tar.gz.root`；若為單檔合併格式，僅傳入 `.tar.gz` 即可）。

```bash
# 匯入離線 LXD 映像檔並設定別名（若無 .root 檔則僅傳單一 .tar.gz）
IMG_DIR="/opt/ubuntu-pqc-offline/images"

if [ -f "${IMG_DIR}/ubuntu-24.04-lxd.tar.gz.root" ]; then
  lxc image import "${IMG_DIR}/ubuntu-24.04-lxd.tar.gz" "${IMG_DIR}/ubuntu-24.04-lxd.tar.gz.root" --alias pqc-offline-2404
else
  lxc image import "${IMG_DIR}/ubuntu-24.04-lxd.tar.gz" --alias pqc-offline-2404
fi

if [ -f "${IMG_DIR}/ubuntu-26.04-lxd.tar.gz.root" ]; then
  lxc image import "${IMG_DIR}/ubuntu-26.04-lxd.tar.gz" "${IMG_DIR}/ubuntu-26.04-lxd.tar.gz.root" --alias pqc-offline-2604
else
  lxc image import "${IMG_DIR}/ubuntu-26.04-lxd.tar.gz" --alias pqc-offline-2604
fi

lxc image list
```

### 3.3 執行一鍵離線驗證（`run_pqc_lab.sh --offline-dir`）

> **白話一句話**：傳入 `--offline-dir /opt/ubuntu-pqc-offline` 後，`run_pqc_lab.sh` 會自動把本地 `apt` 套件庫送進容器裡、把預設連線網際網路的來源暫時關閉，並在 Guide 07 自動用 `snap ack` ＋ `snap install` 安裝 OpenBao——您完全不用手動在每台容器裡改設定檔。

先對 Guide `01`（基礎環境）與 Guide `03`（原生 ML-DSA / OpenSSH / Nginx）做快速冒煙測試，確認斷網匯入完全正常：

```bash
# 使用離線媒體包驗證 Guide 01 與 Guide 03（verify 模式測完自動清理臨時容器）
cd /opt/ubuntu-pqc-offline/repo
chmod +x scripts/run_pqc_lab.sh
./scripts/run_pqc_lab.sh --offline-dir /opt/ubuntu-pqc-offline --guide 01 --mode verify
./scripts/run_pqc_lab.sh --offline-dir /opt/ubuntu-pqc-offline --guide 03 --mode verify
```

確認前兩關全部亮起綠燈 `GREEN (100% PASS)` 後，即可一次執行全系列 `01`～`08` 離線端到端驗收：

```bash
# 於斷網機房執行 01 ~ 08 全系列離線自動化驗證
./scripts/run_pqc_lab.sh --offline-dir /opt/ubuntu-pqc-offline --guide all --mode verify
```

### 3.4 手動步驟參考：於生產主機或自建容器離線掛載 Snap 與 APT

若您不是要跑自動化驗證，而是要在斷網機房的**實體機或正式生產 LXD 容器**手動安裝上述元件，可依以下兩個標準片段執行：

**A. 手動掛載本地 APT 套件庫（以 Ubuntu 26.04 節點為例）**：

```bash
# 將離線 apt/26.04 複製至目標機 /opt/pqc-offline-apt 並設為唯一本地來源
sudo mkdir -p /opt/pqc-offline-apt
sudo cp -r /opt/ubuntu-pqc-offline/apt/26.04/* /opt/pqc-offline-apt/
sudo mv /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list.d/ubuntu.sources.disabled 2>/dev/null || true
echo "deb [trusted=yes] file:/opt/pqc-offline-apt ./" | sudo tee /etc/apt/sources.list.d/pqc-offline.list
sudo apt-get update
```

**B. 手動離線匯入斷言並安裝 `openbao` Snap**：

```bash
# 先以 snap ack 匯入官方數位斷言憑證，再安裝本地 .snap 檔
sudo snap ack /opt/ubuntu-pqc-offline/snaps/openbao_*.assert
sudo snap install /opt/ubuntu-pqc-offline/snaps/openbao_*.snap
snap info openbao | grep -E 'name:|publisher:|installed:|tracking:'
```

---

## 第 4 章：斷網機房合規查核與清理清單

完成離線部署或現場驗收後，機房管理員與資安稽核人員應依下表逐項查核軟體來源合規性並完成環境清理，確保機房主機維持零殘留狀態。

### 4.1 斷網軟體來源與授權合規查核表

| 元件名稱 | 倉庫來源 | 授權條款 | 稽核確認重點 |
| :--- | :--- | :--- | :--- |
| `openssl` / `openssh` / `nginx` | Canonical **`Main`** | Apache-2.0 / BSD / 2-clause BSD | 受 Ubuntu Pro 十年 ESM 安全支援覆蓋，原生提供 `ML-KEM` / `ML-DSA` |
| `softhsm2` / `pkcs11-provider` / `certbot` / `nmap` / `testssl.sh` | Canonical **`Universe`** | BSD / Apache-2.0 / GPL | 屬 `Universe` 倉庫；建議正式生產環境搭配 Ubuntu Pro 啟用 ESM Apps 維護覆蓋 |
| `openbao` Snap（`2/stable`） | Canonical Snap Store（官方發布） | **MPL-2.0** | 具備 `.assert` 斷言驗證簽章，無 BUSL 商業限制風險 |

### 4.2 測試完畢清理與零殘留驗證

在確認驗收報告已匯出歸檔後，執行 `--cleanup` 清理腳本建立的所有 `pqc-lab-*` 容器（**嚴格只刪除 `pqc-lab-` 前綴容器，絕不影響機房既有業務實例**），並視機房政策決定是否保留或移除 `/opt/ubuntu-pqc-offline` 媒體包。

```bash
# 1. 安全清除所有 pqc-lab-* 實驗容器（不動其他既有實例）
/opt/ubuntu-pqc-offline/repo/scripts/run_pqc_lab.sh --cleanup

# 2. 查核容器清單確認無殘留 pqc-lab-* 實例
lxc list

# 3. （選用）若為一次性驗收機，依機房安全規定清除離線媒體包與映像快取
# lxc image delete pqc-offline-2404 pqc-offline-2604
# sudo rm -rf /opt/ubuntu-pqc-offline /opt/ubuntu-pqc-offline-bundle.tar.gz
```
