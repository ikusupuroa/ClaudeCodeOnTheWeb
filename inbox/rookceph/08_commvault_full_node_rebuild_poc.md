# 08｜階段 8：Commvault 11.44 POC — K8s 全節點損壞後透過 Namespace 備份與舊硬碟重建 Ceph Cluster

> **文件定位與實作狀態聲明（重要）**：本文件為 **Commvault 11.44 POC 流程設計手冊（尚未於本實驗室實作 Commvault），技術原理與底層操作承接自階段 7（[`07_full_node_rebuild_dr.md`](07_full_node_rebuild_dr.md)）**。本手冊專門交付 **Commvault 工程師** 於對接「客戶 Kubernetes 叢集全節點損壞換新、僅保留底層 OSD 裸碟」之極端災難復原（Disaster Recovery, DR）POC 測試時按表操課；本專案之 LXD 測試環境（`demo-ubuntu`）**未安裝 Commvault 元件**，文中底層 Ceph 救援步驟與驗證數據係依據階段 7 實機驗證基準（`snap-stage5`），Commvault Command Center 操作步驟則依據 Commvault `11.44` 官方文件設計，尚待現場 POC 實機簽核。  
> **依據標準**：Commvault Platform Release `11.44` 官方文件（`documentation.commvault.com`）＋ 階段 6 POC 手冊（[`06_commvault_poc_architecture.md`](06_commvault_poc_architecture.md)）＋ 階段 7 全節點重建實機驗證（[`07_full_node_rebuild_dr.md`](07_full_node_rebuild_dr.md)）  
> **Rook-Ceph 基準參考**：`Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`、`AG-RookCeph-ControlPlane`、`rook-ceph` Namespace、`myfs` CephFS、還原驗證 Namespace `poc-restore-ns`

---

## 架構總覽與學習目標

在 [階段 6（`06_commvault_poc_architecture.md`）](06_commvault_poc_architecture.md) 的「驗收 4」中，我們探討的是**「K8s Node 仍活著、`/var/lib/rook/mon-*` 完好」**（承接階段 5）的快速控制平面還原；然而，當企業遭遇 **整座 Kubernetes 叢集硬體毀損、OS 重灌或全節點虛擬機報銷** 時，新建立的 K8s 節點上 `/var/lib/rook` 是**完全空白**的。

此時，光靠 Commvault 還原 K8s YAML 物件並不足以讓 Ceph Monitor 直接啟動，必須結合 **Commvault Namespace 備份資產** 與 **階段 7 驗證過的底層 Ceph 重建手術**，才能讓新 K8s 叢集無縫接管存活的舊 OSD 裸碟：

| 比較維度 | 階段 6 驗收 4（承接階段 5） | **階段 8 POC（本手冊，承接階段 7）** |
| :--- | :--- | :--- |
| **災難假設** | 僅 `rook-ceph` Namespace 控制平面誤刪；**原 K8s 節點與 `/var/lib/rook` 仍活著** | **K8s 全節點損壞換新，`/var/lib/rook` 完全清空**；僅底層 **6 顆 OSD 裸碟存活** |
| **Commvault `AG-RookCeph-ControlPlane` 核心價值** | 提供 `rook-ceph-mon` Secret、`rook-ceph-mon-endpoints` ConfigMap、`CephCluster`/`CephFilesystem` YAML 即可原盤復活 | 提供 **原 `FSID` 與金鑰（`Secret`）、`ConfigMap`、`CephCluster`/`CephFilesystem` YAML 與原 `PV` `subvolumePath` 清單** |
| **是否遭遇 `epoch 14 vs 38` 落差** | 否（原 `/var/lib/rook/mon-*` 保留最新 `epoch` 與 `FSMap`） | **是**（新節點 `/var/lib/rook` 為空，新 MON 從 `epoch 14` 起跳，但舊 OSD 持有 `epoch 38`） |
| **底層是否需要重建手術** | 否（無需 `ceph-monstore-tool` 與 `cephfs-data-scan`） | **是**（須以 `ceph-objectstore-tool` / `ceph-monstore-tool` 重建 MON `store.db`，並以 `ceph fs new --force` + `cephfs-data-scan` 恢復 `myfs`） |
| **應用端掛載復原方式** | 原 PVC / Pod 直接自動續約恢復 | 依 Commvault 備份出的原 `PV` `subvolumePath` 建立 **`staticVolume: "true"` 靜態 PV**，於 `poc-restore-ns` 掛載讀取舊資料 |

```mermaid
flowchart LR
    subgraph CV["Commvault 11.44 All-in-One 主機"]
        CS["CommServe + Disk Library<br/>(AG-RookCeph-ControlPlane 備份集)"]
        BG["Backup Gateway（K8s Access Node）<br/>匯出 Manifests / 連線新 K8s API"]
    end

    subgraph NEW_K8S["全新重建之 K8s 叢集 (新 kube-system UID / 空 /var/lib/rook)"]
        NS_ROOK["rook-ceph Namespace<br/>1. CRDs/Operator<br/>2. Secret (原 FSID) + ConfigMap<br/>3. CephCluster / CephFilesystem"]
        REBUILD["階段 7 底層重建流程<br/>4. ceph-monstore-tool 重建 MON (epoch 14->38)<br/>5. ceph fs new --force + cephfs-data-scan"]
        NS_APP["poc-restore-ns Namespace<br/>6. staticVolume: true 靜態 PV + rootPath<br/>驗證 App 讀出完整舊資料"]
    end

    DISKS[("6 顆存活之舊 OSD 裸碟<br/>(ceph_bluestore, FSID 21ff1d6f-...)")]

    CS --> BG
    BG -- "步驟 1~3：Staged Restore Manifests" --> NS_ROOK
    NS_ROOK -- "僅恢復 API 定義，/var/lib/rook 為空" --> REBUILD
    DISKS -- "步驟 2：原盤掛回新節點 (嚴禁格式化)" --> REBUILD
    REBUILD -- "步驟 4~5：3 MON + 6 OSD HEALTH_OK + myfs Ready" --> NS_APP
```

### 階段 8 整體架構圖

![階段 8 架構圖](assets/stage8_arch.svg)

> **白話一句話（為什麼有 6 顆舊硬碟還需要 Commvault 的 Namespace 備份？）**：
> 6 顆舊 OSD 裸碟就像是「上鎖且貼滿編號的 6 個貨櫃」，裡面的貨物（資料）全都還在；但當整座 K8s 機房（Node 與 `/var/lib/rook`）燒毀換新時，新蓋好的指揮中心（新 K8s 叢集）手上沒有**貨櫃的原始門鎖密碼與身分證（`rook-ceph-mon` Secret 原 `FSID`）**、沒有**貨櫃配置圖（`CephCluster`/`CephFilesystem` YAML）**，也不知道原本應用對應哪一個子貨櫃編號（**原 `PV` 的 `subvolumePath`**）。Commvault 備份的 `rook-ceph` Namespace 與 PV 清單就是這套「災難復原密碼本與貨櫃清冊」；拿到密碼本後，再透過階段 7 的重組工具把指揮中心的帳本（`store.db` 與 `myfs` 目錄樹）重新建起來，就能原封不動讀出全部資料！

