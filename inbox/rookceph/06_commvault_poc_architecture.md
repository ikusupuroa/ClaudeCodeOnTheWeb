# 06｜階段 6：Commvault 11.44 POC 流程手冊（接軌客戶 K8s 開發環境）

> **2026-12-16 修訂**：對照官方文件更正兩點——All-in-One 主機不可用 Ubuntu；第 5.2 節改用 Application manifests 匯出後分批套用（原「選擇性物件還原／In-place Manifest Restore 自動剝離欄位」的說法查無官方依據）。

> **文件定位與實作狀態聲明（重要）**：本文件為 **POC（概念驗證）流程設計手冊，尚未於本實驗室實作 Commvault**。本手冊專門交付 **Commvault 工程師** 於對接「客戶開發環境 Kubernetes 叢集」或獨立 POC 環境時按表操課執行；本專案之 LXD 測試環境（`demo-ubuntu`）**不直接安裝 Commvault 元件**，僅提供已完成實機驗證的 Rook-Ceph 基準參數與階段 5 災難還原順序作為標準範本。  
> **依據標準**：Commvault Platform Release `11.44` 官方文件（`documentation.commvault.com`）＋ 本專案階段 2～5 實機驗證規範（[`02_rook_ceph_deployment.md`](02_rook_ceph_deployment.md)～[`05_ceph_cluster_recovery.md`](05_ceph_cluster_recovery.md)）  
> **核心部署拓撲**：**Commvault All-in-One 單機架構**（`CommServe` + `MediaAgent` + `Backup Gateway（K8s Access Node）` + `Linux File System Agent` 部署於同一台 Linux 主機），對接**客戶開發環境 K8s 叢集**  
> **Rook-Ceph 基準參考（供階段 5 對比驗收）**：`Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`（以客戶實際叢集備份前擷取之 `FSID` 為準）、`rook-ceph` Namespace、`myfs` CephFS、`csi-cephfsplugin-snapclass`

在企業導入容器化儲存（Rook-Ceph on Kubernetes）後，僅靠本地 `VolumeSnapshot`（階段 3）或人工匯出 `YAML` 至外部 VM（階段 4、階段 5）仍無法滿足企業稽核與自動化 RPO（Recovery Point Objective，復原點目標）需求。本手冊提供一套完整的 **Commvault `11.44` 單機 All-in-One POC 執行藍圖**，讓 Commvault 工程師能快速完成安裝建置、連線客戶開發環境 K8s 叢集，並逐項驗證 **4 大核心 POC 驗收情境**。

---

## 架構總覽與學習目標

先從全域視角理解 **Commvault All-in-One 主機** 如何與**客戶開發環境 K8s 叢集**進行控制平面（Control Plane）與資料平面（Data Plane）協作，以及本階段如何直接承接 **階段 5（[`05_ceph_cluster_recovery.md`](05_ceph_cluster_recovery.md)）** 的災難復原成果：

```mermaid
flowchart LR
    subgraph CV["Commvault 11.44 All-in-One 主機 (同一台 Linux 機器)"]
        CS["CommServe + Command Center<br/>(排程 / Backup Plan / Web UI)"]
        MA["MediaAgent + Disk Library<br/>(去重壓縮 / 本機磁碟備份庫)"]
        BG["Backup Gateway（K8s Access Node）<br/>+ Linux FS Agent / kscripts/ / mount -t ceph"]
    end

    subgraph K8S["客戶開發環境 Kubernetes 叢集 + Rook-Ceph"]
        API["K8s API Server (:6443)<br/>+ CSI external-snapshotter"]
        NS_CEPH["rook-ceph Namespace<br/>(Secret / ConfigMap / CephCluster YAML)"]
        APP_NS["業務 Namespace<br/>(Stateless App / PostgreSQL)"]
        CSI["CephFS PVC & VolumeSnapshot<br/>(csi-cephfsplugin-snapclass)"]
    end

    DISK[("底層 OSD 裸碟<br/>(未損毀之實體/區塊儲存)")]

    CS --> BG
    BG -- "1. ServiceAccount Token 探索與備份 YAML" --> API
    API --> NS_CEPH
    BG -- "2. 執行 kscripts Pre/Post Hook" --> APP_NS
    BG -- "3. CSI Snapshot + 暫時 Worker Pod 外送" --> CSI
    BG -- "4. mount -t ceph 直掛 CephFS Subvolume" --> CSI
    BG --> MA
    NS_CEPH -. "階段 5 關聯：保留憑證與映射即可原盤接回" .-> DISK
```

### 階段 6 實體拓撲與元件對照圖

![階段 6 架構圖](assets/stage6_arch.svg)

> **與階段 5（[`05_ceph_cluster_recovery.md`](05_ceph_cluster_recovery.md)）的關鍵關聯**：
> 只要底層 OSD 硬碟（及節點狀態）沒有實體損毀，Commvault 不需要逐顆去備份龐大的底層 OSD 區塊設備，**只需定期備份 `rook-ceph` Namespace**，就能完整留存叢集身分證（`rook-ceph-mon` Secret 內的 `FSID` 與金鑰）、節點座位表（`rook-ceph-mon-endpoints` ConfigMap）以及 `CephCluster` / `CephFilesystem` 部署 YAML。當 `rook-ceph` 控制平面誤刪或毀損時，只要從 Commvault 取出這批資產並嚴格依循階段 5 驗證過的順序還原，就能無痛接回原有底層儲存。

### 學習目標

完成本手冊的 POC 建置與驗收後，Commvault 與平台工程師將能掌握並驗證：
- 如何在單一 Linux 主機部署 **Commvault `11.44` All-in-One**（`CommServe` + `MediaAgent` + `Backup Gateway（K8s Access Node）` + `Linux File System Agent`）並設定本機 `Disk Library`（磁碟櫃）。
- 如何產生最小授權／叢集管理用 `ServiceAccount Token`，於 Command Center 連接客戶開發環境 K8s 叢集。
- **驗收 1（`Backup Gateway（K8s Access Node）` + CephFS + FS Agent）**：透過 `ceph-common` 直接掛載 CephFS Subvolume，以檔案系統代理程式（File System Agent）完成備份；並在不覆蓋原 CephFS 檔案的前提下，將備份還原至指定還原目錄（或於 `poc-restore-ns` 掛載驗證 Pod）核對 `sha256sum` 一致性。
- **驗收 2（無狀態應用 + Ceph CSI Snapshot）**：透過 `Application Group` 搭配 CSI `VolumeSnapshot` 與暫時 Worker Pod，將無狀態 App YAML 與 PV 資料外送，並透過 **Out-of-Place Restore** 還原至還原專用 Namespace `poc-restore-ns`（不影響原 Namespace）。
- **驗收 3（有狀態應用 PostgreSQL）**：依 Commvault `11.44` 官方規範於 `kscripts/` 配置成對 `prescript` / `postscript`（`CHECKPOINT; pg_backup_start` / `pg_backup_stop`）實現應用一致性（Application-Consistent）備份，並透過 **Out-of-Place Restore** 還原至還原專用 Namespace `poc-restore-ns`，同時理解 `11.44` Application-Aware Sidecar 模式定位。
- **驗收 4（Namespace 備份還原 Ceph Cluster）**：借鏡階段 5 實測順序，透過 `rook-ceph` Namespace 備份還原 `CephCluster`，驗證 `Cluster ID (FSID)` 一致性與底層儲存無縫接回。

---

## 1. 前置建置：Commvault 11.44 安裝建置與客戶 K8s 連線

> **白話一句話（為什麼 POC 採用 All-in-One 單機架構？）**：
> 在正式大型生產環境中，負責排程的總司令（`CommServe`）、負責寫入磁碟庫的搬運站（`MediaAgent`）以及對接 K8s 與掛載儲存的代理角色（`Backup Gateway（K8s Access Node）`）通常會分機部署；但在 **POC 概念驗證階段**，將這些角色（連同 `Linux File System Agent`）裝在同一台 Linux 主機上，既能大幅簡化防火牆規則與網路排錯，也能完整驗證所有資料流與 API 互動邏輯。