### 學習目標

完成本 POC 流程設計閱讀與現場驗證後，Commvault 與平台工程師將能掌握：
- 明確區分「僅服務損毀（階段 6 驗收 4）」與「K8s 全節點損壞換新、`/var/lib/rook` 清空（階段 8）」在還原流程與底層工具上的差異。
- 在災難發生前，確認 Commvault `AG-RookCeph-ControlPlane` 與相關備份清冊確實涵蓋 `rook-ceph-mon`、`rook-ceph-mon-endpoints`、`CephCluster`、`CephFilesystem` 及原 `PV` YAML（含 `subvolumePath`）。
- 安全將存活的 6 顆 `ceph_bluestore` 舊 OSD 裸碟掛回全新 K8s 節點（嚴禁格式化），並透過 Commvault Command Center 納管新 K8s 叢集。
- 透過 Commvault `Application manifests` 分階段還原 `rook-ceph` Namespace（`CRDs/Operator` → `Secret` + `ConfigMap` → `CephCluster`），並正確判讀 `/var/lib/rook` 為空所造成的 `epoch 14 vs 38` 現象。
- 依階段 7 原理，以 `ceph-objectstore-tool --op update-mon-db` ＋ `ceph-monstore-tool rebuild` 重建 MON `store.db` 達到 `HEALTH_OK`，再透過 `ceph fs new --force` ＋ `cephfs-data-scan` 恢復 `myfs` 目錄樹。
- 利用 Commvault 備份的原 `PV` `subvolumePath` 建立 `staticVolume: "true"` 靜態 `PV`，於 `poc-restore-ns` 啟動驗證 App 讀出完整舊資料，並完成 **Cluster ID（`FSID`）前後比對驗收表**。

---

## 前半段流程：備份清冊確認、節點換新掛碟與 Namespace 還原

> **前半段流程總覽（步驟 1～3）**：確認 Commvault `AG-RookCeph-ControlPlane` 備份資產齊備後，模擬 K8s 全節點毀損換新並原盤掛回 6 顆舊 OSD 裸碟，再透過 Commvault Command Center 分階段還原 `rook-ceph` Namespace，並觀察 `/var/lib/rook` 為空導致的 `epoch 14 vs 38` 現象：
>
> ![階段 8 流程圖（上）：災難模擬、新 K8s 納管與 Commvault Namespace 分階段還原](assets/stage8_flow_disaster_restore_ns.svg)

---

### 步驟 1：確認 Commvault `AG-RookCeph-ControlPlane` 備份清冊

在進行全節點毀損模擬或正式 DR 還原之前，工程師必須先在 Commvault **Command Center** 確認災難前已存在至少一次狀態為 **Completed** 的 `AG-RookCeph-ControlPlane` 備份工作（以及業務應用保護群組之備份，以保留原 `PV` YAML）。

> **白話一句話（為什麼除了 `rook-ceph` 還要確認原 `PV` YAML 清冊？）**：
> `PV`（PersistentVolume）屬於 Kubernetes 的 Cluster-scoped 資源，裡面記錄著每個業務 PVC 在 CephFS 裡真正的實體資料夾路徑（`subvolumePath`，例如 `/volumes/csi/csi-vol-.../...`）。全節點毀損重建時，動態佈建記錄會隨著舊 Etcd 一起消失，如果沒有先從 Commvault 備份找回這串 `subvolumePath`，後面就算把整個 CephFS 救回來，也不知道該把哪一個資料夾掛回給哪一個應用程式！

#### 1.1 於 Command Center 核對備份涵蓋清單

1. 開啟 Commvault **Command Center**，進入 **Protect > Kubernetes**，點選原受保護叢集（例如 `customer-dev-k8s`）下的 **`AG-RookCeph-ControlPlane`** Application Group。
2. 切換至 **Backup history**（或 **Jobs**）確認最近一次 **Full** 備份成功，並點選 **Restore > Application manifests** 預覽該備份時間點內涵蓋的資源清單，確認下表 7 項關鍵物件皆存在：

| 必備資產類別 | 具體物件名稱 / 欄位 | 在全節點重建 DR 中的關鍵用途 | 來源群組 |
| :--- | :--- | :--- | :--- |
| **Ceph 身分證 Secret** | `Secret/rook-ceph-mon` | 內含原 **`fsid`**（基準 `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）與 `mon-secret`；沒還原它會導致新 Rook 產生隨機 FSID 而無法接管舊硬碟 | `AG-RookCeph-ControlPlane` |
| **CephX 憑證 Secret** | `Secret/rook-ceph-admin-keyring`、`Secret/rook-csi-cephfs-node` | 提供管理員權限及核心 `mount -t ceph` 相容之 `keyType: aes` 掛載憑證 | `AG-RookCeph-ControlPlane` |
| **MON 座位表 ConfigMap** | `ConfigMap/rook-ceph-mon-endpoints`、`ConfigMap/ceph-csi-config` | 記錄 `mon-a/b/c` 名稱、節點對應與 CSI `clusterID`/`monitors` 位址 | `AG-RookCeph-ControlPlane` |
| **叢集與檔案系統 CR** | `CephCluster/rook-ceph`、`CephFilesystem/myfs`、`CephFilesystemSubVolumeGroup/myfs-csi` | 定義 3 MON、2 Mgr、雙網路 `provider: host` 與 `myfs` 3 副本架構 | `AG-RookCeph-ControlPlane` |
| **StorageClass 定義** | `StorageClass/rook-cephfs` | Cluster-scoped 資源，供後續靜態 `PV` 綁定對應之 `storageClassName` | `AG-RookCeph-ControlPlane`（Cluster-scoped） |
| **原 `PV` / `PVC` YAML** | `PersistentVolume`（含 `spec.csi.volumeAttributes.subvolumePath`） | **步驟 5 建立靜態 `PV`（`rootPath`）的唯一依據** | 業務應用 Group（或啟用 Cluster-scoped 備份之群組） |
| **舊 K8s 叢集基準紀錄** | `kube-system` Namespace `UID` 與原 `FSID`（如 `d2b1f7fd-...` / `21ff1d6f-...`） | 供步驟 6 執行「新舊 K8s `UID` 不同、Ceph `FSID` 相同」驗收比對 | POC 驗收基準紀錄 |

#### 1.2 將關鍵 Manifests 暫存至 Backup Gateway（K8s Access Node）檢核

依 Commvault `11.44` 官方 **Application manifests** 還原流程，將備份集內的 YAML 匯出至 `Backup Gateway（K8s Access Node）` 的暫存目錄（例如 `/tmp/cv-dr-manifests/`）進行預檢：

1. 於 Command Center 進入 **Protect > Kubernetes > Application groups**，點擊 **`AG-RookCeph-ControlPlane`** 右側 **Action (`...`) > Restore**。
2. 於 *Select restore type* 頁面選擇 **Application manifests**。
3. 勾選 `rook-ceph` Namespace 相關 YAML 及所需的 Cluster-scoped Manifests（含原 `PV` YAML；若原 `PV` 存於業務 Application Group，則同步對業務 Application Group 執行一次 **Application manifests** 匯出）。
4. 依下表設定 **Restore options** 並點擊 **Submit**：

| Command Center 欄位 | 建議 POC 設定值 | 說明 |
| :--- | :--- | :--- |
| **Restore type** | **Application manifests** | 僅匯出純 YAML 檔至 Access Node 本機，避免直接套用造成順序錯亂 |
| **Access node** | `<all-in-one-hostname>` | 選用具備 `kubectl` 連線能力之 `Backup Gateway（K8s Access Node）` |
| **Destination Path** | `/tmp/cv-dr-manifests` | 指定匯出 YAML 之本機安全暫存目錄（建議權限 `700`） |

匯出完成後，於 `Backup Gateway（K8s Access Node）` 執行唯讀檢查，確認原 `FSID`（`rook-ceph-mon` 內 base64 解碼）與原 `PV` 的 `subvolumePath` 皆完整可讀：

```bash
# [於 Backup Gateway（K8s Access Node）執行] 核對 Commvault 匯出的核心 Secret 與 PV subvolumePath
ls -la /tmp/cv-dr-manifests/