### 步驟 1：Commvault 11.44 All-in-One 安裝與 Disk Library 設定

#### 1.1 安裝 Commvault 11.44 核心套件與 `ceph-common`

依 Commvault `11.44` 官方 Linux 安裝文件（*Install the Commvault platform on Linux*），準備一台可同時連線**客戶 K8s API Server（`6443` 埠）**與**Ceph Monitor / OSD 網路**的支援版 Linux 主機（**RHEL 或 Rocky Linux**；`CommServe` 的官方支援清單不含 Ubuntu，Ubuntu 僅可作為 Access Node／MediaAgent，見 [CommServe Linux 系統需求](https://documentation.commvault.com/v11/commcell-console/commserve_server_system_requirements_linux.html)），掛載或解壓 `11.44` 安裝媒體後執行安裝程式，並務必勾選以下 4 個核心套件：

| 安裝套件名稱（Commvault 11.44） | 在本 POC 扮演的系統角色 | 對應驗收情境與功能說明 |
| :--- | :--- | :--- |
| **CommServe** | 控制平面與 Command Center Web UI | 提供備份排程（Plan）、Job 監控與還原操作介面 |
| **MediaAgent** | 資料傳輸引擎（Data Mover）與儲存管理 | 負責資料去重（Deduplication）、壓縮並寫入本機 `Disk Library` |
| **Virtual Server** | **`Backup Gateway（K8s Access Node）`** 核心模組 | 使該 Linux 主機具備探索 K8s API、建立 CSI Snapshot、派發暫時 Worker Pod 與執行 `kscripts/` 的能力 |
| **Linux File System Agent** | 檔案系統備份代理程式（FS Agent） | 配合 `Backup Gateway（K8s Access Node）` 掛載後的 CephFS 目錄執行檔案級備份與還原（**驗收 1**） |

先於該 All-in-One Linux 主機驗證 Commvault 核心服務皆已啟動，並確認系統套件庫具備 `ceph-common`（提供 `/usr/sbin/mount.ceph` 核心掛載工具，供**驗收 1** 使用）：

```bash
# [POC 前置步驟 - 於 Commvault All-in-One 主機執行] 檢查 Commvault 服務狀態
commvault status

# 安裝 ceph-common 套件以取得 mount.ceph（RHEL/Rocky；套件庫來源依環境準備，本步驟尚未實測）
sudo dnf install -y ceph-common
which mount.ceph && mount.ceph --version
```

> [!NOTE]
> **內核版本相容性提醒（承接階段 4 實測經驗）**：
> 若客戶端使用的是 Ceph v19/v20 以上版本搭配較新 Linux Kernel（如 Kernel `6.8+`），`client.admin` 預設金鑰可能因加密演算法不為核心 `libceph` 支援而遭拒；掛載 CephFS 時應優先使用 `rook-csi-cephfs-node` Secret 內的 **`keyType: aes` 憑證**（詳見驗收 1）。

#### 1.2 建立 Disk Library 與 Server Plan（Command Center）

於 All-in-One 主機掛載一塊獨立的備份目標磁碟空間（例如 `/var/lib/commvault/disklib` 與 `/var/lib/commvault/ddb`）後，登入 Commvault **Command Center** 建立本機磁碟櫃與備份計畫：

1. 開啟瀏覽器登入 Command Center，於左側導覽列進入 **Storage > Disk**，點擊 **Add disk storage** 建立 Disk Library。
2. 確認 **MediaAgent** 與路徑設定完成後，進入 **Manage > Plans > Server** 點擊 **Create server plan**，將剛建立的 Disk Library 綁定為 Primary Copy 目標。

| Command Center 頁面路徑 | 欄位名稱 | 建議 POC 設定值 | 說明 |
| :--- | :--- | :--- | :--- |
| **Storage > Disk > Add** | **Name** | `POC-Local-DiskLib` | 本機測試用 Disk Library 名稱 |
| **Storage > Disk > Add** | **MediaAgent** | `<all-in-one-hostname>` | 指定同一台 All-in-One 主機作為 MediaAgent |
| **Storage > Disk > Add** | **Backup location (Local path)** | `/var/lib/commvault/disklib` | 存放去重後備份資料的本機目錄（須保留足夠空間） |
| **Storage > Disk > Add** | **Deduplication DB (DDB) location** | `/var/lib/commvault/ddb` | 啟用去重以貼近企業實際寫入行為 |
| **Manage > Plans > Server** | **Plan Name / Primary Storage** | `POC-K8s-Plan` → `POC-Local-DiskLib` | 設為手動或每日備份，保留週期 7～14 天（供 POC 測試） |

---

### 步驟 2：連接客戶開發環境 K8s 叢集

#### 2.1 前置盤點與建立 K8s ServiceAccount / Token

> **白話一句話（為什麼 Commvault 需要 ServiceAccount 與 Token？）**：
> `ServiceAccount` 就像是發給 Commvault 的「K8s 系統門禁卡」，`ClusterRoleBinding` 決定這張卡可以進出哪些房間（POC 期間通常綁定 `cluster-admin` 以確保能讀寫 CRD、Secret、PVC 與 VolumeSnapshot），而 `Token` 則是感應卡裡的加密通行碼。

Commvault Command Center 精靈內建 **Get Kubernetes service token script** 工具，會自動產生對應指令；若需於客戶開發環境預先由 K8s 管理員建立，請先在可存取客戶叢集的控制端執行以下盤點與憑證建立指令（針對 K8s `1.24+` 版本，須額外建立 `kubernetes.io/service-account-token` Secret 以取得長期有效 Token）：

```bash
# [於客戶 K8s 控制端執行 - 前置盤點] 確認 API Endpoint、K8s 版本與 CSI Snapshotter 狀態
kubectl cluster-info
kubectl get nodes -o wide
kubectl get volumesnapshotclass
kubectl -n rook-ceph get cephcluster,cephfilesystem
```

確認 API Server 位址與 `VolumeSnapshotClass`（如 `csi-cephfsplugin-snapclass`）存在後，建立 Commvault 專用 `ServiceAccount`、`ClusterRoleBinding` 及 Token Secret，並印出 Token 字串：

```bash
# [於客戶 K8s 控制端執行] 建立 Commvault 存取用 ServiceAccount 與永久 Token Secret
cat <<'EOF' | kubectl apply -f -
apiVersion: v1
kind: ServiceAccount
metadata:
  name: commvault-backup-sa
  namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: commvault-backup-crb
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
  - kind: ServiceAccount
    name: commvault-backup-sa
    namespace: kube-system
---
apiVersion: v1
kind: Secret
metadata:
  name: commvault-backup-sa-token
  namespace: kube-system
  annotations:
    kubernetes.io/service-account.name: commvault-backup-sa
type: kubernetes.io/service-account-token
EOF

# 擷取 ServiceAccount Token 供下一步貼入 Command Center
kubectl -n kube-system get secret commvault-backup-sa-token -o jsonpath='{.data.token}' | base64 -d; echo
```

#### 2.2 於 Command Center 註冊客戶 K8s 叢集

取得 API Server URL 與 Token 後，依 Commvault `11.44` 官方流程於 Command Center 納管客戶 K8s 叢集：

1. 進入 Command Center：**Protect > Kubernetes**（切換至 **Clusters** 或 **Applications** 分頁），點擊 **Add cluster**。
2. 依下表逐欄填入客戶開發環境叢集資訊，並**指定同一台 All-in-One 主機作為 Backup Gateway（K8s Access Node）**：
3. 完成新增後，系統預設可能會提示建立 `Default` Application Group；建議先完成叢集註冊，再針對下節的 **4 大 POC 驗收情境** 分別建立乾淨明確的 Application Group 或 Subclient。

| Command Center 欄位 | 建議 POC 設定值 | 說明與注意事項 |
| :--- | :--- | :--- |
| **Cluster name** | `customer-dev-k8s` | 叢集顯示名稱；**請牢記此名稱**，驗收 3 的 `kscripts/<cluster_name>/` 資料夾必須與此完全一致 |
| **Kubernetes API server endpoint** | `https://<client-k8s-api-ip>:6443` | 由 `kubectl cluster-info` 取得之實際 API Endpoint |
| **Authentication method** | **Service account** | 選用 ServiceAccount Token 驗證（或貼上剛產出的 Token） |
| **Service account name** | `commvault-backup-sa` | 對應剛建立於 `kube-system` 的帳號 |
| **Service account token** | `<貼上 base64 解碼後的 JWT Token>` | 若需自簽憑證驗證，可視需求啟用 SSL 憑證匯入或 POC 測試停用驗證 |
| **Access node** | `<all-in-one-hostname>` | **指定與 CommServe/MediaAgent 同一台主機**（已安裝 Virtual Server 套件之 `Backup Gateway（K8s Access Node）`） |
| **Plan** | `POC-K8s-Plan` | 關聯至本機 `POC-Local-DiskLib` |

---

## 2. 驗收 1：Backup Gateway（K8s Access Node）+ CephFS + File System Agent 檔案備份還原

![驗收 1 流程圖：Backup Gateway（K8s Access Node）+ CephFS + File System Agent 檔案備份還原](assets/stage6_flow_uc1_fs.svg)

> **白話一句話（這套做法跟直接備份 K8s PVC 有什麼不同？）**：
> 有些企業環境希望「備份資料流不要在 K8s 裡啟動任何暫時 Worker Pod」，或是想把 CephFS 當成傳統共用網路磁碟（類似 NAS/NFS）直接交給檔案系統代理程式處理。這時 **Backup Gateway（K8s Access Node）**（All-in-One 主機）就扮演「外掛讀卡機」：利用階段 4 驗證過的 `mount -t ceph` 直接把目標 `PVC` 對應的 CephFS Subvolume 掛載到本機目錄，再由同一台主機上的 **Linux File System Agent** 把檔案備份進 `Disk Library`。

### 2.1 步驟一：於客戶 K8s 取得目標 PVC 的 CephFS 掛載三要素

與階段 4（[`04_juju_vm_cephfs_mount.md`](04_juju_vm_cephfs_mount.md)）邏輯完全相同，在 **Backup Gateway（K8s Access Node）** 掛載之前，先從客戶 K8s 叢集查出目標 `PVC` 的 `subvolumePath`、叢集 `FSID`、Monitor 位址清單（`rook-ceph-mon-endpoints`）以及相容於核心的 `rook-csi-cephfs-node` 金鑰（假設目標應用為 `default` Namespace 的 `app-cephfs-pvc`）：

```bash
# [於 K8s 控制端執行] 查詢目標 CephFS PVC 的 subvolumePath、FSID、MON IP 與憑證
TARGET_NS="default"
TARGET_PVC="app-cephfs-pvc"

PV_NAME=$(kubectl -n "${TARGET_NS}" get pvc "${TARGET_PVC}" -o jsonpath='{.spec.volumeName}')
SUBVOL_PATH=$(kubectl get pv "${PV_NAME}" -o jsonpath='{.spec.csi.volumeAttributes.subvolumePath}')
FSID=$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.ceph.fsid}')
MON_ADDRS=$(kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath='{.data.data}' | sed 's/[a-zA-Z0-9_-]*=//g; s/,/\//g')
CSI_USER=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userID}' | base64 -d)
CSI_KEY=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userKey}' | base64 -d)

echo "SUBVOL_PATH=${SUBVOL_PATH}"
echo "FSID=${FSID}"
echo "MON_ADDRS=${MON_ADDRS}"
echo "CSI_USER=${CSI_USER}"
```

### 2.2 步驟二：於 All-in-One Backup Gateway（K8s Access Node）掛載 CephFS Subvolume

將上一步取得的 `CSI_KEY` 安全寫入 All-in-One 主機的 `/etc/ceph/cv-csi-node.secret`（權限設為 `600`），建立掛載點 `/mnt/cv-cephfs-gw`，並透過 `mount -t ceph` 掛載目標 `PVC` 的真實資料目錄：

```bash
# [於 Commvault All-in-One 主機執行] 建立金鑰檔並掛載 CephFS Subvolume
sudo mkdir -p /etc/ceph /mnt/cv-cephfs-gw
printf '%s\n' "${CSI_KEY}" | sudo tee /etc/ceph/cv-csi-node.secret > /dev/null
sudo chmod 600 /etc/ceph/cv-csi-node.secret

# 掛載 CephFS（注意檔案系統名稱 myfs 與實際叢集一致）
sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=${SUBVOL_PATH}" /mnt/cv-cephfs-gw \
  -o "mon_addr=${MON_ADDRS},secretfile=/etc/ceph/cv-csi-node.secret"

# 確認掛載成功並記錄備份前檔案 SHA-256 基準值
df -Th /mnt/cv-cephfs-gw
ls -la /mnt/cv-cephfs-gw
sha256sum /mnt/cv-cephfs-gw/* | tee /tmp/uc1_before.sha256
```

### 2.3 步驟三：設定 File System Agent 備份與還原至指定還原目錄（不覆蓋原檔）

接著於 Commvault Command Center 設定 **Linux File System Agent** 保護 `/mnt/cv-cephfs-gw` 目錄：

1. 進入 Command Center：**Protect > File servers**，選取 All-in-One 主機（已安裝 Linux File System Agent）。
2. 建立新的 **Subclient**（或編輯預設 Subclient Content），依下表設定備份路徑與 Plan，並手動觸發 **Back up (Full)**：

| Command Center 欄位 | 建議 POC 設定值 | 說明 |
| :--- | :--- | :--- |
| **Client / File Server** | `<all-in-one-hostname>` | 同一台 All-in-One 主機（兼具 `Backup Gateway（K8s Access Node）` 與 FS Agent） |
| **Subclient Name** | `SC-BackupGW-CephFS` | 專責備份透過 `Backup Gateway（K8s Access Node）` 掛載之 CephFS 路徑 |
| **Backup Content (Path)** | `/mnt/cv-cephfs-gw` | 指定剛才 `mount -t ceph` 掛載的目錄 |
| **Plan** | `POC-K8s-Plan` | 寫入本機 `POC-Local-DiskLib` |

1. 待 Full Backup 顯示 **Completed** 後，**保留原 CephFS 檔案不覆蓋**，並準備專屬的還原驗證目標（可於 All-in-One 主機建立指定還原目錄 `/mnt/cv-cephfs-restore`，或於還原專用 Namespace `poc-restore-ns` 建立驗證 PVC 並將其 Subvolume 掛載至 `/mnt/cv-cephfs-restore`）：

```bash
# [於 K8s 控制端與 All-in-One 主機執行] 建立還原專用 Namespace poc-restore-ns 與指定還原目錄（不刪除原 CephFS 檔案）
kubectl create namespace poc-restore-ns --dry-run=client -o yaml | kubectl apply -f -
sudo mkdir -p /mnt/cv-cephfs-restore

# （選用：若欲於 poc-restore-ns 掛載驗證 Pod 核對，先建立驗證 PVC 並將其 Subvolume 掛載至 /mnt/cv-cephfs-restore）
cat <<'EOF' | kubectl -n poc-restore-ns apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: uc1-restore-verify-pvc
spec:
  accessModes: ["ReadWriteMany"]
  storageClassName: rook-cephfs
  resources:
    requests:
      storage: 1Gi
EOF

RESTORE_PV=$(kubectl -n poc-restore-ns get pvc uc1-restore-verify-pvc -o jsonpath='{.spec.volumeName}')
RESTORE_SUBVOL=$(kubectl get pv "${RESTORE_PV}" -o jsonpath='{.spec.csi.volumeAttributes.subvolumePath}')
sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=${RESTORE_SUBVOL}" /mnt/cv-cephfs-restore \
  -o "mon_addr=${MON_ADDRS},secretfile=/etc/ceph/cv-csi-node.secret"
```

2. 回到 Command Center：**Protect > File servers > `<all-in-one-hostname>` > `SC-BackupGW-CephFS` > Restore**，勾選目標備份檔案，依下表執行 **Out-of-place Restore（還原至指定還原目錄，不覆蓋原 CephFS 檔案）**：

| Command Center 欄位 | 建議 POC 設定值 | 說明 |
| :--- | :--- | :--- |
| **Restore type / Destination** | **Out-of-place（Restore to a different folder）** | 明確指定異地還原路徑，確保原 CephFS 目錄不受影響 |
| **Destination path** | `/mnt/cv-cephfs-restore` | 指定還原目錄（可對應 `poc-restore-ns/uc1-restore-verify-pvc` 掛載點） |
| **Unconditional overwrite** | **不勾選** | 嚴格保留原 `/mnt/cv-cephfs-gw` 與 `default` 端檔案不被覆蓋 |

3. 還原任務完成後，分別比對指定還原目錄（或於 `poc-restore-ns` 掛載驗證 Pod）的 `sha256sum` 與檔案內容，並確認原 CephFS 檔案維持完整未遭覆蓋：

```bash
# [於 All-in-One 主機執行] 核對指定還原目錄與原檔 sha256sum 一致性（不覆蓋原檔）
diff -u <(awk '{print $1}' /tmp/uc1_before.sha256) <(sha256sum /mnt/cv-cephfs-restore/* | awk '{print $1}')
ls -la /mnt/cv-cephfs-gw /mnt/cv-cephfs-restore

# （選用：於 poc-restore-ns 啟動驗證 Pod 掛載 uc1-restore-verify-pvc 核對檔案內容與 sha256sum）
kubectl -n poc-restore-ns run uc1-verify-pod --image=alpine:3.20 --restart=Never \
  --overrides='{"spec":{"containers":[{"name":"verify","image":"alpine:3.20","command":["sleep","300"],"volumeMounts":[{"name":"v","mountPath":"/restore-data"}]}],"volumes":[{"name":"v","persistentVolumeClaim":{"claimName":"uc1-restore-verify-pvc"}}]}}'
kubectl -n poc-restore-ns wait --for=condition=Ready pod/uc1-verify-pod --timeout=60s
kubectl -n poc-restore-ns exec uc1-verify-pod -- sh -c 'ls -la /restore-data && sha256sum /restore-data/*'
kubectl -n "${TARGET_NS}" exec deploy/app-cephfs-demo -- ls -la /data
```

### 2.4 驗收 1 通過標準（Acceptance Criteria）

- [ ] **Backup Gateway（K8s Access Node）**（All-in-One 主機）成功透過 `ceph-common`（`mount -t ceph`）掛載目標 CephFS `subvolumePath` 至 `/mnt/cv-cephfs-gw`。
- [ ] Linux File System Agent 成功完成 `/mnt/cv-cephfs-gw` 的 Full Backup 並寫入 `POC-Local-DiskLib`（無掃描權限錯誤）。
- [ ] **保留原 CephFS 檔案未遭覆蓋**，透過 Commvault FS Agent 將備份檔案還原至指定還原目錄 `/mnt/cv-cephfs-restore`（或於 `poc-restore-ns` 掛載驗證 Pod），核對 `sha256sum` 與檔案內容與備份前 100% 一致。

---

## 3. 驗收 2：無狀態 Application + Ceph CSI Snapshot 備份還原

![驗收 2 流程圖：無狀態 Application + Ceph CSI Snapshot 備份還原](assets/stage6_flow_uc2_app_snap.svg)

> **白話一句話（為什麼無狀態或輕量應用也要搭配 CSI Snapshot 與暫時 Worker Pod？）**：
> 即使應用程式本身沒有交易型資料庫鎖定需求（例如靜態網站、檔案伺服器、CI/CD Artifact 儲存），單純備份 YAML 只能救回「空殼容器」，裡面掛載的 `PV` 檔案會消失；而單拍本地 CSI `VolumeSnapshot` 資料仍留在同一座 Ceph 裡。透過 Commvault **Application Group + CSI Snapshot + 暫時 Worker Pod**，就能在備份瞬間把 `Deployment`/`Service`/`ConfigMap`/`PVC` 宣告檔與 `PV` 真實檔案**一起打包外送**到獨立的 `Disk Library`。

### 3.1 步驟一：確認目標應用與 `VolumeSnapshotClass` 就緒

先於客戶 K8s 叢集確認目標應用（此處以專案階段 3 的 [`manifests/05-app-pvc-pod.yaml`](manifests/05-app-pvc-pod.yaml) 所部署之 `app-cephfs-demo` 為範本，客戶環境可對應替換為目標無狀態應用的 Label 與 Namespace）及 `csi-cephfsplugin-snapclass` 皆就緒，並紀錄 `/data` 雜湊基準：

```bash
# [於 K8s 控制端執行] 確認目標無狀態應用與 CSI VolumeSnapshotClass
kubectl -n default get deploy,svc,cm,pvc -l app=app-cephfs-demo
kubectl get volumesnapshotclass csi-cephfsplugin-snapclass -o yaml

# 紀錄備份前 PV 檔案清單與 SHA-256 雜湊基準
kubectl -n default exec deploy/app-cephfs-demo -- sh -c 'ls -la /data && sha256sum /data/*' | tee /tmp/uc2_before.sha256
```

### 3.2 步驟二：於 Command Center 建立 Application Group 並執行備份

1. 進入 Command Center：**Protect > Kubernetes > `customer-dev-k8s` > Application groups > Add application group**。
2. 依下表設定探索規則與計畫（不須設定 `kscripts/` Pre/Post Hook）：

| Command Center 欄位 | 建議 POC 設定值 | 說明 |
| :--- | :--- | :--- |
| **Name** | `AG-UC2-Stateless-App` | 驗收 2 無狀態應用保護群組 |
| **Plan** | `POC-K8s-Plan` | 關聯至 `POC-Local-DiskLib` |
| **Content / Selector** | **Selector / Label**: `app=app-cephfs-demo`（Namespace: `default`） | 自動納入 `Deployment`、`Service`、`ConfigMap` 與綁定的 `PVC` |
| **Volume Snapshot Class** | `rook-ceph.cephfs.csi.ceph.com` → `csi-cephfsplugin-snapclass` | 明確對應 CephFS CSI 快照類別（若無指定則依預設 SnapClass） |
| **Worker Pod Resources** | CPU Limit `500m` / Memory Limit `512Mi`（依節點容量調整） | 防止暫時搬運 Pod 過度消耗 K8s Worker 節點記憶體 |

3. 點擊 **Back up** 執行 **Full** 備份，同時於 K8s 控制端即時監控 Commvault 調度生命週期：

```bash
# [於 K8s 控制端執行] 監控 CSI VolumeSnapshot 與 Commvault 暫時 Worker Pod 建立與自動清除
kubectl -n default get pods,pvc,volumesnapshot,volumesnapshotcontent -w
```

過程中應觀察到：(1) 建立暫時 `VolumeSnapshot`、(2) 衍生暫時 Snapshot Clone `PVC` 與 `cv-*` 暫時 Worker Pod 讀取資料外送、(3) 任務完成後暫時 Worker Pod、Clone `PVC` 與 `VolumeSnapshot` 自動清除無殘留。

### 3.3 步驟三：保留原 Namespace 並執行 Out-of-Place Restore 至 `poc-restore-ns`

待備份 Job 顯示 **Completed** 後，**無須刪除或異動原 `default` Namespace 內的應用與 `PVC`**（確保客戶既有環境零中斷）。請先於目標 K8s 叢集確認還原專用 Namespace `poc-restore-ns` 已建立：

```bash
# [於 K8s 控制端執行] 確認原 default 應用持續運行，並建立還原專用 Namespace poc-restore-ns
kubectl -n default get deploy,svc,cm,pvc -l app=app-cephfs-demo
kubectl create namespace poc-restore-ns --dry-run=client -o yaml | kubectl apply -f -
```

接著於 Command Center 執行 **Out-of-Place Full Application Restore**，將完整應用與 `PVC` 還原至還原專用 Namespace **`poc-restore-ns`**：

1. 進入 **Protect > Kubernetes > `customer-dev-k8s` > `AG-UC2-Stateless-App` > Restore > Applications**。
2. 選取最新備份時間點與 `app-cephfs-demo` 應用物件，依下表設定 **Out-of-place** 還原選項並送出：

| Command Center 欄位 | 建議 POC 設定值 | 說明 |
| :--- | :--- | :--- |
| **Restore type** | **Out-of-place** | 異地／跨 Namespace 還原，絕不覆蓋原生產／開發環境 |
| **Destination cluster** | `customer-dev-k8s` | 目標 K8s 叢集 |
| **Destination namespace** | `poc-restore-ns` | **還原專用 Namespace**，統一承接 POC 驗收還原資源 |
| **StorageClass** | `rook-cephfs`（保留原設定） | 確保新建 PVC 由 CephFS CSI 動態配置新 PV |
| **Overwrite existing** | **不勾選** | 還原至獨立 Namespace `poc-restore-ns` 避免覆寫原資源 |

> [!NOTE]
> **Commvault `11.44` Kubernetes 還原順序觀察提示**：
> 依 Commvault `11.44` 官方機制，還原時系統會先在 `poc-restore-ns` 建立新 `PVC` 並啟動暫時 Worker Pod 把備份資料寫回 `PVC`；此時新部署的 `Deployment` Pod 會暫時帶有 `cv-restore=progress` 的限制標籤而處於 `Pending` 狀態（避免應用在資料未就緒前搶先啟動），待資料寫入與組態就緒後 Commvault 自動移除限制讓 Pod 轉為 `Running`。

還原 Job 完成後，分別驗證 **原 Namespace `default` 未受影響**，以及 **`poc-restore-ns` 內新 Pod 正常啟動且 `/data` 檔案雜湊 100% 一致**：

```bash
# [於 K8s 控制端執行] 1. 確認原 default Namespace 應用與 PVC 維持原狀不受影響
kubectl -n default get deploy,svc,cm,pvc,pods -l app=app-cephfs-demo

# 2. 驗證 poc-restore-ns 內所有還原資源就緒且 PV 資料雜湊一致
kubectl -n poc-restore-ns get deploy,svc,cm,pvc,pods -l app=app-cephfs-demo
kubectl -n poc-restore-ns exec deploy/app-cephfs-demo -- sh -c 'ls -la /data && sha256sum /data/*'
# 對比 /tmp/uc2_before.sha256 確認雜湊 100% 吻合
```

### 3.4 驗收 2 通過標準（Acceptance Criteria）

- [ ] Commvault 成功自動探索 `app-cephfs-demo` 關聯之 `Deployment`、`Service`、`ConfigMap` 與 `PVC`，並於備份期間透過 `csi-cephfsplugin-snapclass` 建立快照、啟動暫時 Worker Pod 將資料外送至 `POC-Local-DiskLib`。
- [ ] 備份結束後，暫時 Worker Pod、暫時 Clone PVC 與暫時 `VolumeSnapshot` **100% 自動清理無殘留**。
- [ ] 透過 **Out-of-Place Restore** 成功將 `Deployment`/`Service`/`ConfigMap`/`PVC` 還原至還原專用 Namespace **`poc-restore-ns`**，確認原 `default` Namespace 不受影響，且 `poc-restore-ns` 內新 `Pod` 正常啟動為 `Running`、`PVC` 為 `Bound`、`/data/*` 檔案 `sha256sum` 與備份前完全一致。

---

## 4. 驗收 3：有狀態 Application（PostgreSQL）備份還原 — 依 Commvault 11.44 官方文件

![驗收 3 流程圖：有狀態 Application（PostgreSQL）備份還原](assets/stage6_flow_uc3_postgres.svg)

> **白話一句話（為什麼資料庫不能只做驗收 2 的快照，一定要加 Pre/Post Hook 或 Sidecar？）**：
> 驗收 2 的直接快照，對正在寫入的 PostgreSQL 來說就像是「在沒按下存檔鍵時直接拔插頭拍照」——雖然磁碟有紀錄，但記憶體（Shared Buffers）裡的交易還沒刷進資料檔，這叫 **崩潰一致性（Crash-Consistent）**，還原時常得靠冗長的 WAL 重演甚至有風險。透過 Commvault `11.44` 的 **Pre/Post Scripts（`kscripts/`）**，在拍快照前先讓 PostgreSQL 執行 `CHECKPOINT;` 與 `pg_backup_start`，拍完後立刻 `pg_backup_stop`，就能取得真正的 **應用一致性（Application-Consistent）** 備份。

### 4.1 Commvault 11.44 官方兩種 PostgreSQL 保護模式對照

依據 Commvault `11.44` 官方文件，Kubernetes 上的 PostgreSQL 有兩種主要保護架構。本 POC 驗收以 **方案 A（CSI Snapshot + Backup Gateway（K8s Access Node） `kscripts/` 成對腳本）** 為主軸進行實測，並於下表一併標明 **方案 B（Application-Aware Sidecar 模式）** 的架構差異以供客戶技術評估：

| 比較項目 | 方案 A：CSI Snapshot + `kscripts/`（本 POC 主驗收） | 方案 B：Application-Aware Sidecar 模式（`11.44` 官方備註） |
| :--- | :--- | :--- |
| **運作機制** | `Backup Gateway（K8s Access Node）` 在快照前後透過 API `exec` 進入既有 PostgreSQL Pod 執行 `prescript` / `postscript` | 在 PostgreSQL Pod 內額外注入 **Commvault 資料庫代理 Sidecar 容器** |
| **儲存與網路需求** | 僅需支援 CSI Snapshot；無須修改業務 Pod YAML | 須修改 Pod 規格以共享 PG Data/WAL PV，並額外配置約 `3 GB` Sidecar 組態 PV，透過單向網路拓撲註冊為獨立 Client |
| **備份方式** | 整顆 PVC 的時間點應用一致性 CSI 快照＋外送 | 支援原生 PostgreSQL File System-based 或 Dump-based（`pg_dump`）及 WAL 日誌細粒度備份 |
| **適用場景** | 不想入侵修改客戶現有業務 Pod 規格、快速納管整個 K8s 叢集 | 需要高度精細的資料庫時間點復原（PITR）或底層儲存**不支援** CSI Snapshot 時 |

### 4.2 步驟一：於 Backup Gateway（K8s Access Node）設定 `kscripts/` 成對腳本（嚴格規範）

依據 Commvault `11.44` 官方文件（*Pre-execution and Post-execution Scripts for Kubernetes Applications*），於 **Backup Gateway（K8s Access Node）**（即同一台 All-in-One Linux 主機）的軟體安裝目錄 `/opt/commvault/Base` 底下建立 `kscripts/<cluster_name>/` 目錄：

1. **目錄名稱必須完全匹配**：`<cluster_name>` 必須與步驟 2.2 在 Command Center 註冊的叢集名稱（如 `customer-dev-k8s`）**大小寫完全一致**。
2. **必須成對存在**：`<namespace>.<app>.prescript` 與 `<namespace>.<app>.postscript` **兩者必須同時存在**；若只放 `prescript` 而沒有 `postscript`，Commvault **不會執行**該腳本（若欲套用至所有 Namespace 內的特定應用名稱，命名改為 `$.<app>.prescript` / `$.<app>.postscript`）。
3. **回傳碼規範**：兩個腳本都必須賦予執行權限（`chmod +x`），且執行成功時必須回傳 **`exit 0`**；**任何非 `0` 的回傳碼都會導致 Commvault 立即中止並判定該次備份失敗**（防止產生假一致性快照）。
4. **PostgreSQL 語法版本差異**：PostgreSQL `15` 及以上版本使用 `pg_backup_start()` / `pg_backup_stop()`；PostgreSQL `14` 及更早版本則為 `pg_start_backup()` / `pg_stop_backup()`。

假設客戶開發環境於 `postgres-poc` Namespace 部署了名為 `pg-demo`（StatefulSet / Deployment）的 PostgreSQL `15+` 實例，於 All-in-One 主機建立成對腳本如下：

```bash
# [於 Commvault All-in-One 主機 / Backup Gateway（K8s Access Node） 執行] 建立 kscripts 目錄與成對腳本
CLUSTER_NAME="customer-dev-k8s"
APP_NS="postgres-poc"
APP_NAME="pg-demo"

sudo mkdir -p "/opt/commvault/Base/kscripts/${CLUSTER_NAME}"

# 1. 建立 prescript：強制 CHECKPOINT 並進入線上備份模式
cat <<'EOF' | sudo tee "/opt/commvault/Base/kscripts/${CLUSTER_NAME}/${APP_NS}.${APP_NAME}.prescript" > /dev/null
#!/bin/sh
set -e

DB_USER="${POSTGRES_USER:-postgres}"
DB_NAME="${POSTGRES_DB:-postgres}"

echo "[Commvault Pre-Script] Running CHECKPOINT and pg_backup_start..."
psql -U "${DB_USER}" -d "${DB_NAME}" -v ON_ERROR_STOP=1 -c "CHECKPOINT;"
psql -U "${DB_USER}" -d "${DB_NAME}" -v ON_ERROR_STOP=1 -c "SELECT pg_backup_start('commvault_k8s_backup', false);"
exit 0
EOF

# 2. 建立 postscript：快照完成後立即結束備份模式
cat <<'EOF' | sudo tee "/opt/commvault/Base/kscripts/${CLUSTER_NAME}/${APP_NS}.${APP_NAME}.postscript" > /dev/null
#!/bin/sh
set -e

DB_USER="${POSTGRES_USER:-postgres}"
DB_NAME="${POSTGRES_DB:-postgres}"

echo "[Commvault Post-Script] Running pg_backup_stop..."
psql -U "${DB_USER}" -d "${DB_NAME}" -v ON_ERROR_STOP=1 -c "SELECT pg_backup_stop();"
exit 0
EOF

# 3. 賦予執行權限並確認檔案成對存在
sudo chmod +x "/opt/commvault/Base/kscripts/${CLUSTER_NAME}/${APP_NS}.${APP_NAME}.prescript" \
              "/opt/commvault/Base/kscripts/${CLUSTER_NAME}/${APP_NS}.${APP_NAME}.postscript"
ls -la "/opt/commvault/Base/kscripts/${CLUSTER_NAME}/"
```

> [!TIP]
> **PostgreSQL 容器環境執行前置檢查**：
> Commvault 預設會使用目標 Pod 內的環境進行執行；若目標映像檔為精簡型 Alpine（無 `bash`），腳本開頭務必使用 **`#!/bin/sh`**。此外，若設定了 `PGPASSWORD` 或內部 trust 驗證，請確保無密碼互動提示，否則 `psql` 會卡住導致逾時失敗。

### 4.3 步驟二：建立 PostgreSQL Application Group 並驗證備份／還原

先於客戶 K8s 的 `postgres-poc` Namespace 寫入一筆具有時間戳記的驗收測試資料（確認資料真實存在於資料表內）：

```bash
# [於 K8s 控制端執行] 在 PostgreSQL 寫入 POC 驗收測試資料
kubectl -n postgres-poc exec -it "${APP_NAME}-0" -- \
  psql -U postgres -d postgres -c "CREATE TABLE IF NOT EXISTS cv_poc_verify (id SERIAL PRIMARY KEY, note TEXT, created_at TIMESTAMPTZ DEFAULT now()); INSERT INTO cv_poc_verify (note) VALUES ('before-commvault-backup');"

kubectl -n postgres-poc exec "${APP_NAME}-0" -- \
  psql -U postgres -d postgres -c "SELECT * FROM cv_poc_verify;"
```

接著於 Command Center 建立專屬 PostgreSQL 保護群組（**Protect > Kubernetes > `customer-dev-k8s` > Application groups > Add application group**）：

| Command Center 欄位 | 建議 POC 設定值 | 說明 |
| :--- | :--- | :--- |
| **Name** | `AG-UC3-Postgres-Consistent` | 驗收 3 有狀態資料庫保護群組 |
| **Plan** | `POC-K8s-Plan` | 寫入本機 `POC-Local-DiskLib` |
| **Content** | **Namespace**: `postgres-poc`（或鎖定 `pg-demo` 應用） | 納入 PostgreSQL StatefulSet / Deployment、Service、Secret 與 PVC |
| **Volume Snapshot Class** | `rook-ceph.cephfs.csi.ceph.com` → `csi-cephfsplugin-snapclass`（或 RBD SnapClass） | 視 PostgreSQL PVC 所用 StorageClass 對應之 SnapClass |
| **Pre/Post Processing** | 自動探索 `Backup Gateway（K8s Access Node）` 上 `kscripts/customer-dev-k8s/postgres-poc.pg-demo.{pre,post}script` | 確認 Job Details 日誌顯示 Pre-script 與 Post-script 皆回傳 `0` |

觸發 **Full Backup** 並等待完成後，驗證 Job Log 確認已成對執行 `prescript`（`CHECKPOINT; pg_backup_start`）與 `postscript`（`pg_backup_stop`）且回傳碼皆為 `0`。接著**保留原 `postgres-poc`（生產／開發）Namespace 不異動、不覆蓋**，並確認還原專用 Namespace `poc-restore-ns` 已建立：

```bash
# [於 K8s 控制端執行] 確認還原專用 Namespace poc-restore-ns 就緒，且原 postgres-poc 持續正常服務
kubectl create namespace poc-restore-ns --dry-run=client -o yaml | kubectl apply -f -
kubectl -n postgres-poc get pods,sts,pvc
```

於 Command Center 進入 **Protect > Kubernetes > `customer-dev-k8s` > `AG-UC3-Postgres-Consistent` > Restore > Applications**，依下表執行 **Out-of-Place Restore** 至還原專用 Namespace **`poc-restore-ns`**：

| Command Center 欄位 | 建議 POC 設定值 | 說明 |
| :--- | :--- | :--- |
| **Restore type** | **Out-of-place** | 異地還原 PostgreSQL StatefulSet + `PGDATA` PVC，不覆蓋原生產／開發 Namespace |
| **Destination cluster** | `customer-dev-k8s` | 目標 K8s 叢集 |
| **Destination namespace** | `poc-restore-ns` | **還原專用 Namespace**（與驗收 1、驗收 2 統一隔離目標） |
| **StorageClass** | 保留原 `PGDATA` PVC 之 `StorageClass` | 確保新 `PGDATA` PVC 正常動態配置並寫回一致性資料 |

待還原任務完成且 `poc-restore-ns` 內的 PostgreSQL Pod 進入 `Running` 後，驗證資料庫日誌**無 crash recovery 異常**、`cv_poc_verify` 測試資料表完整恢復，且原 `postgres-poc` Namespace 未受任何影響：

```bash
# [於 K8s 控制端執行] 1. 驗證 poc-restore-ns 內 PostgreSQL StatefulSet 與 PGDATA PVC 正常啟動
kubectl -n poc-restore-ns get pods,sts,pvc
kubectl -n poc-restore-ns logs "${APP_NAME}-0" --tail=50

# 2. 驗證測試資料表與驗收紀錄完整存在，且無 crash recovery 錯誤
kubectl -n poc-restore-ns exec "${APP_NAME}-0" -- \
  psql -U postgres -d postgres -c "SELECT * FROM cv_poc_verify;"

# 3. 確認原 postgres-poc Namespace 未遭覆蓋或中斷
kubectl -n postgres-poc get pods,pvc
```

> [!NOTE]
> **關於 Commvault 11.44 Application-Aware Sidecar 模式（選用架構評估）**：
> 若客戶後續針對核心生產資料庫有 **WAL 日誌級 PITR（Point-in-Time Recovery）** 需求，或不希望在業務 Pod 內依賴 `kscripts` 腳本，可評估改用 Commvault `11.44` 官方 **PostgreSQL Sidecar 模式**：將 Commvault 資料庫代理容器作為 Sidecar 注入 PostgreSQL Pod 內，透過共享資料卷與專屬 ~3 GB 組態卷進行原生協定備份；惟此模式需調整客戶應用 Helm Chart / Deployment 規格。

### 4.4 驗收 3 通過標準（Acceptance Criteria）

- [ ] `Backup Gateway（K8s Access Node）` `/opt/commvault/Base/kscripts/<cluster_name>/<namespace>.<app>.{prescript,postscript}` 已成對配置並設為可執行。
- [ ] Full Backup Job 成功完成，且 Commvault Job 事件／PostgreSQL 日誌皆證實快照前已執行 `CHECKPOINT; pg_backup_start`、快照後已執行 `pg_backup_stop`，兩者回傳碼皆為 `0`。
- [ ] 透過 **Out-of-Place Restore** 將 PostgreSQL StatefulSet + `PGDATA` PVC 還原至還原專用 Namespace **`poc-restore-ns`**（不覆蓋原 `postgres-poc` Namespace），啟動後確認日誌無 crash recovery 異常，且 `cv_poc_verify` 測試資料表與紀錄 100% 完整。

---

## 5. 驗收 4：透過 Commvault Namespace 備份還原 Ceph Cluster — 借鏡階段 5

![驗收 4 流程圖：透過 Commvault Namespace 備份還原 Ceph Cluster](assets/stage6_flow_uc4_ceph_dr.svg)

> **白話一句話（為什麼 Commvault 備份 `rook-ceph` Namespace 就能做到階段 5 的快速復活？）**：
> 在本專案的 [階段 5（`05_ceph_cluster_recovery.md`）](05_ceph_cluster_recovery.md) 中，我們已實機驗證過：**只要底層 OSD 裸碟（及節點狀態）完好無傷，Rook-Ceph 控制平面失蹤時，並不需要用 `ceph-monstore-tool` 一顆顆去救硬碟**。關鍵在於你手上必須有兩樣東西——**「叢集身分證與密碼（`rook-ceph-mon` Secret）」**、**「MON 節點座位表（`rook-ceph-mon-endpoints` ConfigMap）」**，再加上 `CephCluster` 與 `CephFilesystem` 部署定義。Commvault 的 Namespace 備份正好把階段 5 需要靠人工 `kubectl get` 抄到 `rookceph-lab-juju` 的這批關鍵檔案，全部自動化版本化保存起來！

### 5.1 步驟一：建立 `AG-RookCeph-ControlPlane` 備份 `rook-ceph` Namespace

針對 `rook-ceph` Namespace，**目標是保護 Kubernetes API 物件（CR、Secret、ConfigMap）與叢集級儲存定義**，切勿對 Rook Operator 或 OSD 系統 Pod 執行不必要的 PVC 快照。

1. 先於客戶 K8s 叢集記錄備份前的 `Cluster ID (FSID)` 與 MON 節點對應基準（以本專案基準為例為 `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）：

```bash
# [於 K8s 控制端執行] 記錄災難前 FSID 與關鍵 Secret/ConfigMap 基準
kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='Cluster ID (FSID): {.status.ceph.fsid}{"\n"}'
kubectl -n rook-ceph get cephcluster,cephfilesystem
kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints ceph-csi-config
kubectl -n rook-ceph get secret rook-ceph-mon rook-ceph-admin-keyring rook-csi-cephfs-node
```

2. 進入 Command Center：**Protect > Kubernetes > `customer-dev-k8s` > Application groups > Add application group**，依下表建立專門保護 `rook-ceph` 控制平面的群組並執行 **Full Backup**：

| Command Center 欄位 | 建議 POC 設定值 | 說明與注意事項 |
| :--- | :--- | :--- |
| **Name** | `AG-RookCeph-ControlPlane` | 專責保護 `rook-ceph` Namespace 之控制平面與憑證資產 |
| **Plan** | `POC-K8s-Plan` | 寫入本機 `POC-Local-DiskLib` |
| **Content** | **Namespace**: `rook-ceph`（含 `CustomResources`、`Secrets`、`ConfigMaps`、Deployment YAML） | 確保完整納入 `rook-ceph-mon`、`rook-ceph-mon-endpoints`、`rook-ceph-admin-keyring`、`rook-csi-cephfs-node`、`CephCluster`、`CephFilesystem` |
| **Cluster-scoped resources** | 啟用備份相關 `StorageClass` / `VolumeSnapshotClass` / `CRD` | 確保重災還原時相關 CRD 與 StorageClass 定義齊備 |
| **Volume / PVC Snapshot** | 僅備份 Manifests / Metadata（不觸發系統 Pod 資料卷快照） | Rook OSD 透過裸碟或 hostPath 掛載，僅需保留 API 定義與金鑰 |

### 5.2 步驟二：嚴格遵守階段 5 驗證順序執行還原（防呆關鍵）

> [!CAUTION]
> **借鏡階段 5 實戰踩坑警示（為什麼絕對不能把所有 YAML 同時一股腦套用？）**：
> 在階段 5 實機演練中，我們曾捕捉到一個致命踩坑：如果還原時沒有**先把 `rook-ceph-mon` Secret 與 `rook-ceph-mon-endpoints` ConfigMap 成對還原**，新啟動的 Rook Operator 就不知道 `mon-a`、`mon-b`、`mon-c` 原本分別住在哪一台節點，可能把 `mon-a` 與 `mon-b` 交換派發，導致新建空白 `store.db` 而與存活的 `mon-c` 無法組成 Quorum！因此透過 Commvault 還原 `rook-ceph` Namespace 時，**必須分批、嚴格依序套用**（做法見第 2 步）。

當模擬 `rook-ceph` 控制平面誤刪（務必先確認 `CephCluster` 未設定 `yes-really-destroy-data` 且 `CephFilesystem` 已設 `preserveFilesystemOnDelete: true`，以免刪除時誤觸硬碟抹除）後，依以下 **四步驟順序** 透過 Commvault 還原：

#### 第 1 步：還原或確認 Rook CRDs、Common 與 Operator

先確保叢集層級的 Rook CRDs 與控制器上線（可從 Commvault 備份還原 `rook-ceph` 內的 `ServiceAccount`/`Role`/`Deployment/rook-ceph-operator` 與 `ceph-csi-operator`，或直接套用對應版本 Rook 官方 `crds.yaml`、`common.yaml`、`csi-operator.yaml`、`operator.yaml`），確認 `rook-ceph` Namespace 與 Operator Pod 處於 `Running`（但此時尚未建立 `CephCluster`）。

```bash
# [於 K8s 控制端執行] 確認第 1 步 Rook Operator 與 CSI Operator 就緒，且尚無 CephCluster
kubectl -n rook-ceph get pods
```

#### 第 2 步：成對先還原 Secret 與 ConfigMap（最關鍵！）

於 Commvault Command Center 以 **Application manifests 還原**（[官方說明](https://documentation.commvault.com/11.44/software/restoring_kubernetes_application_manifests.html)）把 `rook-ceph` 的 YAML 匯出到 `Backup Gateway（K8s Access Node）` 本機目錄，再由 K8s 管理員**只先套用以下 Secret 與 ConfigMap**（此時切勿套用 `CephCluster`）。這些物件能否在清單中逐一挑選、是否完整納入備份，**待 POC 實測**：
- **Secret（必選）**：`rook-ceph-mon`（內含原始 `FSID` 與 `mon-secret`）、`rook-ceph-admin-keyring`、`rook-csi-cephfs-node`
- **ConfigMap（必選）**：`rook-ceph-mon-endpoints`（內含 `data` 與原始 `mapping` 節點對應表）、`ceph-csi-config`

> [!TIP]
> **實作細節提醒**：`kubectl apply` 前，請如階段 5 腳本清除 `uid`、`resourceVersion`、`creationTimestamp`、`managedFields` 與 `ownerReferences` 動態欄位。另一種官方方式 **Namespace and cluster level 還原**（[官方說明](https://documentation.commvault.com/11.44/software/restoring_kubernetes_namespace_or_cluster_level_entities_out_of_place.html)）只提供排除規則（Kind／Name／Label 等），未提供「只還原指定物件」，能否分批控制順序未確認，因此本 POC 不以它做第 2～3 步。套用後用以下指令確認 `rook-ceph-mon` 與 `rook-ceph-mon-endpoints` 皆已就位。

```bash
# [於 K8s 控制端執行] 核對第 2 步 Secret 與 ConfigMap 已成對還原完成
kubectl -n rook-ceph get secret rook-ceph-mon rook-ceph-admin-keyring rook-csi-cephfs-node
kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o yaml
```

#### 第 3 步：還原 `CephCluster` 與 `CephFilesystem`（喚起原盤 MON / OSD / MDS）

確認上述 Secret 與 ConfigMap 皆就緒後，再套用第 2 步匯出目錄中的 `CephCluster`（`rook-ceph`）與 `CephFilesystem`（`myfs`）及 `CephFilesystemSubVolumeGroup`（`myfs-csi`）資源。Rook Operator 會讀取剛剛先放好的 `rook-ceph-mon` 與 `rook-ceph-mon-endpoints`，自動將原有的 `mon-a/b/c`、底層未損毀的 OSD 與 `myfs` MDS 接回。

```bash
# [於 K8s 控制端執行] 等待 CephCluster 與 CephFilesystem 恢復 HEALTH_OK / Ready
kubectl -n rook-ceph wait --for=jsonpath='{.status.ceph.health}'=HEALTH_OK cephcluster/rook-ceph --timeout=300s
kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephfilesystem/myfs --timeout=180s
```

#### 第 4 步：比對 `Cluster ID (FSID)` 與業務資料完整性

最後執行驗證指令，核對還原後的 `Cluster ID (FSID)` 是否與備份前（以及階段 3/4/5 基準值 `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）完全一致，並確認 `ceph status` 為 `HEALTH_OK` 及既有的 `PVC` 資料完好無損：

```bash
# [於 K8s 控制端執行] 比對 FSID 一致性、叢集健康度與業務 App 資料
kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='Restored Cluster ID (FSID): {.status.ceph.fsid}{"\n"}'
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data
```

### 5.3 驗收 4 通過標準（Acceptance Criteria）

- [ ] `AG-RookCeph-ControlPlane` 成功備份 `rook-ceph` Namespace 內的 `rook-ceph-mon` Secret、`rook-ceph-mon-endpoints` ConfigMap、`rook-ceph-admin-keyring`、`rook-csi-cephfs-node`、`CephCluster` 與 `CephFilesystem` YAML。
- [ ] 模擬 `rook-ceph` 控制平面移除後，**嚴格依照「CRDs/Operator → Secret + ConfigMap 成對先還原 → `CephCluster` + `CephFilesystem`」順序**透過 Commvault 完成還原，未發生 `mon-a`/`mon-b` 錯位問題。
- [ ] 還原後 `ceph status` 恢復 **`HEALTH_OK`**，且 `Cluster ID (FSID)` 與備份前／階段 3～5 基準完全一致，原有底層 OSD 與 `myfs` 業務資料可正常讀取。

---

## 6. POC 總驗收清單（4 項驗收條件簽核表）

> **簽核說明**：本清單僅包含本次 Commvault `11.44` POC 之 **4 項核心驗收條件**。Commvault 工程師於客戶開發環境或獨立 POC 環境逐項實測後，請附上對應 Job ID、Command Center 截圖、`kubectl` 輸出與 `sha256sum` / SQL 查詢實證進行簽核（目前本實驗室尚未執行 Commvault 實作，以下欄位維持待驗收狀態）。

| 驗收編號 | POC 驗收情境 | 核心技術路徑與關鍵檢查點 | 實測 Job ID / 實證紀錄 | 簽核狀態 |
| :---: | :--- | :--- | :--- | :---: |
| **驗收 1** | **Backup Gateway（K8s Access Node）+ CephFS + File System Agent 檔案備份還原** | All-in-One 主機安裝 `ceph-common`，透過 `mount -t ceph`（`rook-csi-cephfs-node`）直掛 CephFS Subvolume，由 Linux FS Agent 備份至 `Disk Library`；**保留原 CephFS 檔案不覆蓋**，還原至指定還原目錄（或於 `poc-restore-ns` 掛載驗證 Pod）核對 `sha256sum` 與內容一致 | _（待現場執行填寫）_ | [ ] 未驗收 |
| **驗收 2** | **無狀態 Application + Ceph CSI Snapshot 備份還原** | K8s `Application Group` 結合 `csi-cephfsplugin-snapclass` 拍下快照，由暫時 Worker Pod 外送 PV 資料至 `Disk Library` 並自動清理暫時資源；透過 **Out-of-Place Restore** 還原 Deployment/Service/ConfigMap/PVC 至還原專用 Namespace **`poc-restore-ns`**，確認原 Namespace 不受影響且新 Pod 正常啟動、`sha256sum` 一致 | _（待現場執行填寫）_ | [ ] 未驗收 |
| **驗收 3** | **有狀態 Application（PostgreSQL）備份還原** | 依 `11.44` 官方文件於 `Backup Gateway（K8s Access Node）` `kscripts/<cluster_name>/` 成對配置 `{prescript,postscript}`（`CHECKPOINT; pg_backup_start` / `pg_backup_stop`，回傳 `0`），透過 **Out-of-Place Restore** 還原 StatefulSet + `PGDATA` PVC 至還原專用 Namespace **`poc-restore-ns`**（不覆蓋原 Namespace），驗證無 crash recovery 異常且測試資料表完整 | _（待現場執行填寫）_ | [ ] 未驗收 |
| **驗收 4** | **透過 Commvault Namespace 備份還原 Ceph Cluster（借鏡階段 5）** | 備份 `rook-ceph` Namespace 取得 Secret/ConfigMap/YAML，依 **CRDs/Operator → `rook-ceph-mon` + `rook-ceph-mon-endpoints` 成對先還原 → `CephCluster` + `CephFilesystem`** 順序恢復 `HEALTH_OK`，且 `Cluster ID (FSID)` 與階段 5/3/4 一致 | _（待現場執行填寫）_ | [ ] 未驗收 |