# 確認備份出來的 rook-ceph-mon Secret 內含原始 FSID（以本專案基準為 21ff1d6f-709f-466e-82d4-3e4460ebb5b8）
grep -E 'name:|fsid:' /tmp/cv-dr-manifests/*rook-ceph-mon*
# 若為 base64 編碼，可使用以下指令解碼核對：
# python3 -c "import yaml,base64; d=yaml.safe_load(open('/tmp/cv-dr-manifests/rook-ceph-mon.yaml')); print(base64.b64decode(d['data']['fsid']).decode())"

# 確認備份出來的原 PV YAML 內含 subvolumePath 與 fsName
grep -E 'volumeHandle:|subvolumeName:|subvolumePath:|fsName:' /tmp/cv-dr-manifests/*pv*.yaml
```

---

### 步驟 2：模擬 K8s Node 全毀換新並掛回 6 顆存活的舊 OSD 裸碟

本步驟對應 [階段 7 第 3、4 節](07_full_node_rebuild_dr.md#3-步驟-b模擬-k8s-全毀並捕捉juju-vm-找不到-cephfs錯誤) 的基礎設施重建邏輯：舊有 3 台 Kubernetes 節點（連同 Etcd、Kubelet 與系統碟 `/var/lib/rook`）全數損壞退場，改由 3 台**全新安裝 OS 的 K8s 節點（例如 `k8s-dr-1..3`）**組成新 K8s 叢集，並將存活下來的 6 顆舊 OSD 裸碟重新掛載回這 3 台新節點。

> [!CAUTION]
> **紅線警告：掛回舊 OSD 裸碟後嚴禁任何寫入或格式化操作！**
> 掛回 6 顆舊 OSD 裸碟至新 K8s 節點時，**絕對不可執行 `mkfs`、`wipefs`、`dd` 或 `sgdisk --zap-all`**，也不要在未注入原 `rook-ceph-mon` Secret 前就啟動不帶防護的磁碟初始化腳本。僅能使用 `lsblk` 或 `blkid` 進行唯讀驗證！

#### 2.1 新建 K8s 叢集、掛回 6 顆 OSD 裸碟並唯讀驗證簽章

在完成全新 3 節點 Kubernetes 叢集（例如 Canonical K8s `1.35/stable`，並配置好與原環境相通的雙網卡／網路拓撲）建置後，於基礎設施層將 6 顆存活的 `ceph_bluestore` 裸碟依序掛回 3 台新節點（每台 2 顆，例如 `/dev/sdb`、`/dev/sdc`），接著在新節點與控制端執行唯讀檢查與新 `kube-system` UID 紀錄：

```bash
# [於基礎設施控制端 / 新 K8s 控制端執行]
# 1. 確認全新 K8s 叢集 3 節點 Ready，並記錄新叢集的 kube-system UID（必與舊叢集不同）
kubectl get nodes -o wide
kubectl get ns kube-system -o jsonpath='New kube-system UID: {.metadata.uid}{"\n"}'

# 2. 唯讀確認每台新節點上的 /var/lib/rook 為空，且 6 顆舊 OSD 裸碟仍保留 ceph_bluestore 與原 FSID
# （以下以 ssh 或 lxc exec 逐台檢查為例，請依現場節點名稱調整）
for node in k8s-dr-1 k8s-dr-2 k8s-dr-3; do
  echo "=== ${node} ==="
  ssh "${node}" "ls -la /var/lib/rook 2>/dev/null || echo '/var/lib/rook is empty'; lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT /dev/sdb /dev/sdc"
done
```

若要進一步確認裸碟內刻錄的叢集身分證確實為原始 `FSID`（`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`），可在任一新節點以唯讀模式執行 `ceph-volume` 檢查（或 `blkid`）：

```bash
# [於任一新 K8s 節點執行] 使用容器化 ceph-volume 唯讀檢視裸碟中保留的 ceph_fsid（不會寫入磁碟）
sudo ctr -n k8s.io images pull quay.io/ceph/ceph:v20.2.4 || true
sudo docker run --rm --privileged -v /dev:/dev quay.io/ceph/ceph:v20.2.4 \
  ceph-volume raw list /dev/sdb /dev/sdc
```

#### 2.2 建立新叢集憑證並於 Commvault Command Center 納管新 K8s 叢集

由於整個 K8s 控制平面已換新（舊 `ServiceAccount` 與 API Server 憑證皆已隨舊叢集毀滅），必須為新 K8s 叢集建立 Commvault 存取憑證，並在 Command Center 將新叢集註冊為 **Out-of-place 還原目標叢集**（如 `customer-dr-k8s`）：

```bash
# [於新 K8s 控制端執行] 在全新 K8s 叢集建立 Commvault 存取用 ServiceAccount 與永久 Token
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

# 取得新 K8s 叢集的 API Endpoint 與 ServiceAccount Token
kubectl cluster-info
kubectl -n kube-system get secret commvault-backup-sa-token -o jsonpath='{.data.token}' | base64 -d; echo
```

接著於 Commvault **Command Center** 進入 **Protect > Kubernetes > Add cluster**，依下表註冊新建立的 DR Kubernetes 叢集：

| Command Center 欄位 | 建議 POC 設定值 | 說明與注意事項 |
| :--- | :--- | :--- |
| **Cluster name** | `customer-dr-k8s` | 新建災難復原 K8s 叢集名稱（與原 `customer-dev-k8s` 區隔） |
| **Kubernetes API server endpoint** | `https://<new-k8s-api-ip>:6443` | 填入新 K8s 叢集 API Server 位址 |
| **Authentication method** | **Service account** | 使用剛於新叢集建立的 `commvault-backup-sa` |
| **Service account token** | `<貼上新叢集解碼後的 JWT Token>` | 驗證連線正常 |
| **Access node** | `<all-in-one-hostname>` | 沿用同一台 Commvault `Backup Gateway（K8s Access Node）` |
| **Plan** | `POC-K8s-Plan` | 關聯至既有本機 `POC-Local-DiskLib`（若僅作為還原目標亦可沿用） |

---

### 步驟 3：透過 Commvault Command Center 將 `rook-ceph` Namespace 還原至新 K8s 叢集

> [!CAUTION]
> **嚴禁將整個 `rook-ceph` Namespace 一股腦同時還原套用！**
> 無論是階段 5（Node 活著）或本階段（Node 換新），都必須遵守 **「`CRDs / Operator` → `Secret + ConfigMap` 成對先還原 → `CephCluster`」** 的嚴格先後順序。若 `CephCluster` 先於 `rook-ceph-mon` Secret 進入新叢集，Rook Operator 會立刻隨機抽出一組新 `FSID`（如階段 7 反面教材測得的 `e6c8f6bb-...`），導致 `osd-prepare` 跳過全部舊硬碟！

#### 3.1 還原模式選擇：建議採「Application manifests 匯出 + 分階段套用」

在 Commvault `11.44` Command Center 中，若直接執行 **Namespace and cluster level（Out of place）** 整包還原，會將舊叢集的唯讀狀態與所有資源同時送進新 API Server，無法保證 `rook-ceph-mon` Secret 一定早於 `CephCluster` 被 Operator 讀取，且舊的 `rook-ceph-mon-endpoints` 內可能還殘留舊節點 IP。

因此，本 POC **強烈建議使用步驟 1.2 透過 Commvault `Application manifests` 還原至 `Backup Gateway（K8s Access Node）` 本機目錄的 YAML 清單**，進行可控的 **三段式清理與套用**（下表亦附上 Command Center 若採分物件 UI 選擇性還原之對照說明）：

| 還原階段 | Commvault 還原來源（`/tmp/cv-dr-manifests/`） | 目標新 K8s 動作與關鍵處理 |
| :---: | :--- | :--- |
| **第 1 步** | Rook `CRDs`、`common`、`csi-operator`、`operator`（或同版官方 YAML） | 確保 `rook-ceph` Namespace 與 `rook-ceph-operator` Pod 先進入 `Running` |
| **第 2 步** | `Secret/rook-ceph-mon`、`Secret/rook-ceph-admin-keyring`、`Secret/rook-csi-cephfs-node`、`ConfigMap/rook-ceph-mon-endpoints`、`ConfigMap/ceph-csi-config` | **清理 `uid`、`resourceVersion`、`creationTimestamp`、`managedFields`、`ownerReferences` 後先行套用**（此處 `rook-ceph-mon` 注入原 `FSID`） |
| **第 3 步** | `CephCluster/rook-ceph`（暫先**不套用** `CephFilesystem`，待步驟 4 MON 重建後再處理） | 清除 `status` 與動態欄位後套用；Operator 將依原 `FSID` 認出 6 顆舊 OSD 並建立 OSD Deployment |

> [!TIP]
> **關於 `Namespace and cluster level (Out of place)` 的 Command Center 路徑對照**：
> 若工程師欲於 Command Center 介面驗證 **Namespace and cluster level** 還原能力，可於 **Protect > Kubernetes > Application groups > `AG-RookCeph-ControlPlane` > Restore** 選擇 **Namespace and cluster level** → **Type: Out of place** → **Destination cluster: `customer-dr-k8s`** → **Namespaces mapping: `rook-ceph` → `rook-ceph`**；但執行前務必利用勾選過濾功能（Selective Restore）拆分為上述兩次 Job（先還原 Operator + Secret + ConfigMap，確認就緒後再單獨還原 `CephCluster`），切勿單一 Job 全選。

依上述三段式順序，於 `Backup Gateway（K8s Access Node）`（將 `KUBECONFIG` 指向新叢集 `customer-dr-k8s`）執行清洗腳本並分步套用：

```bash
# [於 Backup Gateway（K8s Access Node）執行，KUBECONFIG 指向全新 K8s 叢集]
# 0. 先清理 Commvault 匯出 YAML 中的舊叢集動態中繼欄位（uid / resourceVersion / ownerReferences / status）
python3 - <<'PY'
import glob, os, yaml

src_dir = "/tmp/cv-dr-manifests"
dst_dir = "/tmp/cv-dr-clean"
os.makedirs(dst_dir, exist_ok=True)

drop_meta = ("uid", "resourceVersion", "creationTimestamp", "managedFields", "ownerReferences", "selfLink")

for path in sorted(glob.glob(os.path.join(src_dir, "*.yaml"))):
    with open(path) as f:
        docs = [d for d in yaml.safe_load_all(f) if d]
    cleaned = []
    for d in docs:
        meta = d.get("metadata", {})
        for k in drop_meta:
            meta.pop(k, None)
        if isinstance(meta.get("annotations"), dict):
            meta["annotations"].pop("kubectl.kubernetes.io/last-applied-configuration", None)
        d.pop("status", None)
        cleaned.append(d)
    out_path = os.path.join(dst_dir, os.path.basename(path))
    with open(out_path, "w") as out:
        yaml.safe_dump_all(cleaned, out, sort_keys=False)
print("Cleaned manifests written to", dst_dir)
PY
```

接著嚴格依照第 1 步 → 第 2 步 → 第 3 步套用至新 K8s 叢集（請依現場對應檔名調整；若 Rook Operator 使用對應版本官方部署清單如 `v1.21.1`，亦可直接套用 `crds.yaml`、`common.yaml`、`csi-operator.yaml`、`operator.yaml` 與 `toolbox.yaml`）：

```bash
# 第 1 步：確保 CRDs、Common、CSI Operator 與 Rook Operator 就緒
kubectl apply -f /tmp/cv-dr-clean/crds.yaml
kubectl apply -f /tmp/cv-dr-clean/common.yaml
kubectl apply -f /tmp/cv-dr-clean/csi-operator.yaml
kubectl apply -f /tmp/cv-dr-clean/operator.yaml
kubectl -n rook-ceph wait --for=condition=Ready pod -l app=rook-ceph-operator --timeout=180s

# 第 2 步：成對先注入原 Secret 與 ConfigMap（最關鍵！注入原 FSID 21ff1d6f-...）
kubectl apply -f /tmp/cv-dr-clean/rook-ceph-mon.yaml
kubectl apply -f /tmp/cv-dr-clean/rook-ceph-admin-keyring.yaml
kubectl apply -f /tmp/cv-dr-clean/rook-csi-cephfs-node.yaml
kubectl apply -f /tmp/cv-dr-clean/rook-ceph-mon-endpoints.yaml
kubectl apply -f /tmp/cv-dr-clean/ceph-csi-config.yaml

# 確認原 FSID 已寫入新叢集 rook-ceph-mon Secret
kubectl -n rook-ceph get secret rook-ceph-mon -o jsonpath='Injected FSID: {.data.fsid}' | base64 -d; echo

# 第 3 步：套用 CephCluster 與 Toolbox
kubectl apply -f /tmp/cv-dr-clean/01-cluster.yaml
kubectl apply -f /tmp/cv-dr-clean/toolbox.yaml
kubectl -n rook-ceph rollout status deploy/rook-ceph-tools --timeout=120s
```

#### 3.2 觀察關鍵分水嶺現象：新 Node `/var/lib/rook` 為空造成的 `epoch 14 vs 38`

> **白話一句話（什麼是 `epoch 14 vs 38` 現象？）**：
> 因為這 3 台新 K8s 節點的系統碟 `/var/lib/rook` 是全新的空白磁碟，Rook 在新節點上重新建立出來的 3 個 Monitor（`mon-a/b/c`）手上拿的是一本**「剛開張、第 14 版（`epoch 14`）的空白帳本（`0 pools, 0 pgs`）」**；但掛回來的 6 顆舊 OSD 裸碟裡面記載著災難發生前最後一筆紀錄是**「第 38 版（`epoch 38`）」**。當新 MON 試著跟舊 OSD 對話時，OSD 會要求從第 38 版歷史地圖開始對帳，空白的新 MON 根本沒有第 15～38 版的地圖，導致全體 OSD 卡在啟動連線狀態（`6 osds: 0 up, 6 in`、`6 slow ops`）！

在套用 `CephCluster` 並等待約 1～2 分鐘後，執行以下診斷指令，確認實測確實出現與階段 7 相同的 `epoch` 落差（這證明舊硬碟已被原 `FSID` 成功辨識，只差重建 MON 資料庫）：

```bash
# [於新 K8s 控制端執行] 診斷 MON epoch 與 OSD 狀態
kubectl -n rook-ceph get pods
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd dump | head -n 5
```

預期觀察重點（對照 [階段 7 實機日誌](07_full_node_rebuild_dr.md#4-步驟-efceph-monstore-tool-重建-moncephfs-data-scan-恢復靜態-pv-救回與-snap-stage5)）：
- `ceph osd dump` 顯示 **`epoch 14`**（或較低的初始 epoch）與原 **`fsid 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**。
- `ceph status` 顯示 `mon: 3 daemons`、`0 pools, 0 pgs`、`6 osds: 0 up, 6 in`，並出現類似 `6 slow ops`（MON 等待 `osd_boot(... v38)`）。
- **`rook-ceph-osd-0` ～ `rook-ceph-osd-5` Deployment 已被 Rook Operator 建立**（證明 Commvault 備份還原出的 `rook-ceph-mon` 原 `FSID` 已成功配對這 6 顆舊硬碟！）。

---

## 後半段流程：MON 重建、`myfs` 恢復與 `poc-restore-ns` 靜態 PV 驗證

> **後半段流程總覽（步驟 4～6）**：當新 K8s 節點出現 `epoch 14 vs 38` 落差時，銜接階段 7 的底層重建機制——先從 6 顆存活 OSD 提取歷史地圖重建 MON `store.db` 達到 `HEALTH_OK`，再以 `ceph fs new --force` ＋ `cephfs-data-scan` 恢復 `myfs` 目錄樹，最後結合 Commvault 備份的原 `PV` `subvolumePath` 建立 `staticVolume: "true"` 靜態 `PV`，於 `poc-restore-ns` 讀出舊資料並核對 `FSID` 一致性：
>
> ![階段 8 流程圖（下）：MON store.db 重建、CephFS 掃描與靜態 PV 還原驗證](assets/stage8_flow_deep_rebuild.svg)

---

### 步驟 4：透過 `ceph-objectstore-tool` ＋ `ceph-monstore-tool` 重建 MON `store.db`

依階段 7 已實機驗證通過的標準程序，我們要從這 6 顆完好的離線 OSD 收集歷史 OSDMap（第 1～38 版），重新組裝出一份完整的 MON `store.db`。

#### 4.1 備份現有 `monmap` 與 Auth Keyring，並暫停 Operator 與所有 Ceph Daemon

在存取 OSD 裸碟的 RocksDB 之前，必須先擷取當前新叢集的 `monmap` 與 `ceph auth` 憑證，然後將 Operator 與 Ceph Daemon 全數縮容至 `0` 以釋放磁碟鎖定：

```bash
# [於新 K8s 控制端執行]
# 1. 擷取當前 monmap 與 CephX auth keyring
mkdir -p /tmp/cv-dr-mon-rebuild && chmod 700 /tmp/cv-dr-mon-rebuild
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph mon getmap -o /tmp/monmap.bin
TOOLS_POD=$(kubectl -n rook-ceph get pod -l app=rook-ceph-tools -o jsonpath='{.items[0].metadata.name}')
kubectl -n rook-ceph cp "rook-ceph/${TOOLS_POD}:/tmp/monmap.bin" /tmp/cv-dr-mon-rebuild/dr-monmap.bin
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph auth export > /tmp/cv-dr-mon-rebuild/dr-auth.keyring

# 2. 從目前 mon-a 所在節點取得本機 [mon.] keyring（供後續 rebuild 合併認證使用）
MON_A_NODE=$(kubectl -n rook-ceph get pod -l ceph_daemon_id=a,app=rook-ceph-mon -o jsonpath='{.items[0].spec.nodeName}')
echo "mon-a running on node: ${MON_A_NODE}"
ssh "${MON_A_NODE}" "sudo cat /var/lib/rook/mon-a/data/keyring" > /tmp/cv-dr-mon-rebuild/mon-a.keyring
cat /tmp/cv-dr-mon-rebuild/mon-a.keyring /tmp/cv-dr-mon-rebuild/dr-auth.keyring > /tmp/cv-dr-mon-rebuild/dr-combined.keyring

# 3. 暫時停用 Operator 與全部 Ceph Daemon，釋放 BlueStore 與 RocksDB 鎖定
kubectl -n rook-ceph scale deploy/rook-ceph-operator --replicas=0
kubectl -n rook-ceph scale deploy -l rook_cluster=rook-ceph --replicas=0
kubectl -n rook-ceph wait --for=delete pod -l app=rook-ceph-osd --timeout=90s
kubectl -n rook-ceph wait --for=delete pod -l app=rook-ceph-mon --timeout=90s
```

#### 4.2 跨 3 台新節點蒐集 6 顆 OSD 歷史 OSDMap 並執行 `ceph-monstore-tool rebuild`

接著在 3 台新 K8s 節點（`k8s-dr-1` → `k8s-dr-2` → `k8s-dr-3`，最後回到 `mon-a` 所在節點）使用 `quay.io/ceph/ceph:v20.2.4` 特權容器（掛載 `/var/lib/rook` 與 `/dev`），將同一份累積中的 `/var/lib/rook/mon-recovery` 資料夾依序掃過全部 6 顆 OSD：

```bash
# [在每台新 K8s 節點的特權容器內依序執行的核心步驟]
# （注意：第一台節點掃完後，需將 /var/lib/rook/mon-recovery 打包 scp/tar 傳遞至下一台節點繼續累計）
mkdir -p /etc/ceph /var/lib/ceph/osd /var/lib/rook/mon-recovery
cp /var/lib/rook/rook-ceph/rook-ceph.config /etc/ceph/ceph.conf

for dev in /dev/sdb /dev/sdc; do
  osd_id=$(ceph-volume raw list "$dev" --format json | python3 -c 'import json,sys; d=json.load(sys.stdin); k=list(d.keys())[0]; print(d[k]["osd_id"])')
  ceph-volume raw activate --device "$dev" --no-systemd
  ceph-objectstore-tool --data-path "/var/lib/ceph/osd/ceph-${osd_id}" \
    --no-mon-config --op update-mon-db --mon-store-path /var/lib/rook/mon-recovery
done
```

當 3 台節點共 6 顆 OSD 皆累計完畢，並將 `/var/lib/rook/mon-recovery` 與先前產出的 `dr-monmap.bin`、`dr-combined.keyring` 送回 `mon-a` 所在節點（`${MON_A_NODE}`）後，執行 `ceph-monstore-tool rebuild` 與單節點 `monmap` 注入（假設 `mon-a` 所在節點之 Public IP 為 `<MON_A_IP>`）：

```bash
# [於 mon-a 所在節點的特權容器內執行] 重建完整 store.db 並以 monmaptool 縮減為單節點引導 monmap
ceph-monstore-tool /var/lib/rook/mon-recovery rebuild -- --keyring /var/lib/rook/dr-combined.keyring
cp /var/lib/rook/dr-monmap.bin /tmp/single-monmap
monmaptool --rm b /tmp/single-monmap
monmaptool --rm c /tmp/single-monmap

rm -rf /var/lib/rook/mon-a/data/store.db
cp -a /var/lib/rook/mon-recovery/store.db /var/lib/rook/mon-a/data/store.db
ceph-mon --inject-monmap /tmp/single-monmap --mon-data /var/lib/rook/mon-a/data
chown -R 167:167 /var/lib/rook/mon-a/data
```

#### 4.3 單節點 `mon-a` 引導啟動 6 顆 OSD，再擴回 `3 MON` 達 `HEALTH_OK`

清除其餘兩台節點殘留的舊 `/var/lib/rook/mon-{b,c}`（避免與重建後的 `mon-a` 衝突），先以單 MON（`mon-a`）喚醒叢集、調回 `mgr` 與 `osd-0..5` `replicas=1`（避開 Operator `ceph osd versions` 卡住 `unknown` 的已知細節），最後將 `mon.count` 調回 `3` 恢復高可用：

```bash
# [於新 K8s 控制端執行]
# 1. 移除舊 mon-b/c Deployment 並以單節點 mon-a 引導啟動
kubectl -n rook-ceph delete deploy rook-ceph-mon-b rook-ceph-mon-c --ignore-not-found
kubectl -n rook-ceph patch configmap rook-ceph-mon-endpoints --type=merge -p "{\"data\":{\"data\":\"a=<MON_A_IP>:6789\"}}"
kubectl -n rook-ceph patch cephcluster rook-ceph --type=merge -p '{"spec":{"mon":{"count":1}}}'
kubectl -n rook-ceph scale deploy/rook-ceph-mon-a --replicas=1
kubectl -n rook-ceph rollout status deploy/rook-ceph-mon-a --timeout=60s

# 2. 主動喚起 Operator、mgr-a 與 6 顆 OSD（確保 osd.0..5 全數 up/in）
kubectl -n rook-ceph scale deploy/rook-ceph-operator deploy/rook-ceph-mgr-a \
  deploy/rook-ceph-osd-0 deploy/rook-ceph-osd-1 deploy/rook-ceph-osd-2 \
  deploy/rook-ceph-osd-3 deploy/rook-ceph-osd-4 deploy/rook-ceph-osd-5 --replicas=1

# 3. 確認 6 顆 OSD 全數 up/in 後，將 MON 擴回 3 節點高可用
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
kubectl -n rook-ceph patch cephcluster rook-ceph --type=merge -p '{"spec":{"mon":{"count":3}}}'
kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephcluster/rook-ceph --timeout=240s
kubectl -n rook-ceph wait --for=jsonpath='{.status.ceph.health}'=HEALTH_OK cephcluster/rook-ceph --timeout=180s
```

此時應觀察到 **`3 MON + 6 OSD（6 up, 6 in）`** 恢復為 **`HEALTH_OK`**，且原有儲存池（`3 pools, 65 pgs`, `active+clean`）已全數回歸！

---

### 步驟 5：恢復 `myfs` 目錄樹、建立靜態 `PV` 並於 `poc-restore-ns` 讀出舊資料

#### 5.1 套用 `CephFilesystem` 並透過 `ceph fs new --force` ＋ `cephfs-data-scan` 恢復 `myfs`

由於 `ceph-monstore-tool rebuild` 只重建 OSDMap/PGMap 而不包含 FSMap，因此直接套用 Commvault 備份還原出的 `02-filesystem.yaml`（`CephFilesystem/myfs`）時，Ceph 會因 `myfs-metadata` 與 `myfs-replicated` 儲存池已非空而拒絕掛接。必須搭配 `ceph fs new --force` 與 `cephfs-data-scan` 完整掃描救回檔案目錄樹：

```bash
# [於新 K8s 控制端執行]
# 1. 套用由 Commvault 還原並清理過的 CephFilesystem (myfs) 定義，並以 --force 重新掛接既有儲存池
kubectl apply -f /tmp/cv-dr-clean/02-filesystem.yaml
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph fs new myfs myfs-metadata myfs-replicated --force
kubectl -n rook-ceph annotate cephfilesystem myfs dr-reconcile="$(date +%s)" --overwrite
kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephfilesystem/myfs --timeout=120s

# 2. 執行官方 CephFS 災難掃描還原目錄樹與檔案連結
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph fs fail myfs
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-journal-tool --rank=myfs:0 event recover_dentries summary
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-data-scan scan_extents myfs-replicated
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-data-scan scan_inodes myfs-replicated
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-data-scan scan_links --filesystem myfs
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph fs set myfs joinable true
kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephfilesystem/myfs --timeout=120s
```

> [!NOTE]
> **關於 `/lost+found` 檔案歸位與 `subvolumePath` 核對**：
> 若原本檔案的父目錄 dentry 在災難中部分遺失，`cephfs-data-scan` 會將檔案依 Inode 編號掃回 `myfs` 根目錄下的 `/lost+found`（階段 7 實測即觀察到檔案歸入 `/lost+found/10000000005` 等路徑）。此時可從 `Backup Gateway（K8s Access Node）` 暫時以 `mount -t ceph "${CSI_USER}@${FSID}.myfs=/"` 掛載 `myfs` 根目錄，檢查目標 `SUBVOL_PATH`（取自 Commvault 備份的原 `PV` YAML）是否已直接完整存有原檔；若原檔落在 `/lost+found/` 下，則將對應檔案複製歸位回 `${SUBVOL_PATH}`。

```bash
# [於 Backup Gateway（K8s Access Node）執行] 掛載 myfs 根目錄確認資料位置（並於必要時從 /lost+found 歸位）
FSID=$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.ceph.fsid}')
MON_ADDRS=$(kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath='{.data.data}' | sed 's/[a-zA-Z0-9_-]*=//g; s/,/\//g')
CSI_USER=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userID}' | base64 -d)
CSI_KEY=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userKey}' | base64 -d)
SUBVOL_PATH=$(grep 'subvolumePath:' /tmp/cv-dr-manifests/*pv*.yaml | awk '{print $2}' | head -n 1)

printf '%s' "${CSI_KEY}" | sudo tee /etc/ceph/cv-dr-csi.secret >/dev/null
sudo chmod 600 /etc/ceph/cv-dr-csi.secret
sudo mkdir -p /mnt/cv-dr-check
sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=/" /mnt/cv-dr-check -o "mon_addr=${MON_ADDRS},secretfile=/etc/ceph/cv-dr-csi.secret"

ls -la "/mnt/cv-dr-check${SUBVOL_PATH}" /mnt/cv-dr-check/lost+found/ || true
# （若原檔被掃入 /lost+found/<inode>，依內容辨識後複製歸位至 "${SUBVOL_PATH}"）
sudo umount /mnt/cv-dr-check && sudo rmdir /mnt/cv-dr-check
```

#### 5.2 利用 Commvault 備份的原 `PV` `subvolumePath` 建立靜態 `PV`（`staticVolume: "true"`）

> [!IMPORTANT]
> **實戰避坑關鍵（承接階段 7 驗證結果：`staticVolume: "true"` + `rootPath`）**：
> 切勿直接把 Commvault 備份出來的原動態 `PV` YAML 拿來 `kubectl apply`！原因在於舊動態 `volumeHandle` 會觸發 Ceph-CSI `ControllerPublishVolume` 去查詢重建前遺失的動態 Subvolume OMAP/xattr，導致 **`rados: ret=-61, No data available: "error in getxattr"`** 而使 Pod 卡在 `ContainerCreating`。必須抽取出原 `PV` YAML 裡的 **`subvolumePath`**，改以 Ceph-CSI 官方靜態掛載規格（`staticVolume: "true"` ＋ `rootPath: <原 subvolumePath>`）建立靜態 `PV`！

從 Commvault 備份的原 `PV` YAML 與 `StorageClass` 建立靜態 `PV`（以 `pv-cephfs-poc-dr` 為例），並套用至新叢集：

```bash
# [於 Backup Gateway（K8s Access Node）執行] 套用 StorageClass 並從 Commvault 備份 PV 轉換產出靜態 PV
kubectl apply -f /tmp/cv-dr-clean/03-storageclass-cephfs.yaml

python3 - <<'PY'
import glob, yaml

pv_files = sorted(glob.glob("/tmp/cv-dr-manifests/*pv*.yaml"))
assert pv_files, "找不到 Commvault 匯出的原 PV YAML"
with open(pv_files[0]) as f:
    pv = yaml.safe_load(f)

subvol_path = pv["spec"]["csi"]["volumeAttributes"]["subvolumePath"]
pv["metadata"] = {"name": "pv-cephfs-poc-dr"}
pv.pop("status", None)
pv["spec"].pop("claimRef", None)
pv["spec"]["persistentVolumeReclaimPolicy"] = "Retain"
pv["spec"]["csi"].pop("controllerExpandSecretRef", None)
pv["spec"]["csi"].pop("controllerPublishSecretRef", None)
pv["spec"]["csi"]["volumeHandle"] = "pv-cephfs-poc-dr-static"
pv["spec"]["csi"]["volumeAttributes"] = {
    "clusterID": "rook-ceph",
    "fsName": "myfs",
    "staticVolume": "true",
    "rootPath": subvol_path,
}

with open("/tmp/cv-dr-clean/pv-cephfs-poc-dr.yaml", "w") as out:
    yaml.safe_dump(pv, out, sort_keys=False)
print("Generated static PV with rootPath:", subvol_path)
PY

kubectl apply -f /tmp/cv-dr-clean/pv-cephfs-poc-dr.yaml
kubectl get pv pv-cephfs-poc-dr
```

#### 5.3 於還原專用 Namespace（`poc-restore-ns`）建立驗證 App 並讀出完整舊資料

為了不污染新叢集 `default` Namespace 並明確區隔 POC 驗證範圍，於獨立的還原專用 Namespace **`poc-restore-ns`** 建立綁定 `pv-cephfs-poc-dr` 的 `PVC` 與驗證 Pod（或可透過 Commvault Command Center **Full application > Out of place** 將業務 App 的 Deployment/Service 清單還原至 `poc-restore-ns`，並將其 `PVC` `volumeName` 指向 `pv-cephfs-poc-dr`）：

```bash
# [於新 K8s 控制端執行] 建立 poc-restore-ns、靜態 PVC 與驗證 App 讀出完整舊資料
kubectl create namespace poc-restore-ns --dry-run=client -o yaml | kubectl apply -f -

cat <<'EOF' | kubectl apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: pvc-cephfs-poc-dr
  namespace: poc-restore-ns
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: rook-cephfs
  volumeName: pv-cephfs-poc-dr
  resources:
    requests:
      storage: 1Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app-cephfs-poc-verify
  namespace: poc-restore-ns
spec:
  replicas: 1
  selector:
    matchLabels:
      app: app-cephfs-poc-verify
  template:
    metadata:
      labels:
        app: app-cephfs-poc-verify
    spec:
      containers:
        - name: verify
          image: python:3.12-alpine
          command: ["sh", "-c", "sleep 3600"]
          volumeMounts:
            - name: cephfs-data
              mountPath: /data
      volumes:
        - name: cephfs-data
          persistentVolumeClaim:
            claimName: pvc-cephfs-poc-dr
EOF

kubectl -n poc-restore-ns wait --for=condition=Available deploy/app-cephfs-poc-verify --timeout=120s
kubectl -n poc-restore-ns get pvc,pods
kubectl -n poc-restore-ns exec deploy/app-cephfs-poc-verify -- ls -la /data
kubectl -n poc-restore-ns exec deploy/app-cephfs-poc-verify -- sha256sum /data/*
```

若業務應用原資料完整出現在 `/data` 且 `sha256sum` 與災難前紀錄（或階段 3/4 測試檔）完全相符，即證明資料平面已 100% 救回！

---

### 步驟 6：Cluster ID（`FSID`：`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）前後比對驗收表

最後執行識別碼比對指令，將**舊 K8s 叢集**、**階段 7 實機 DR 基準**與**本階段（階段 8 Commvault POC）還原後新 K8s 叢集**的 `kube-system` UID 與 Ceph `Cluster ID (FSID)` 逐字核對，證實 **Kubernetes 控制平面已徹底換新，但底層 Ceph Cluster ID 與所有資料完全沿用**：

```bash
# [於新 K8s 控制端執行] 擷取新叢集 UID 與還原後之 Ceph Cluster ID (FSID)
kubectl get ns kube-system -o jsonpath='Restored K8s kube-system UID: {.metadata.uid}{"\n"}'
kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='Restored Ceph Cluster ID (FSID): {.status.ceph.fsid}{"\n"}'
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
```

| 比對項目與所屬階段 | Kubernetes `kube-system` UID | Ceph Cluster ID（`FSID`） | 驗證狀態與結論 |
| :--- | :--- | :--- | :--- |
| **階段 2／3／4 原叢集基準**（`k8s-1..3`） | `d2b1f7fd-6830-48fb-8680-81b8b620451f`（舊 K8s 叢集） | `21ff1d6f-709f-466e-82d4-3e4460ebb5b8` | 已實機驗證：創始叢集身分證（存入 `rook-ceph-mon` Secret） |
| **階段 7 實機 DR 基準**（`k8s-dr-1..3`） | `f3540444-a0f1-492c-819d-119d52ddbefa`（全新 K8s 叢集） | `21ff1d6f-709f-466e-82d4-3e4460ebb5b8` | 已實機驗證：K8s 換新，底層 Ceph `FSID` 與 3 份資料完全沿用 |
| **階段 8 Commvault POC 還原後**（`customer-dr-k8s`） | _（待現場實測填入：應 ≠ 原叢集 `kube-system` UID）_ | _（待現場實測填入：須 100% 等於原備份 `FSID`；基準範例為 `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）_ | **待現場 POC 驗證**：新 K8s 叢集透過 Commvault Namespace 備份＋階段 7 重建機制接回原 Ceph Cluster ID 與全部舊資料 |

---

## 階段 8 POC 驗收清單（Commvault 工程師逐項簽核表）

> **簽核聲明（依 `AGENTS.md` 第 8 節規範）**：本階段屬 **Commvault `11.44` POC 流程設計手冊（尚未於本實驗室實作 Commvault）**，以下全數檢查項目前維持 **未驗收** 狀態。請 Commvault 工程師於客戶 POC 環境逐項實測通過後，填入真實 Job ID、Command Center 截圖、`kubectl` / `ceph status` 終端輸出與前後 `FSID` / `sha256sum` 實證後再行簽核。

### 逐項功能檢核表（Checklist）

- [ ] **步驟 1**：已在 Command Center 確認 `AG-RookCeph-ControlPlane` 具備成功之 Full Backup，並透過 **Application manifests** 匯出核對 `rook-ceph-mon`、`rook-ceph-admin-keyring`、`rook-csi-cephfs-node`、`rook-ceph-mon-endpoints`、`CephCluster`、`CephFilesystem`、`StorageClass` 及含 `subvolumePath` 之原 `PV` YAML 清單。
- [ ] **步驟 2**：已於全新 K8s 節點確認 `/var/lib/rook` 為空、記錄新 `kube-system` UID，以唯讀 `lsblk` / `ceph-volume raw list` 確認 6 顆存活 OSD 裸碟仍保有 `ceph_bluestore` 與原 `FSID`（零格式化），並於 Command Center 完成新 K8s 叢集（`customer-dr-k8s`）納管。
- [ ] **步驟 3**：已依嚴格順序（`CRDs/Operator` → `Secret + ConfigMap` → `CephCluster`）將 Commvault 備份資產還原至新叢集，並確認新節點因 `/var/lib/rook` 為空而呈現 `epoch 14 vs 38` 現象且原 `FSID` 成功配對 6 顆舊 OSD。
- [ ] **步驟 4**：已依階段 7 原理透過 `ceph-objectstore-tool --op update-mon-db` ＋ `ceph-monstore-tool rebuild` 重建 MON `store.db`，經單節點 `mon-a` 引導並擴回 `3 MON + 6 OSD` 達 `HEALTH_OK`（`6 up, 6 in`、`active+clean`）。
- [ ] **步驟 5**：已透過 `ceph fs new --force` ＋ `cephfs-data-scan` 恢復 `myfs` 目錄樹，利用 Commvault 備份出的原 `PV` `subvolumePath` 建立 `staticVolume: "true"` 靜態 `PV`，於 `poc-restore-ns` 啟動驗證 App 轉為 `Running` 並讀回完整舊資料（`sha256sum` 一致）。
- [ ] **步驟 6**：已完成 **Cluster ID（`FSID`）前後比對驗收表**，實證新舊 K8s 叢集 `kube-system` UID 不同，但還原後 Ceph `Cluster ID (FSID)` 與災難前備份基準 100% 吻合。

### POC 現場簽核總表

| 驗收步驟 | 驗收項目 | 關鍵實證依據（須附真實輸出／截圖） | 實測 Job ID / 紀錄 | 簽核狀態 |
| :---: | :--- | :--- | :--- | :---: |
| **步驟 1** | **Commvault `AG-RookCeph-ControlPlane` 清冊確認** | Backup Job ID、匯出清冊含原 `FSID` 與原 `PV` `subvolumePath` | _（待現場執行填寫）_ | [ ] 未驗收 |
| **步驟 2** | **K8s 全節點換新、裸碟掛回與新叢集納管** | 新叢集 `kube-system` UID、唯讀 `ceph_bluestore` 輸出、Command Center 連線成功 | _（待現場執行填寫）_ | [ ] 未驗收 |
| **步驟 3** | **Namespace 分階段還原與 `epoch 14 vs 38` 確認** | Restore Job ID、`Secret` 原 `FSID`、`ceph osd dump` / `ceph status` 現象截圖 | _（待現場執行填寫）_ | [ ] 未驗收 |
| **步驟 4** | **MON `store.db` 重建與叢集 `HEALTH_OK`** | `update-mon-db` / `rebuild` 紀錄、`ceph status` 顯示 `3 MON + 6 OSD` `HEALTH_OK` | _（待現場執行填寫）_ | [ ] 未驗收 |
| **步驟 5** | **`myfs` 恢復與 `poc-restore-ns` 靜態 PV 讀回舊資料** | `cephfs-data-scan` 紀錄、靜態 PV `rootPath` YAML、`poc-restore-ns` Pod `ls -la /data` & `sha256sum` | _（待現場執行填寫）_ | [ ] 未驗收 |
| **步驟 6** | **Cluster ID（`FSID`）前後比對驗收** | 舊/新 `kube-system` UID 對照與還原前後 `FSID` 100% 吻合證據 | _（待現場執行填寫）_ | [ ] 未驗收 |
