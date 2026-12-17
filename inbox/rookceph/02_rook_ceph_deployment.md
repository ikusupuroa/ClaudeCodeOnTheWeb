# 階段 2：Rook-Ceph 分步部署與核心元件深度解析

> **環境銜接與驗證狀態聲明**：
> - **前置條件**：已完成 [階段 1](01_lxd_canonical_k8s.md)，4 台 VM 處於 `snap-stage1` 就緒狀態，且 `rookceph-lab-juju` 終端已設定 `export KUBECONFIG="${HOME}/.kube/rookceph-lab.yaml"`。
> - **驗證狀態**：本指南所有指令與 [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml)、[`manifests/02-filesystem.yaml`](manifests/02-filesystem.yaml) **已於 2026-12-16 在實機環境完成端到端驗證，並建立 `snap-stage2` 檢查點**（實測輸出詳見文末「實機驗證日誌（Stage 2）」）。
> - **創始叢集基準身分（Cluster ID / `FSID`）**：**`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**（對應 Dashboard Overview 的 `Cluster ID` 與 `rook-ceph-mon` Secret 的 `fsid`，作為後續階段 3、4、5、7 跨階段驗收之唯一基準身分證）。
> - **專屬資源前綴**：`rookceph-lab-`（依 [`AGENTS.md`](../AGENTS.md) 第 8 節規範）。

---

## 架構總覽與學習目標

本階段將在階段 1 建置的三節點 Canonical Kubernetes 1.35 叢集上，從 `btrfs-pool` 額外切出 6 顆 `6GB` 獨立裸碟（Block Volume，共 `36GB`）掛載至 3 台 K8s VM，接著按照官方標準順序分步部署 Rook-Ceph，並透過 [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml) 啟用 `provider: host` 雙網路分離（`lxdbr0` 承載 Mon/Client/CephFS、`rookceph-lab-cn` 承載 OSD 資料複寫），最後全面檢視管理介面、實體磁碟／OSD 拓撲、雙網卡流量分離，以及 Kubernetes 內的 `ConfigMap` 與 `Secret`。

```mermaid
flowchart TB
    subgraph LXDHost["LXD Host (btrfs-pool + Dual Network)"]
        Vol1["rookceph-lab-osd-1a / 1b (2 x 6GB)"]
        Vol2["rookceph-lab-osd-2a / 2b (2 x 6GB)"]
        Vol3["rookceph-lab-osd-3a / 3b (2 x 6GB)"]
        PubNet["lxdbr0 (10.28.93.0/24: public_network)"]
        CluNet["rookceph-lab-cn (10.99.0.0/24: cluster_network)"]
    end

    subgraph K8sNodes["Canonical K8s 1.35 節點群"]
        N1["rookceph-lab-k8s-1 (/dev/sdb, /dev/sdc)"]
        N2["rookceph-lab-k8s-2 (/dev/sdb, /dev/sdc)"]
        N3["rookceph-lab-k8s-3 (/dev/sdb, /dev/sdc)"]
    end

    subgraph RookNS["Namespace: rook-ceph (provider: host)"]
        OP["Rook Operator + Ceph-CSI Operator"]
        MON["3 x Ceph Mon (10.28.93.x)"]
        MGR["Ceph Mgr + Dashboard (:8443)"]
        OSD["6 x Ceph OSD (public: 10.28.93.x / cluster: 10.99.0.x)"]
        MDS["Ceph MDS (CephFilesystem: myfs)"]
        TOOL["rook-ceph-tools (Toolbox)"]
        SEC["Secrets & ConfigMaps (Keyrings / Endpoints / CSI)"]
    end

    Vol1 --> N1
    Vol2 --> N2
    Vol3 --> N3
    PubNet ---|"Mon / Client / CSI"| MON & OSD & MDS
    CluNet ---|"OSD Replication / Recovery"| OSD
    N1 & N2 & N3 --- OSD
    OP --> MON & MGR & OSD & MDS
    TOOL -.->|"ceph status / ceph config dump"| MON
    SEC -.->|"CephX 金鑰與連線資訊"| OP & MDS & OSD
```

### 拓撲架構圖（階段 2）

![階段 2 架構圖：Rook-Ceph 部署、6 顆 6GB 裸碟與雙網路流量分離](assets/stage2_arch.svg)

### 部署流程圖（階段 2）

![階段 2 部署流程圖：從 6 顆裸碟掛載到 HEALTH_OK 與 snap-stage2](assets/stage2_flow_deploy.svg)

### 學習目標
1. **掌握 LXD Block Volume 裸碟掛載**：理解為何 Ceph OSD 需要未格式化的獨立塊裝置（Block Device），並於 `btrfs-pool` 建立與掛載 6 顆 `6GB` 磁碟。
2. **理解 Rook-Ceph 分步部署邏輯**：清楚區分 `crds.yaml` → `common.yaml` → `csi-operator.yaml` → `operator.yaml` → `cluster.yaml` → `CephFilesystem` → `toolbox` → `Dashboard` 每一步的職責與依賴順序。
3. **驗證雙網卡流量分離與 OSD 拓撲**：交叉對照 LXD 儲存卷、VM `lsblk`、`ip addr`、Ceph `ceph config dump`（`public_network` vs `cluster_network`）與 `ceph osd tree` 的對應關係。
4. **看懂 K8s 內的 ConfigMap 與 Secret**：學會檢視並解讀 Rook 自動產生的關鍵設定與金鑰資源（如 `rook-ceph-mon-endpoints`、`rook-ceph-csi-config`、`rook-ceph-mon`、`rook-ceph-admin-keyring` 等）。
5. **建立階段 2 檢查點**：學會同步對 VM Root Disk 與獨立 OSD Block Volume 建立一致性快照（`snap-stage2`）。

---

## 核心概念白話說明

> **白話一句話（什麼是 Rook 與 Ceph 的關係？）**：
> **Ceph** 是一位功能強大但設定繁瑣的分散式儲存大廚（負責把多台伺服器的硬碟聚合成統一儲存池、做三副本抄寫與自我修復）；**Rook** 則是駐紮在 Kubernetes 裡的「全自動餐廳經理（Operator）」，負責替大廚準備廚房（RBAC/Pod）、遞送食材（裸碟）、發放鑰匙（Secret），並隨時盯著大廚有沒有生病。

> **白話一句話（為什麼要分那麼多 YAML 檔部署，不能全部塞在一個檔案嗎？）**：
> 因為 Kubernetes 必須先「認得新名詞」（`crds.yaml`）、再「劃定權限邊界」（`common.yaml`）、啟動「外掛驅動管家」（`csi-operator.yaml`）與「核心經理」（`operator.yaml`），最後當我們遞交「我要一個 3 副本 Ceph 叢集」的願望單（`cluster.yaml`）時，經理才聽得懂並立刻動工。

---

## 1. 建立並掛載 6 顆 `6GB` 獨立裸碟（共 `36GB`）

Rook-Ceph 的 OSD（Object Storage Daemon）預設採用 BlueStore 引擎，**直接接管整顆未經格式化、無任何分區的裸碟（Raw Block Device）**。因此我們不能把 OSD 建在 VM 的 Root Disk 檔案系統上，而是要在 `btrfs-pool` 建立 6 顆 `--type=block`、`size=6GiB` 的獨立儲存卷。

在 LXD 宿主機上建立 6 顆專用塊裝置儲存卷（依序對應第 1～3 台 K8s VM 的 a、b 兩顆磁碟）：

```bash
for node in 1 2 3; do
  for slot in a b; do
    lxc storage volume create btrfs-pool "rookceph-lab-osd-${node}${slot}" \
      --type=block \
      size=6GiB
  done
done
```

驗證 `btrfs-pool` 內已成功建立這 6 顆 `6GiB` 區塊儲存卷。

```bash
lxc storage volume list btrfs-pool | grep rookceph-lab-osd
```

接著透過 `lxc config device add` 將每組 2 顆裸碟熱插拔（Hot-plug）掛載到對應的 `rookceph-lab-k8s-1..3` 虛擬機上。

```bash
for node in 1 2 3; do
  lxc config device add "rookceph-lab-k8s-${node}" osd-a disk \
    pool=btrfs-pool source="rookceph-lab-osd-${node}a"
  lxc config device add "rookceph-lab-k8s-${node}" osd-b disk \
    pool=btrfs-pool source="rookceph-lab-osd-${node}b"
done
```

> **提示**：LXD VM 支援熱插拔附加虛擬磁碟（通常會依序出現為 `/dev/sdb` 與 `/dev/sdc`，或依 KVM virtio-scsi 分配為 `/dev/sd*`）。

在掛載完成後，依序進入 3 台 VM 檢查 `lsblk`，確認每台節點皆已出現兩顆大小為 `6G`、且 `FSTYPE` 與 `MOUNTPOINT` 皆為空的乾淨裸碟（這是 Rook 自動偵測並納管 OSD 的關鍵前提）。

```bash
for node in 1 2 3; do
  echo "=== rookceph-lab-k8s-${node} ==="
  lxc exec "rookceph-lab-k8s-${node}" -- lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT
done
```

---

## 2. 下載 Rook 官方 Manifests（`v1.21.1`）

> **操作主機切換提醒**：第 1 節的 LXD 儲存卷與掛載指令是在 **LXD 宿主機（`vincent@demo-ubuntu`）** 執行；自本節（第 2 節）起至第 4 節的 `git clone` 與 `kubectl` 操作，預設皆於 **Juju 主控台（`ubuntu@rookceph-lab-juju`）** 執行。

為確保 CRDs、CSI Operator、Rook Operator 與範例設定版本完全一致，我們依照 Rook 官方 Quickstart 文件下載 `v1.21.1` 釋出分支下的 `deploy/examples` 目錄至 `rookceph-lab-juju` 工作目錄。

```bash
mkdir -p ~/rookceph-lab-manifests
cd ~/rookceph-lab-manifests
git clone --single-branch --branch v1.21.1 https://github.com/rook/rook.git
cd rook/deploy/examples
```

> **環境變數確認**：接下來的 `kubectl` 指令皆會使用階段 1 匯出的 `kubeconfig`。若您開啟了新的終端機視窗，請先執行 `export KUBECONFIG="${HOME}/.kube/rookceph-lab.yaml"`。

---

## 3. 一步一步部署 Rook-Ceph（含每步原因解析）

### 第 1 步：`crds.yaml` — 註冊 Ceph 自訂資源定義（CRDs）

- **為什麼要先執行這一步？**
  Kubernetes 原生只認識 Pod、Service、Deployment 等內建資源，並不認識 `CephCluster`、`CephFilesystem` 或 `CephBlockPool`。`crds.yaml` 會向 Kubernetes API Server 註冊所有 Rook-Ceph 相關的 CustomResourceDefinitions（CRDs），沒有先註冊好 schema（結構描述），後續提交的所有 Ceph YAML 都會遭到 API Server 拒絕。

```bash
kubectl create -f crds.yaml
```

確認相關 CRD 已寫入叢集（應可看到 `cephclusters.ceph.rook.io`、`cephfilesystems.ceph.rook.io` 等）。

```bash
kubectl get crd | grep ceph.rook.io
```

---

### 第 2 步：`common.yaml` — 建立 Namespace 與 RBAC 權限基礎

- **為什麼需要這一步？**
  Rook Operator 需要橫跨整個叢集讀取節點上的磁碟資訊、建立 Pod、管理 Secret 與調度 CSI Driver。`common.yaml` 會建立 `rook-ceph` 命名空間（Namespace），以及對應的 ServiceAccount、ClusterRole、Role 與 RoleBinding，為接下來的 Operator 畫好安全授權邊界（RBAC，基於角色的存取控制）。

```bash
kubectl create -f common.yaml
```

確認 `rook-ceph` Namespace 與核心 ServiceAccount 已建立。

```bash
kubectl get ns rook-ceph
kubectl -n rook-ceph get sa
```

---

### 第 3 步：`csi-operator.yaml` — 部署獨立的 Ceph-CSI Operator

- **為什麼現代版 Rook 要獨立部署 `csi-operator.yaml`？**
  早期版本的 Rook 是由 Rook Operator 自己手動生成 `csi-rbdplugin` 與 `csi-cephfsplugin` 等 Pod；在最新的 Rook 架構中，官方已將 CSI 生命週期交由專門的 **Ceph-CSI Operator** 接管。`csi-operator.yaml` 會安裝 Ceph-CSI 的專屬 CRD、RBAC 與 `ceph-csi-controller-manager`，負責在叢集內統一管理 RBD 與 CephFS CSI Driver 的版本、配置與安全輪替。

```bash
kubectl create -f csi-operator.yaml
```

驗證 `rook-ceph` 命名空間下的 CSI Operator Pod 已正常啟動（`v1.21.1` 版標籤為 `control-plane=ceph-csi-op-controller-manager`）。

```bash
kubectl -n rook-ceph get pods -l control-plane=ceph-csi-op-controller-manager
```

---

### 第 4 步：`operator.yaml` — 部署 Rook Ceph Operator 核心大腦

- **為什麼要在 `cluster.yaml` 之前先等待 `operator.yaml` 就緒？**
  `operator.yaml` 會部署核心控制器 `rook-ceph-operator`（以及預設設定 `rook-ceph-operator-config` ConfigMap）。它就像駐場經理，會持續監聽 Kubernetes API 中是否有人建立了 `CephCluster` 資源，並負責啟動自動探索磁碟的 `rook-ceph-osd-prepare` 任務以及協調 Ceph Monitor（Mon）與 Manager（Mgr）。必須確認 Operator 進入 `Running`，再建立 Cluster 才不會發生資源卡在 pending 或錯過事件監聽。

```bash
kubectl create -f operator.yaml
```

等待並確認 `rook-ceph-operator` 進入 `Running`（且 `READY 1/1`）狀態。

```bash
kubectl -n rook-ceph wait --for=condition=Ready pod -l app=rook-ceph-operator --timeout=180s
kubectl -n rook-ceph get pods
```

---

### 第 5 步：`cluster.yaml` — 建立雙網路隔離的 `CephCluster` 儲存叢集

- **為什麼這一步會自動把 6 顆 6GB 裸碟變成 Ceph OSD，並區分 Public / Cluster 雙網路？**
  `cluster.yaml` 是我們交給 Rook Operator 的核心規格單（`kind: CephCluster`）。在本實驗室專用宣告檔 [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml) 中，除了基礎叢集參數外，更明確加入了 `spec.network` 雙網路設定：
  - `dataDirHostPath: /var/lib/rook`：在每個 K8s 節點主機上持久化儲存 Mon 設定與金鑰的目錄（重開機不遺失叢集身分）。
  - `network.provider: host` 與 `network.addressRanges`：
    - `public: ["10.28.93.0/24"]`：對應 Ceph 的 `public_network`，將 Monitor、Manager、MDS 與 Client/CSI 連線強制綁定於 `lxdbr0` 公開網段（亦可讓階段 4 同在 `lxdbr0` 的 `rookceph-lab-juju` 直接掛載 CephFS）。
    - `cluster: ["10.99.0.0/24"]`：對應 Ceph 的 `cluster_network`，強制將 OSD 之間的三副本資料複寫與故障修復（Backfill / Recovery）流量隔離至獨立的 `rookceph-lab-cn`（`eth1` / `enp6s0`）。
  - `mon.count: 3` 與 `allowMultiplePerNode: false`：在 3 台 K8s VM 上各放 1 個 Ceph Monitor，構成 3 節點法定人數（Quorum），容許任 1 台節點故障。
  - `dashboard.enabled: true`：自動開啟 Ceph 內建網頁管理介面。
  - `storage.useAllNodes: true` 與 `storage.useAllDevices: true`：指示 Rook 掃描 3 台節點上所有「沒有任何檔案系統與分區」的可用裸碟。由於階段 1 的 Root Disk 已有檔案系統，Rook 會精準略過 Root Disk，只把我們在步驟 1 掛上的 6 顆 `6GB` 裸碟全部初始化為 6 顆 Ceph OSD！
  - `security.cephx.csi.keyType: aes` 與 `healthCheck.muteHealthWarning`：Ubuntu 24.04 核心為 `6.8`（低於 Linux `7.0+`），Ceph CSI 核心掛載尚未支援 Ceph v20 預設的 `aes256k`，因此須依 Rook `v1.21.1` 官方規範將 CSI 金鑰指定為 `aes` 並靜音對應的 4 個 `AUTH_INSECURE_*` 健康提示。
  - **3GiB VM 實驗室記憶體調校（`cephConfig.global`）**：每台 K8s VM 僅配置 `3GiB` RAM（可用約 `2838 MiB`）且同時承載 Canonical K8s 與 2 個 OSD；若採用 Ceph 預設 `osd_memory_target`（`4GiB`），極易觸發 OOM。因此 [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml) 停用 `crashCollector` 與 `ceph-exporter`（`metricsDisabled: true`），並調降 `osd_memory_target: "939524096"`（Ceph v20 允許之最小合法值 `896MiB`）、`osd_memory_base: "268435456"`、`osd_memory_cache_min: "134217728"`（`128MiB`）、`mon_memory_target: "268435456"`、`mds_cache_memory_limit: "134217728"`、`bluefs_buffered_io: "false"` 與 `mon_clock_drift_allowed: "0.15"`（容許 KVM 虛擬機微幅時鐘抖動）。

> **注意**：Rook 官方範例庫中的預設 `cluster.yaml` 並未設定 `network.provider: host`、`addressRanges` 與 3GiB 低記憶體調校。為確保套用雙網卡流量分離並避免 OOM，請使用本專案提供的 [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml)（請先將檔案傳送至 `rookceph-lab-juju:~/rookceph-lab-manifests/01-cluster.yaml`）。

```bash
kubectl apply -f ~/rookceph-lab-manifests/01-cluster.yaml
# 若不需雙網卡分離與低記憶體調校（僅供對照參考），官方預設範例為：kubectl create -f cluster.yaml
```

> **Canonical Kubernetes 特別提醒**：由於這是一個 3 節點測試實驗室，`cluster.yaml` 預設的 `mon.count: 3` 與 `mgr.count: 2` 都能順利分散調度至 `rookceph-lab-k8s-1..3`。部署約需 3–5 分鐘（含映像檔拉取、Mon Quorum 建立、`rook-ceph-osd-prepare` 抹除磁碟與啟動 6 個 `rook-ceph-osd-*` Pod）。

持續觀察 `rook-ceph` 命名空間內所有 Pod 的建置進度，直到看到 3 個 `mon`、2 個 `mgr`、6 個 `osd`（編號 `0` ~ `5`）皆進入 `Running`，且 `osd-prepare` 任務皆為 `Completed`。

```bash
kubectl -n rook-ceph get pods -w
```

亦可直接檢視 `CephCluster` CR 的彙整狀態，確認 `PHASE` 為 `Ready` 且 `HEALTH` 為 `HEALTH_OK`。

```bash
kubectl -n rook-ceph get cephcluster
```

---

### 第 6 步：`filesystem.yaml` — 部署 `CephFilesystem`（共享檔案系統 CephFS）

- **為什麼需要部署 `CephFilesystem`？**
  Ceph 預設的 `cluster.yaml` 只會啟動底層 Mon、Mgr 與 OSD 引擎，尚未建立任何可對外提供 POSIX 共享檔案系統（`ReadWriteMany`, RWX）的元資料伺服器（MDS, Metadata Server）。本專案的 [`manifests/02-filesystem.yaml`](manifests/02-filesystem.yaml) 會建立名為 `myfs` 的 `CephFilesystem` 資源（含 3 副本的 `metadataPool` 與 `dataPools`、`failureDomain: host`，以及一主一備 `activeCount: 1` / `activeStandby: true` 的 MDS Pods），並同步建立與 Rook `v1.21.1` 對齊的 `CephFilesystemSubVolumeGroup`（`myfs-csi`、`name: csi`），為後續階段 3 的動態 `PVC` 與多 Pod 同時讀寫奠定基礎。

```bash
kubectl apply -f ~/rookceph-lab-manifests/02-filesystem.yaml
# 官方原始範例對照：kubectl create -f filesystem.yaml
```

等待 `rook-ceph-mds-myfs-a` 與 `rook-ceph-mds-myfs-b` 兩個 MDS Pod 啟動完成，並確認 `CephFilesystem` 狀態為 `Ready`。

```bash
kubectl -n rook-ceph get cephfilesystem
kubectl -n rook-ceph get pods -l app=rook-ceph-mds
```

---

### 第 7 步：`toolbox.yaml` — 部署 `rook-ceph-tools` 維運工具箱

- **為什麼要部署 Toolbox？**
  基於容器最小化與安全考量，K8s 宿主節點本身並沒有安裝 `ceph` CLI，而各個 OSD/Mon Pod 也不建議隨意進入執行複雜診斷。`toolbox.yaml` 會部署一個輕量的 `rook-ceph-tools` Pod，它自動掛載了叢集設定（`rook-ceph-config`）與最高管理金鑰（`rook-ceph-mon` Secret 內的 `client.admin`），讓我們能從單一入口安全地執行任何原生 `ceph`、`rados` 與 `rbd` 指令。

```bash
kubectl create -f toolbox.yaml
```

確認 `rook-ceph-tools` Pod 處於 `Running` 狀態。

```bash
kubectl -n rook-ceph wait --for=condition=Ready pod -l app=rook-ceph-tools --timeout=120s
```

---

### 第 8 步：`Dashboard` — 確認 Ceph Web 管理介面啟用狀態

- **為什麼 Dashboard Service 已經自動出現？**
  因為在步驟 5 的 `cluster.yaml` 中已設定 `dashboard.enabled: true`，Rook Operator 會自動在活躍的 `ceph-mgr` Pod 內啟用 Dashboard 模組（監聽 HTTPS `8443` 埠），並同步建立一個名為 `rook-ceph-mgr-dashboard` 的 `ClusterIP` Service，同時自動產生一組隨機管理員密碼存放在 Secret 裡。

確認 Dashboard Service 已正常建立並綁定 `8443/TCP`。

```bash
kubectl -n rook-ceph get svc rook-ceph-mgr-dashboard
```

---

## 4. 部署完成全面驗證與展示

### 4.1 Rook-Ceph 管理介面（Dashboard 連線與登入密碼）

先透過指令從 `rook-ceph-dashboard-password` Secret 取出並解碼預設 `admin` 帳號的密碼：

```bash
kubectl -n rook-ceph get secret rook-ceph-dashboard-password \
  -o jsonpath='{.data.password}' | base64 --decode && echo
```

因為 `rook-ceph-mgr-dashboard` 預設類型為僅限叢集內部存取的 `ClusterIP`，在實驗室環境中我們使用 `kubectl port-forward` 將 HTTPS `8443` 埠轉發出來。若直接在 `demo-ubuntu` 桌機本機開啟瀏覽器，可直接執行預設轉發；若要從遠端筆電（MacBook Air）開啟，請依下方跨網段雙重轉發步驟操作。

#### 如何從 MacBook Air 筆電瀏覽器開啟 Rook-Ceph Dashboard

由於 `rookceph-lab-juju` 位於 `demo-ubuntu` 宿主機內部的 `lxdbr0` 橋接網路（例如 `10.28.93.233`），MacBook Air 無法直接連入 `10.28.93.0/24`，需透過「`kubectl port-forward` ＋ SSH Local Port Forwarding」打通兩段通道：

1. **於 `rookceph-lab-juju`（主控台 VM）啟動對內網介面開放的轉發**（請先於 `demo-ubuntu` 以 `lxc list rookceph-lab-juju -c n4` 確認目前 `rookceph-lab-juju` 的 `lxdbr0` IP，本環境實測為 `10.28.93.233`）：

   ```bash
   kubectl -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443
   ```

2. **於 MacBook Air 本機終端機建立 SSH Tunnel 連往 `demo-ubuntu`（`100.69.198.82`）**：

   ```bash
   ssh -N -L 8443:10.28.93.233:8443 vincent@100.69.198.82
   ```

3. **於 MacBook Air 瀏覽器開啟與登入**：
   - 在瀏覽器網址列輸入 `https://localhost:8443`（因 Dashboard 使用自簽憑證，瀏覽器會提示安全性警告，請選擇「進階 → 繼續前往」）。
   - **Username**：`admin`
   - **Password**：貼上前面從 `rook-ceph-dashboard-password` 解碼出來的密碼。

> **操作提醒**：`kubectl port-forward` 與 `ssh -N -L` 皆會持續佔用各自的終端機視窗直到按下 `Ctrl+C`。建議另外開啟終端機執行後續驗證指令，待完成介面巡檢後再按 `Ctrl+C` 關閉轉發。

#### 實機 Dashboard 畫面巡檢與常見告警說明

1. **登入畫面（`admin` + 解碼密碼）**

   透過 `https://localhost:8443` 進入 Ceph Dashboard 登入頁面，輸入帳號 `admin` 與從 `rook-ceph-dashboard-password` 解碼取得之密碼：

   ![Rook-Ceph Dashboard 登入畫面](assets/stage2_dashboard_login.jpg)

2. **叢集總覽（Overview）與右上角 Prometheus 404 告警說明**

   首次進入 Overview 畫面時，右上角可能會跳出如下紅色錯誤通知，且下方 `Cluster Utilization` 時序折線圖（`Used Capacity (RAW)`、`IOPS`、`OSD Latencies`、`Client Throughput`）呈空白：

   ![Rook-Ceph Dashboard Overview 與 Prometheus 404 告警](assets/stage2_dashboard_overview_alert.jpg)

   > [!NOTE]
   > **為什麼右上角會出現 `404 - Not Found: Could not reach Prometheus's API on /api/v1 error Invalid URL '/api/v1/query_range'`？**
   >
   > 本實驗室為了讓 3 台僅有 `3GiB` RAM 的 K8s VM 能夠穩定承載 Canonical K8s、Mon、Mgr 與 6 顆 OSD 而不觸發 OOM，在 [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml) 中刻意設定了 `monitoring.enabled: false` 與 `metricsDisabled: true` 來關閉 Prometheus 監控堆疊與 `ceph-exporter`。
   >
   > 由於叢集內沒有部署 Prometheus 服務，Ceph Dashboard 前端嘗試呼叫 `/api/v1/query_range` 拉取歷史 IOPS／延遲／吞吐量圖表時便會收到 `404 - Not Found`（缺少 schema 的空位址）。**這是完全正常且無害的提示**，不會影響 Ceph 儲存叢集的 `HEALTH_OK` 狀態、資料讀寫或任何管理功能。

   關閉告警提示並確認左側狀態卡片後，可看到叢集處於綠燈 `Cluster` 正常狀態、`Capacity` 為 `0.44% of 36 GiB`（`Used: 161.4 MiB`）、`Inventory` 為 `3 Hosts`（綠燈），`Details` 顯示正確的 **`Cluster ID`（`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）** 與 `Ceph version`（`20.2.4 tentacle`）——此組 UUID 即為階段 2 創始叢集的 **Cluster ID（`FSID`）**，將作為後續階段 3、4、5、7 驗證是否接回同一座叢集的唯一基準身分證：

   ![Rook-Ceph Dashboard Overview 叢集健康總覽](assets/stage2_dashboard_overview.jpg)

3. **OSD 清單與節點分佈確認（`Cluster / OSDs`）**

   切換至左側選單 **`Cluster` → `OSDs`**，可確認 6 顆 `6 GiB`（`Device class: hdd`）的 OSD（ID `0`～`5`）皆為綠燈 `in` / `up`，且平均分佈於 `rookceph-lab-k8s-1`（OSD `1`、`4`）、`rookceph-lab-k8s-2`（OSD `0`、`2`）與 `rookceph-lab-k8s-3`（OSD `3`、`5`）：

   ![Rook-Ceph Dashboard OSDs 清單狀態](assets/stage2_dashboard_osds.png)

4. **CephFS 共享檔案系統狀態（`File / File Systems`）**

   切換至左側選單 **`File` → `File Systems`**，可確認 `myfs` 已啟用（`Enabled`），展開 `Details` 即可看見 1 個 `active` MDS（`myfs-b`，Rank `0`）與 1 個 `standby-replay` 熱備援 MDS（`myfs-a`，Rank `0-s`），與指令列 `ceph status` 顯示的 `1/1 daemons up, 1 hot standby` 完全一致：

   ![Rook-Ceph Dashboard File Systems (myfs) 狀態](assets/stage2_dashboard_myfs.png)

---

### 4.2 VM 磁碟資訊與 Ceph OSD 拓撲驗證

首先從 **LXD 宿主機層** 檢視 `btrfs-pool` 中的 6 顆儲存卷狀態，確認皆已掛載（`USED BY` 顯示對應的 K8s VM）：

```bash
lxc storage volume list btrfs-pool | grep rookceph-lab
```

接著從 **VM 作業系統層** 檢視 3 台 K8s VM 上的磁碟裝置資訊。此時應可看到原本乾淨的 2 顆 `6G` 裸碟（例如 `sdb`、`sdc`）已被 Rook/Ceph 初始化為 `ceph_bluestore` / LVM2_member（或出現對應的 `ceph--*` Device Mapper 裝置）：

```bash
for node in 1 2 3; do
  echo "=== rookceph-lab-k8s-${node} lsblk ==="
  lxc exec "rookceph-lab-k8s-${node}" -- lsblk -f
done
```

最後透過 **`rook-ceph-tools` Toolbox** 進入 Ceph 叢集視角，檢視整體健康摘要（`ceph status`）與實體節點—OSD 樹狀拓撲（`ceph osd tree`）：

```bash
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
```

預期可看到 `health: HEALTH_OK`、`mon: 3 daemons, quorum ...`、`mgr: ... (active)`、`mds: 1/1 daemons up, 1 hot standby` 與 `osd: 6 osds: 6 up, 6 in`。接著查看 CRUSH 拓撲樹與空間使用量：

```bash
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd tree
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd df
```

> **重點觀察**：在 `ceph osd tree` 中，應能清楚看見 `root default` 底下分為 3 個 `host`（對應 `rookceph-lab-k8s-1` ~ `3`），每個 `host` 底下各掛有 2 顆 `osd`（每顆權重約 `0.00586` TiB，共 6 顆合計約 `36GiB`）。

---

### 4.3 雙網卡流量分離驗證（Public vs Cluster Network）

為了確認 `manifests/01-cluster.yaml` 中的 `spec.network.provider: host` 與 `addressRanges` 已正確生效，我們必須從 **節點作業系統網卡層** 與 **Ceph 執行期組態層** 進行交叉驗證。

> **白話一句話（怎麼確認「公開門面」與「內部貨運通道」真的分開走了？）**：
> 先看每台 VM 的網卡清單（`ip addr`），確認兩條路都有門牌號碼；再問 Ceph 核心（`ceph config dump` 與 `ceph osd dump`），確認它真的把對外服務（`public_addr`）綁在 `10.28.93.x`，而把 OSD 彼此抄寫資料的通道（`cluster_addr`）綁在 `10.99.0.x`。

1. **從節點層檢查 `ip addr` 雙網卡狀態**

   依序檢視 3 台 K8s VM 的網卡位址，確認 `enp5s0` 綁定 `lxdbr0`（`10.28.93.x/24`）且 `enp6s0` 綁定 `rookceph-lab-cn`（`10.99.0.x/24`）：

   ```bash
   for node in 1 2 3; do
     echo "=== rookceph-lab-k8s-${node} ip addr ==="
     lxc exec "rookceph-lab-k8s-${node}" -- ip -br addr show
   done
   ```

   若需檢視完整介面參數（含 MTU、MAC 與路由資訊），可對單一節點執行完整 `ip addr`：

   ```bash
   lxc exec rookceph-lab-k8s-1 -- ip addr
   ```

2. **從 Ceph 層執行 `ceph config dump` 驗證網段設定**

   透過 `rook-ceph-tools` Toolbox 查詢 Ceph 中央組態資料庫，確認 `public_network` 與 `cluster_network` 已由 Rook Operator 自動寫入：

   ```bash
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph config dump | grep -E 'WHO|public_network|cluster_network'
   ```

   若需檢視完整 `ceph config dump` 所有項目，可直接執行：

   ```bash
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph config dump
   ```

   預期輸出應顯示 `global` 層級（或對應 daemon）包含：
   - `public_network` = `10.28.93.0/24`
   - `cluster_network` = `10.99.0.0/24`

3. **交叉確認 Monitor 與 OSD 實際監聽位址**

   進一步檢查 `ceph mon dump` 與 `ceph osd dump`，確認 Monitor 僅監聽 `10.28.93.x`（`public_network`），而 6 顆 OSD 的 `public_addrs`（對外服務／Client 存取）皆為 `10.28.93.x`、`cluster_addrs`（OSD 內部複寫與 Heartbeat）皆為 `10.99.0.x`：

   ```bash
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph mon dump
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd dump | grep '^osd\.'
   ```

---

### 4.4 Kubernetes 內的 `ConfigMap` 與 `Secret` 完整檢視

Rook-Ceph 大量仰賴 Kubernetes 原生的 `ConfigMap` 與 `Secret` 來傳遞叢集拓撲與 CephX 加密憑證。以下先說明兩者在 `kubectl get ... -o yaml` 結構上的核心差異，再逐一檢視關鍵元件欄位。

#### 如何區分 `ConfigMap` 與 `Secret`？（哪裡一看就知道是 `Secret`？）

> **白話一句話**：`ConfigMap` 就像貼在佈告欄上的「門市地址與分機表」（明文可直接閱讀，用來告訴大家 Mon 在哪個 IP）；`Secret` 則是鎖在信封裡的「大門鑰匙與密碼條」（在 YAML 中一律以 `base64` 字串呈現，專門存放 CephX 驗證金鑰與登入密碼，需搭配 RBAC 控管讀取權限）。

透過實際 `kubectl get ... -o yaml` 輸出比對，可從以下四個特徵一眼區分兩者：

| 比較維度 | `ConfigMap`（明文設定與拓撲） | `Secret`（敏感憑證與金鑰） |
| :--- | :--- | :--- |
| **`kind` 與 `type` 欄位** | `kind: ConfigMap`，無 `type` 欄位 | `kind: Secret`，Rook 自動產生的憑證皆帶有 `type: kubernetes.io/rook` |
| **`data` 內容編碼方式** | **明文（Plaintext / JSON）**，人眼可直接看懂 | **Base64 編碼字串**（例如 `QWdBMl...`、`I0RCNy...`），直接看是亂碼般的字母數字與 `=` 結尾（注意：Base64 是編碼而非加密，需靠 K8s RBAC 與 etcd 靜態加密保護） |
| **本實驗室實測範例欄位** | • `rook-ceph-mon-endpoints`：`data.data: c=10.28.93.135:6789,a=10.28.93.168:6789,b=10.28.93.114:6789`、`data.csi-cluster-config-json`<br>• `ceph-csi-config`：`data.config.json`（JSON 格式的 `monitors` 與 `clusterID`） | • `rook-ceph-dashboard-password`：`data.password`<br>• `rook-ceph-mon`：`data.ceph-secret`、`data.mon-secret`、`data.fsid`<br>• `rook-ceph-admin-keyring`：`data.keyring`<br>• `rook-csi-cephfs-node`：`data.userID`、`data.userKey` |
| **如何檢視真實內容** | 直接執行 `kubectl -n rook-ceph get cm <name> -o yaml` 即可閱讀 | 必須透過 `base64 -d`（或 `base64 --decode`）解碼特定欄位，才會還原出真實的密碼或 CephX 金鑰 |

以下取自本環境實機驗證之真實 `Secret` 與 `base64 -d` 解碼對照範例（完整原始 YAML 輸出見文末「實機驗證日誌（Stage 2）」第 5 節）：

- **對照範例 1：`ConfigMap`（`rook-ceph-mon-endpoints`）直接呈現在 `data` 下的明文拓撲**

  ```yaml
  apiVersion: v1
  kind: ConfigMap
  metadata:
    name: rook-ceph-mon-endpoints
    namespace: rook-ceph
  data:
    data: c=10.28.93.135:6789,a=10.28.93.168:6789,b=10.28.93.114:6789
    csi-cluster-config-json: '[{"clusterID":"rook-ceph","monitors":["10.28.93.135:6789","10.28.93.168:6789","10.28.93.114:6789"],...}]'
  ```

- **對照範例 2：`Secret`（`rook-ceph-mon`、`rook-ceph-admin-keyring`、`rook-ceph-dashboard-password`、`rook-csi-cephfs-node`）需經 `base64 -d` 解碼才能還原真實 CephX 金鑰與密碼**

  ```bash
  # 以 rook-ceph-mon 為例，YAML 中看到的是 Base64 編碼值：
  #   fsid:          MjFmZjFkNmYtNzA5Zi00NjZlLTgyZDQtM2U0NDYwZWJiNWI4
  #   ceph-username: Y2xpZW50LmFkbWlu
  #   ceph-secret:   QWdBMlBDSnJPSnRITVNBQWp6bC9VOTNGcVllRGpsWlVMSXhOR0tLemhMaExYalgySVkxWkJwdWVUWnc9
  #   mon-secret:    QWdBMlBDSnJSZnFCTHlBQW55WGM1Q0J1Ymc4N3EvbkQzblN4RnhiUjVRdlBtWjVDczNUM0J3ZjA1NUE9

  # 使用 base64 -d 解碼後，即可還原創始叢集 Cluster ID (FSID) 與真實 CephX 金鑰：
  kubectl -n rook-ceph get secret rook-ceph-mon -o jsonpath='{.data.fsid}' | base64 -d && echo
  # 實測解碼結果（階段 2 創始叢集唯一基準身分證）：21ff1d6f-709f-466e-82d4-3e4460ebb5b8

  kubectl -n rook-ceph get secret rook-ceph-mon -o jsonpath='{.data.ceph-secret}' | base64 -d && echo
  # 實測解碼結果：AgA2PCJrOJtHMSAAjzl/U93FqYeDjlZULIxNGKKzhLhLXjX2IY1ZBpueTZw=

  kubectl -n rook-ceph get secret rook-ceph-mon -o jsonpath='{.data.mon-secret}' | base64 -d && echo
  # 實測解碼結果：AgA2PCJrRfqBLyAAnyXc5CBubg87q/nD3nSxFxbR5QvPmZ5Cs3T3Bwf055A=

  # 同理，解碼 rook-csi-cephfs-node 的 userID 與 userKey：
  kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userID}' | base64 -d && echo
  # 實測解碼結果：csi-cephfs-node.1

  kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userKey}' | base64 -d && echo
  # 實測解碼結果：AQCpPCJrvozXFRAAo1nc+ZL0Wep+7q6b+gdacw==
  ```

  > **小知識**：為什麼 `ceph-secret` 或 `userKey` 解碼後仍然以 `=` 結尾（例如 `AgA2PCJr...=`、`AQCpPCJr...==`）？因為 **CephX 原生金鑰格式本身就是 Base64 字串**，而 Kubernetes `Secret` 會再將整份內容做一次 Base64 編碼儲存，所以 `kubectl get secret -o yaml` 看到的是「雙層編碼」的外層，經過 `base64 -d` 解開一層後就會呈現標準的 CephX 金鑰本體（與 `rook-ceph-admin-keyring` 解碼後的 `[client.admin] key = ...` 完全相符）。

#### A. 檢視所有 Rook-Ceph 相關 ConfigMap

先列出 `rook-ceph` 命名空間內所有 `ConfigMap`：

```bash
kubectl -n rook-ceph get configmap
```

1. **`rook-ceph-mon-endpoints`（Monitor 端點與節點對映表）**

   檢視完整內容：

   ```bash
   kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o yaml
   ```

   | 關鍵欄位（`data`） | 用途與說明 |
   | :--- | :--- |
   | `data` | 記錄目前所有活躍 Monitor 的 ID 與對應 ClusterIP:6789（例如 `a=10.152.x.x:6789,b=...,c=...`）。 |
   | `mapping` | JSON 格式，記錄每個 Monitor（如 `a`、`b`、`c`）被綁定調度到哪一台 Kubernetes Node（Hostname 與 IP），確保 Mon Pod 重建時能回到對應的 `/var/lib/rook` 資料目錄。 |
   | `maxMonId` | 記錄目前已分配過的最大 Monitor 流水號索引（用於災難復原或新增 Mon 時避免 ID 碰撞）。 |
   | `csi-cluster-config-json` | 提供與 `rook-ceph-csi-config` 同步的 Monitor 清單資訊。 |

2. **`ceph-csi-config` 與 `rook-ceph-csi-config`（Ceph-CSI 叢集連線設定）**

   在 Rook `v1.21.1` 整合獨立 `ceph-csi-operator` 後，舊版 `rook-ceph-csi-config` 僅保留空的相容佔位（`[]`），真正由 Ceph-CSI Operator 根據 `CephConnection` 與 `ClientProfile` CR 自動產生並掛載給 CSI Driver 使用的是 **`ceph-csi-config`**（欄位 `config.json`）：

   ```bash
   kubectl -n rook-ceph get configmap ceph-csi-config -o yaml
   kubectl -n rook-ceph get configmap rook-ceph-csi-config -o yaml
   ```

   | 關鍵欄位（`data`） | 用途與說明 |
   | :--- | :--- |
   | `config.json`（`ceph-csi-config`） | 由 `ceph-csi-operator` 自動維護並掛載至 RBD / CephFS CSI Pod 的 JSON 設定檔，定義了 `clusterID`（包含 `rook-ceph` 與對應 `myfs-csi` 的雜湊 ID）、`monitors` 位址陣列與預設 CSI Secret 參照。 |
   | `csi-cluster-config-json`（`rook-ceph-csi-config`） | 舊版 Rook 內建 CSI 機制遺留欄位；啟用 `csi-operator.yaml` 時預設為 `'[]'`。 |

---

#### B. 檢視所有 Rook-Ceph 相關 Secret

先列出 `rook-ceph` 命名空間內所有 `Secret`：

```bash
kubectl -n rook-ceph get secret
```

1. **`rook-ceph-mon`（Monitor 核心身分與集群金鑰，災難復原必備）**

   檢視結構（注意內容為 Base64 編碼）：

   ```bash
   kubectl -n rook-ceph get secret rook-ceph-mon -o yaml
   ```

   | 關鍵欄位（`data`） | 用途與說明 |
   | :--- | :--- |
   | `fsid` | Ceph 叢集的全球唯一識別碼（UUID），所有 OSD 與 Mon 必須具備相同 `fsid` 才能互相認親。本階段創始叢集實測為 **`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**（對應 Dashboard Overview 的 `Cluster ID` 與 `rook-ceph-mon` Secret `data.fsid` Base64 解碼值），作為後續階段 3、4、5、7 的唯一基準身分證。 |
   | `ceph-username` | 預設為 `client.admin`（Base64 編碼）。 |
   | `ceph-secret` / `mon-secret` | 用於驗證 Monitor 與存取集群的共享 CephX 金鑰，若誤刪 `rook-ceph` Namespace 進行災難復原時必須重建此 Secret。 |

2. **`rook-ceph-admin-keyring`（最高權限 `client.admin` 金鑰環）**

   檢視結構：

   ```bash
   kubectl -n rook-ceph get secret rook-ceph-admin-keyring -o yaml
   ```

   若需檢視解碼後的金鑰環格式，可執行：

   ```bash
   kubectl -n rook-ceph get secret rook-ceph-admin-keyring \
     -o jsonpath='{.data.keyring}' | base64 --decode && echo
   ```

   | 關鍵欄位（`data`） | 用途與說明 |
   | :--- | :--- |
   | `keyring` | 完整的 Ceph `client.admin` Keyring 檔案內容，擁有叢集最高管理權限（可建刪 Pool、管理 OSD 與授權），供 Rook Operator 與 Toolbox 使用，在生產環境須透過 K8s RBAC 嚴格限制讀取權限。 |

3. **`rook-ceph-dashboard-password`（Dashboard 管理員登入密碼）**

   檢視結構與解碼密碼：

   ```bash
   kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o yaml
   ```

   | 關鍵欄位（`data`） | 用途與說明 |
   | :--- | :--- |
   | `password` | Rook Operator 自動隨機產生並注入至 Ceph Dashboard `admin` 帳號的密碼（Base64 編碼）。 |

4. **`rook-csi-cephfs-node`（CephFS CSI 節點掛載憑證）**

   檢視結構：

   ```bash
   kubectl -n rook-ceph get secret rook-csi-cephfs-node -o yaml
   ```

   | 關鍵欄位（`data`） | 用途與說明 |
   | :--- | :--- |
   | `userID` | 由 Rook 自動向 Ceph 註冊的受限 CSI Node 專用帳號（如 `csi-cephfs-node`）。 |
   | `userKey` | 該專用帳號對應的 CephX 授權金鑰。當工作節點上的 Pod 要掛載 `CephFS` RWX PersistentVolume 時，節點上的 CSI Node Plugin 會引用這份 Secret 向 Ceph MDS/OSD 進行身分認證並完成掛載（落實最小權限原則，不把 `client.admin` 暴露給所有工作節點）。 |

---

## 5. 建立階段 2 乾淨檢查點（`snap-stage2`）

當確認 `ceph status` 為 `HEALTH_OK`、6 顆 OSD 全數 `up` 且 `in`、`CephFilesystem` 為 `Ready` 後，為整個實驗室建立階段 2 檢查點。

> **重要提醒（Root Disk 與 OSD Block Volume 的快照範圍）**：
> 在階段 1 時，每台 VM 只有一顆 Root Disk；但在階段 2，我們額外掛載了 6 顆獨立的 `btrfs-pool` Block Volume（OSD 磁碟）。在 LXD 中，預設的 `lxc snapshot <vm> <name>` 只會拍下 **Root Disk** 的快照（`--disk-volumes root`），**不會**拍下額外掛載的 custom storage volume！
> 如果未來只還原了 K8s VM 的 Root Disk、卻沒有同步還原 6 顆 OSD Block Volume，就會導致 Kubernetes `etcd`/Rook 元資料與 OSD 實際儲存資料的時間點錯位。因此，**必須對 VM 與 6 顆 OSD Volume 同步建立 `snap-stage2` 快照**。

首先對 4 台 VM（Root Disk）建立 `snap-stage2` 快照：

```bash
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  lxc snapshot "${vm}" snap-stage2
done
```

> **LXD 進階選項註記**：依 LXD 官方文件，`lxc snapshot <vm> <name> --disk-volumes all-exclusive` 支援一併對獨佔式附加的磁碟卷建立快照；但在教學與實務演練中，為了確保跨版本 LXD 相容性並能獨立檢視每顆 OSD 卷的快照狀態，這裡建議同時顯式執行 `lxc storage volume snapshot` 對 6 顆 OSD Block Volume 建立同名快照 `snap-stage2`：

```bash
for node in 1 2 3; do
  for slot in a b; do
    lxc storage volume snapshot btrfs-pool "rookceph-lab-osd-${node}${slot}" snap-stage2
  done
done
```

驗證 VM 快照與 6 顆 OSD 儲存卷快照皆已建立完成：

```bash
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== VM ${vm} ==="
  lxc info "${vm}" | grep "snap-stage2"
done

for node in 1 2 3; do
  for slot in a b; do
    echo "=== OSD rookceph-lab-osd-${node}${slot} ==="
    lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage2"
  done
done
```

---

## 階段 2 驗收清單（Checklist）

- [x] `btrfs-pool` 已建立 6 顆 `6GiB` 區塊卷（`rookceph-lab-osd-1a` ~ `3b`）並掛載至 3 台 K8s VM。
- [x] 已依序完成 `crds.yaml` → `common.yaml` → `csi-operator.yaml` → `operator.yaml` → `manifests/01-cluster.yaml` → `manifests/02-filesystem.yaml` → `toolbox.yaml` 部署。
- [x] 可成功透過 `kubectl port-forward svc/rook-ceph-mgr-dashboard 8443:8443` 與解碼密碼登入 Dashboard（`curl -kI` 回應 `HTTP/1.1 200 OK`）。
- [x] `ceph status` 顯示 `HEALTH_OK`，且 `ceph osd tree` 顯示 3 台主機共 6 顆 OSD（`36GiB`）皆為 `up` / `in`。
- [x] `ip addr` 與 `ceph config dump` 驗證 `public_network`（`10.28.93.0/24` / `lxdbr0`）與 `cluster_network`（`10.99.0.0/24` / `rookceph-lab-cn`）雙網卡流量分離生效。
- [x] 已檢視並備份 `rook-ceph-mon-endpoints`、`ceph-csi-config`、`rook-ceph-csi-config` 等 ConfigMap，以及 `rook-ceph-mon`、`rook-ceph-admin-keyring`、`rook-ceph-dashboard-password`、`rook-csi-cephfs-node` 等 Secret 至 `rookceph-lab-juju:~/rookceph-stage2-backup/`。
- [x] 已為 4 台 VM 及 6 顆 OSD 儲存卷同步建立 `snap-stage2` 檢查點。

---

## 宿主機人工驗證指令（於 demo-ubuntu 執行）

以下指令可直接於 LXD 宿主機（`vincent@demo-ubuntu`）複製執行，覆核階段 2 的 6 顆 `6GB` 裸碟、OSD 狀態、雙網卡分離、ConfigMap／Secret 備份、Dashboard 存取與 `snap-stage2` 檢查點（實機驗證通過後，實機終端輸出將補錄於本節之後的「實機驗證日誌（Stage 2）」）：

```bash
# 1. 驗證 6 顆 6GB 裸碟（btrfs-pool）與 3 台 K8s VM 磁碟掛載狀態
lxc storage volume list btrfs-pool | grep rookceph-lab-
for node in 1 2 3; do
  echo "=== rookceph-lab-k8s-${node} lsblk ==="
  lxc exec "rookceph-lab-k8s-${node}" -- lsblk -f
done

# 2. 驗證 Rook-Ceph 叢集、OSD 拓撲與 CephFS 狀態
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph get cephcluster,cephfilesystem"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd tree"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd df"

# 3. 驗證雙網卡流量分離（lxdbr0 public_network vs rookceph-lab-cn cluster_network）
for node in 1 2 3; do
  echo "=== rookceph-lab-k8s-${node} ip addr ==="
  lxc exec "rookceph-lab-k8s-${node}" -- ip -br addr show
done
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph config dump | grep -E 'WHO|public_network|cluster_network'"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph mon dump"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd dump | grep '^osd\.'"

# 4. 於 rookceph-lab-juju 檢視並備份核心 ConfigMap 與 Secret（存於 K8s 叢集外）
lxc exec rookceph-lab-juju -- su - ubuntu -c '
  export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
  mkdir -p ~/rookceph-stage2-backup && chmod 700 ~/rookceph-stage2-backup
  kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o yaml > ~/rookceph-stage2-backup/rook-ceph-mon-endpoints.yaml
  kubectl -n rook-ceph get configmap ceph-csi-config -o yaml > ~/rookceph-stage2-backup/ceph-csi-config.yaml
  kubectl -n rook-ceph get configmap rook-ceph-csi-config -o yaml > ~/rookceph-stage2-backup/rook-ceph-csi-config.yaml
  kubectl -n rook-ceph get secret rook-ceph-mon -o yaml > ~/rookceph-stage2-backup/rook-ceph-mon.yaml
  kubectl -n rook-ceph get secret rook-ceph-admin-keyring -o yaml > ~/rookceph-stage2-backup/rook-ceph-admin-keyring.yaml
  kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o yaml > ~/rookceph-stage2-backup/rook-ceph-dashboard-password.yaml
  kubectl -n rook-ceph get secret rook-csi-cephfs-node -o yaml > ~/rookceph-stage2-backup/rook-csi-cephfs-node.yaml
  ls -la ~/rookceph-stage2-backup
'

# 5. 取得 Dashboard 登入密碼並啟動 port-forward（供 MacBook Air 連線）
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o jsonpath='{.data.password}' | base64 --decode && echo"
lxc list rookceph-lab-juju -c n4
# 若需背景常駐轉發（免佔用前景終端），可透過 systemd-run 於 rookceph-lab-juju 啟動：
#   lxc exec rookceph-lab-juju -- systemd-run --unit=rook-dashboard-pf --uid=ubuntu --gid=ubuntu -E HOME=/home/ubuntu -E KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml /snap/bin/kubectl -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443
# 此時請在 MacBook Air 執行：
#   ssh -N -L 8443:10.28.93.233:8443 vincent@100.69.198.82
# 接著於瀏覽器開啟 https://localhost:8443 並以 admin 及上方密碼登入
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443"

# 6. 檢查 4 台 VM 與 6 顆 OSD 儲存卷皆已建立 snap-stage2 快照
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== VM ${vm} ==="
  lxc info "${vm}" | grep "snap-stage2"
done
for node in 1 2 3; do
  for slot in a b; do
    echo "=== OSD rookceph-lab-osd-${node}${slot} ==="
    lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage2"
  done
done
```


---

## 實機驗證日誌（Stage 2）

以下為 `2026-12-16` 於測試機實際執行之未經修改終端輸出日誌（已依隔離規範僅保留 `rookceph-lab-` 與 `btrfs-pool` 相關項目，排除宿主機既有非實驗室資源）。

### 1. 6 顆 `6GiB` 裸碟建立、掛載與 `lsblk -f` 實測

```text
vincent@demo-ubuntu:~$ lxc storage volume list btrfs-pool | grep -E "TYPE|rookceph-lab-"
|            TYPE            |                               NAME                               | DESCRIPTION | CONTENT-TYPE | USED BY |
| custom                     | rookceph-lab-osd-1a                                              |             | block        | 1       |
| custom                     | rookceph-lab-osd-1b                                              |             | block        | 1       |
| custom                     | rookceph-lab-osd-2a                                              |             | block        | 1       |
| custom                     | rookceph-lab-osd-2b                                              |             | block        | 1       |
| custom                     | rookceph-lab-osd-3a                                              |             | block        | 1       |
| custom                     | rookceph-lab-osd-3b                                              |             | block        | 1       |
| virtual-machine            | rookceph-lab-juju                                                |             | block        | 1       |
| virtual-machine (snapshot) | rookceph-lab-juju/snap-stage1                                    |             | block        | 1       |
| virtual-machine            | rookceph-lab-k8s-1                                               |             | block        | 1       |
| virtual-machine (snapshot) | rookceph-lab-k8s-1/snap-stage1                                   |             | block        | 1       |
| virtual-machine            | rookceph-lab-k8s-2                                               |             | block        | 1       |
| virtual-machine (snapshot) | rookceph-lab-k8s-2/snap-stage1                                   |             | block        | 1       |
| virtual-machine            | rookceph-lab-k8s-3                                               |             | block        | 1       |
| virtual-machine (snapshot) | rookceph-lab-k8s-3/snap-stage1                                   |             | block        | 1       |
```

掛載裸碟後（尚未部署 Rook-Ceph 前）之 `lsblk`（確認 `sdb`、`sdc` 皆為 `6G` 乾淨裸碟）：

```text
ubuntu@rookceph-lab-k8s-1:~$ lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT
NAME      SIZE TYPE FSTYPE   MOUNTPOINT
loop0    32.5M loop squashfs /snap/snapd/28332
loop1      74M loop squashfs /snap/core22/3177
loop2   180.7M loop squashfs /snap/k8s/4746
sda        30G disk          
├─sda1     29G part ext4     /
├─sda14     4M part          
├─sda15   106M part vfat     /boot/efi
└─sda16   913M part ext4     /boot
sdb         6G disk          
sdc         6G disk          
```

部署 Rook-Ceph 完成後於 3 台 K8s VM 執行 `lsblk -f`（確認 `sdb`、`sdc` 皆已由 BlueStore 初始化為 `ceph_bluestore`）：

```text
ubuntu@rookceph-lab-k8s-1:~$ lsblk -f
NAME    FSTYPE         FSVER LABEL           UUID                                 FSAVAIL FSUSE% MOUNTPOINTS
loop0   squashfs       4.0                                                              0   100% /snap/snapd/28332
loop1   squashfs       4.0                                                              0   100% /snap/core22/3177
loop2   squashfs       4.0                                                              0   100% /snap/k8s/4746
sda                                                                                              
├─sda1  ext4           1.0   cloudimg-rootfs 49f4dbbd-3903-43fd-a853-f3182dc12f52   19.2G    31% /
├─sda14                                                                                          
├─sda15 vfat           FAT32 UEFI            5FA9-57B3                              98.2M     6% /boot/efi
└─sda16 ext4           1.0   BOOT            57ca1e72-7b1f-4185-ac6f-14411cb96695  755.4M     7% /boot
sdb     ceph_bluestore                                                                           
sdc     ceph_bluestore                                                                           
nbd0                                                                                             
nbd1                                                                                             
nbd2                                                                                             
nbd3                                                                                             
nbd4                                                                                             
nbd5                                                                                             
nbd6                                                                                             
nbd7                                                                                             
nbd8                                                                                             
nbd9                                                                                             
nbd10                                                                                            
nbd11                                                                                            
nbd12                                                                                            
nbd13                                                                                            
nbd14                                                                                            
nbd15                                                                                            

ubuntu@rookceph-lab-k8s-2:~$ lsblk -f
NAME    FSTYPE         FSVER LABEL           UUID                                 FSAVAIL FSUSE% MOUNTPOINTS
loop0   squashfs       4.0                                                              0   100% /snap/snapd/28332
loop1   squashfs       4.0                                                              0   100% /snap/core22/3177
loop2   squashfs       4.0                                                              0   100% /snap/k8s/4746
sda                                                                                              
├─sda1  ext4           1.0   cloudimg-rootfs 49f4dbbd-3903-43fd-a853-f3182dc12f52   17.3G    38% /
├─sda14                                                                                          
├─sda15 vfat           FAT32 UEFI            5FA9-57B3                              98.2M     6% /boot/efi
└─sda16 ext4           1.0   BOOT            57ca1e72-7b1f-4185-ac6f-14411cb96695  755.4M     7% /boot
sdb     ceph_bluestore                                                                           
sdc     ceph_bluestore                                                                           
nbd0                                                                                             
nbd1                                                                                             
nbd2                                                                                             
nbd3                                                                                             
nbd4                                                                                             
nbd5                                                                                             
nbd6                                                                                             
nbd7                                                                                             
nbd8                                                                                             
nbd9                                                                                             
nbd10                                                                                            
nbd11                                                                                            
nbd12                                                                                            
nbd13                                                                                            
nbd14                                                                                            
nbd15                                                                                            

ubuntu@rookceph-lab-k8s-3:~$ lsblk -f
NAME    FSTYPE         FSVER LABEL           UUID                                 FSAVAIL FSUSE% MOUNTPOINTS
loop0   squashfs       4.0                                                              0   100% /snap/snapd/28332
loop1   squashfs       4.0                                                              0   100% /snap/core22/3177
loop2   squashfs       4.0                                                              0   100% /snap/k8s/4746
sda                                                                                              
├─sda1  ext4           1.0   cloudimg-rootfs 49f4dbbd-3903-43fd-a853-f3182dc12f52   19.3G    31% /
├─sda14                                                                                          
├─sda15 vfat           FAT32 UEFI            5FA9-57B3                              98.2M     6% /boot/efi
└─sda16 ext4           1.0   BOOT            57ca1e72-7b1f-4185-ac6f-14411cb96695  755.4M     7% /boot
sdb     ceph_bluestore                                                                           
sdc     ceph_bluestore                                                                           
nbd0                                                                                             
nbd1                                                                                             
nbd2                                                                                             
nbd3                                                                                             
nbd4                                                                                             
nbd5                                                                                             
nbd6                                                                                             
nbd7                                                                                             
nbd8                                                                                             
nbd9                                                                                             
nbd10                                                                                            
nbd11                                                                                            
nbd12                                                                                            
nbd13                                                                                            
nbd14                                                                                            
nbd15                                                                                            
```

### 2. Rook-Ceph（`v1.21.1`）分步部署與 Pod / CR 狀態實測

```text
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get cephcluster,cephfilesystem,cephfilesystemsubvolumegroup
NAME                                 DATADIRHOSTPATH   MONCOUNT   AGE   PHASE   MESSAGE                        HEALTH      EXTERNAL   FSID
cephcluster.ceph.rook.io/rook-ceph   /var/lib/rook     3          15m   Ready   Cluster created successfully   HEALTH_OK              21ff1d6f-709f-466e-82d4-3e4460ebb5b8

NAME                               ACTIVEMDS   AGE    PHASE
cephfilesystem.ceph.rook.io/myfs   1           5m9s   Ready

NAME                                                 PHASE   FILESYSTEM   QUOTA   AGE
cephfilesystemsubvolumegroup.ceph.rook.io/myfs-csi   Ready   myfs                 2m57s

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get pods -o wide
NAME                                                        READY   STATUS      RESTARTS        AGE     IP             NODE                 NOMINATED NODE   READINESS GATES
ceph-csi-controller-manager-5b9c98b5cf-4wscz                1/1     Running     2 (2m23s ago)   17m     10.1.2.158     rookceph-lab-k8s-1   <none>           <none>
rook-ceph-mds-myfs-a-dfc54c5d5-5j8hr                        1/1     Running     0               2m52s   10.28.93.168   rookceph-lab-k8s-2   <none>           <none>
rook-ceph-mds-myfs-b-d7cf48b59-wb4mp                        1/1     Running     0               2m51s   10.28.93.114   rookceph-lab-k8s-1   <none>           <none>
rook-ceph-mgr-a-7b68f5c64d-hfdjn                            2/2     Running     0               11m     10.28.93.114   rookceph-lab-k8s-1   <none>           <none>
rook-ceph-mgr-b-676c4bc6bb-dcgz8                            2/2     Running     0               11m     10.28.93.135   rookceph-lab-k8s-3   <none>           <none>
rook-ceph-mon-a-5c496586f8-qhz5k                            1/1     Running     0               12m     10.28.93.168   rookceph-lab-k8s-2   <none>           <none>
rook-ceph-mon-b-7fb47dbdbf-ltpcv                            1/1     Running     0               12m     10.28.93.114   rookceph-lab-k8s-1   <none>           <none>
rook-ceph-mon-c-9669879c-xnd2b                              1/1     Running     0               11m     10.28.93.135   rookceph-lab-k8s-3   <none>           <none>
rook-ceph-operator-596c78f547-ws64g                         1/1     Running     0               16m     10.1.2.202     rookceph-lab-k8s-1   <none>           <none>
rook-ceph-osd-0-768b6fd68b-cjt75                            1/1     Running     0               3m52s   10.28.93.168   rookceph-lab-k8s-2   <none>           <none>
rook-ceph-osd-1-576f464476-kdxdw                            1/1     Running     0               3m47s   10.28.93.114   rookceph-lab-k8s-1   <none>           <none>
rook-ceph-osd-2-77f8ffbc98-9hzlg                            1/1     Running     0               3m52s   10.28.93.168   rookceph-lab-k8s-2   <none>           <none>
rook-ceph-osd-3-776d4958fd-zgcpp                            1/1     Running     0               3m46s   10.28.93.135   rookceph-lab-k8s-3   <none>           <none>
rook-ceph-osd-4-77599c8bc7-frvwb                            1/1     Running     0               3m47s   10.28.93.114   rookceph-lab-k8s-1   <none>           <none>
rook-ceph-osd-5-6c884dfb44-q5fgc                            1/1     Running     0               3m45s   10.28.93.135   rookceph-lab-k8s-3   <none>           <none>
rook-ceph-osd-prepare-rookceph-lab-k8s-1-4fc9q              0/1     Completed   0               4m3s    10.28.93.114   rookceph-lab-k8s-1   <none>           <none>
rook-ceph-osd-prepare-rookceph-lab-k8s-2-2bgxv              0/1     Completed   0               4m3s    10.28.93.168   rookceph-lab-k8s-2   <none>           <none>
rook-ceph-osd-prepare-rookceph-lab-k8s-3-r4l7f              0/1     Completed   0               4m2s    10.28.93.135   rookceph-lab-k8s-3   <none>           <none>
rook-ceph-tools-6c58f954f4-z44g6                            1/1     Running     0               2m57s   10.1.1.99      rookceph-lab-k8s-2   <none>           <none>
rook-ceph.cephfs.csi.ceph.com-ctrlplugin-77f8fcbb97-24nwv   5/5     Running     0               16m     10.1.0.55      rookceph-lab-k8s-3   <none>           <none>
rook-ceph.cephfs.csi.ceph.com-ctrlplugin-77f8fcbb97-dmz72   5/5     Running     0               16m     10.1.2.67      rookceph-lab-k8s-1   <none>           <none>
rook-ceph.cephfs.csi.ceph.com-nodeplugin-4pgp8              2/2     Running     0               16m     10.28.93.135   rookceph-lab-k8s-3   <none>           <none>
rook-ceph.cephfs.csi.ceph.com-nodeplugin-6rttk              2/2     Running     0               16m     10.28.93.168   rookceph-lab-k8s-2   <none>           <none>
rook-ceph.cephfs.csi.ceph.com-nodeplugin-76mbb              2/2     Running     0               16m     10.28.93.114   rookceph-lab-k8s-1   <none>           <none>
rook-ceph.rbd.csi.ceph.com-ctrlplugin-d496859b5-4gv77       5/5     Running     0               16m     10.1.1.22      rookceph-lab-k8s-2   <none>           <none>
rook-ceph.rbd.csi.ceph.com-ctrlplugin-d496859b5-vpd5k       5/5     Running     0               16m     10.1.0.214     rookceph-lab-k8s-3   <none>           <none>
rook-ceph.rbd.csi.ceph.com-nodeplugin-gkqr7                 2/2     Running     0               16m     10.28.93.114   rookceph-lab-k8s-1   <none>           <none>
rook-ceph.rbd.csi.ceph.com-nodeplugin-vs82g                 2/2     Running     0               16m     10.28.93.168   rookceph-lab-k8s-2   <none>           <none>
rook-ceph.rbd.csi.ceph.com-nodeplugin-z8qnn                 2/2     Running     0               16m     10.28.93.135   rookceph-lab-k8s-3   <none>           <none>
```

### 3. Ceph 叢集健康狀態、`osd tree`、`osd df` 與 Dashboard 通道實測

```text
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
  cluster:
    id:     21ff1d6f-709f-466e-82d4-3e4460ebb5b8
    health: HEALTH_OK
            (muted: AUTH_INSECURE_CLIENT_KEY_TYPE AUTH_INSECURE_KEYS_ALLOWED AUTH_INSECURE_KEYS_CREATABLE AUTH_INSECURE_ROTATING_SERVICE_KEY_TYPE)
 
  services:
    mon: 3 daemons, quorum a,b,c (age 4m) [leader: a]
    mgr: a(active, since 12m), standbys: b
    mds: 1/1 daemons up, 1 hot standby
    osd: 6 osds: 6 up (since 5m), 6 in (since 6m)
 
  data:
    volumes: 1/1 healthy
    pools:   3 pools, 65 pgs
    objects: 24 objects, 614 KiB
    usage:   161 MiB used, 36 GiB / 36 GiB avail
    pgs:     65 active+clean
 
  io:
    client:   853 B/s rd, 1 op/s rd, 0 op/s wr

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd tree
ID  CLASS  WEIGHT   TYPE NAME                    STATUS  REWEIGHT  PRI-AFF
-1         0.03534  root default                                          
-5         0.01178      host rookceph-lab-k8s-1                           
 1    hdd  0.00589          osd.1                    up   1.00000  1.00000
 4    hdd  0.00589          osd.4                    up   1.00000  1.00000
-3         0.01178      host rookceph-lab-k8s-2                           
 0    hdd  0.00589          osd.0                    up   1.00000  1.00000
 2    hdd  0.00589          osd.2                    up   1.00000  1.00000
-7         0.01178      host rookceph-lab-k8s-3                           
 3    hdd  0.00589          osd.3                    up   1.00000  1.00000
 5    hdd  0.00589          osd.5                    up   1.00000  1.00000

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd df
ID  CLASS  WEIGHT   REWEIGHT  SIZE    RAW USE  DATA     OMAP     META     AVAIL    %USE  VAR   PGS  STATUS
 1    hdd  0.00589   1.00000   6 GiB   27 MiB  976 KiB   13 KiB   26 MiB  6.0 GiB  0.44  1.01   29      up
 4    hdd  0.00589   1.00000   6 GiB   27 MiB  452 KiB   26 KiB   26 MiB  6.0 GiB  0.43  0.99   36      up
 0    hdd  0.00589   1.00000   6 GiB   27 MiB  448 KiB   20 KiB   26 MiB  6.0 GiB  0.43  0.99   30      up
 2    hdd  0.00589   1.00000   6 GiB   27 MiB  980 KiB   21 KiB   26 MiB  6.0 GiB  0.44  1.01   35      up
 3    hdd  0.00589   1.00000   6 GiB   27 MiB  444 KiB   26 KiB   26 MiB  6.0 GiB  0.43  0.99   35      up
 5    hdd  0.00589   1.00000   6 GiB   27 MiB  984 KiB   15 KiB   26 MiB  6.0 GiB  0.44  1.01   30      up
                       TOTAL  36 GiB  161 MiB  4.2 MiB  124 KiB  157 MiB   36 GiB  0.44                   
MIN/MAX VAR: 0.99/1.01  STDDEV: 0.00

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get svc rook-ceph-mgr-dashboard
NAME                      TYPE        CLUSTER-IP       EXTERNAL-IP   PORT(S)    AGE
rook-ceph-mgr-dashboard   ClusterIP   10.152.183.254   <none>        8443/TCP   11m

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o jsonpath='{.data.password}' | base64 --decode && echo
#DB7,E=p8#0eT*KWGT0g

vincent@demo-ubuntu:~$ lxc exec rookceph-lab-juju -- systemctl status rook-dashboard-pf.service --no-pager
● rook-dashboard-pf.service - /snap/bin/kubectl -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443
     Loaded: loaded (/run/systemd/transient/rook-dashboard-pf.service; transient)
  Transient: yes
     Active: active (running) since Wed 2026-12-16 07:40:01 UTC; 2s ago
   Main PID: 16201 (kubectl)
      Tasks: 7 (limit: 2177)
     Memory: 12.7M (peak: 12.9M)
        CPU: 149ms
     CGroup: /system.slice/rook-dashboard-pf.service
             └─16201 /snap/kubectl/3882/kubectl -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443

Dec 16 07:40:01 rookceph-lab-juju systemd[1]: Started rook-dashboard-pf.service - /snap/bin/kubectl -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443.
Dec 16 07:40:01 rookceph-lab-juju kubectl[16201]: Forwarding from 0.0.0.0:8443 -> 8443

vincent@demo-ubuntu:~$ curl -kI https://10.28.93.233:8443
HTTP/1.1 200 OK
Content-Type: text/html;charset=utf-8
Server: Ceph-Dashboard
Date: Wed, 16 Dec 2026 07:40:03 GMT
Content-Security-Policy: frame-ancestors 'self';
X-Content-Type-Options: nosniff
Strict-Transport-Security: max-age=63072000; includeSubDomains; preload
Content-Language: en-US
Vary: Accept-Language, Accept-Encoding
Cache-Control: no-cache
Last-Modified: Tue, 18 Aug 2026 01:43:39 GMT
Accept-Ranges: bytes
Content-Length: 23822
Set-Cookie: session_id=196ad7e37fd5881a2d11d376cfe88bdf1f2640f7; expires=Wed, 16 Dec 2026 08:40:03 GMT; Max-Age=3600; Path=/
```

### 4. 雙網卡流量分離（`public_network` vs `cluster_network`）實測

```text
ubuntu@rookceph-lab-k8s-1:~$ ip -br addr show
lo               UNKNOWN        127.0.0.1/8 ::1/128 
enp5s0           UP             10.28.93.114/24 metric 100 fd42:e001:314f:f19d:216:3eff:fe06:2042/64 fe80::216:3eff:fe06:2042/64 
enp6s0           UP             10.99.0.148/24 metric 100 fe80::216:3eff:fe7f:7bec/64 
cilium_net@cilium_host UP             fe80::dc42:50ff:fefc:e037/64 
cilium_host@cilium_net UP             10.1.2.27/32 fe80::e839:9ff:fec2:b70a/64 
cilium_vxlan     UNKNOWN        fe80::823:5cff:fefc:a226/64 
lxc_health@if7   UP             fe80::48ed:12ff:fe77:1e9e/64 
lxc29b4a4e473f5@if11 UP             fe80::f452:cff:fe59:dd9f/64 
lxc6d5fc9519171@if13 UP             fe80::18f3:21ff:fe9a:5594/64 
lxcea7bf9bf09dc@if15 UP             fe80::6430:e8ff:feec:5798/64 
lxca4c5429bfa71@if17 UP             fe80::2c00:dcff:fe64:9cae/64 
lxc5bcdfd2ebdcc@if19 UP             fe80::e41d:beff:fe70:1ae7/64 

ubuntu@rookceph-lab-k8s-2:~$ ip -br addr show
lo               UNKNOWN        127.0.0.1/8 ::1/128 
enp5s0           UP             10.28.93.168/24 metric 100 fd42:e001:314f:f19d:216:3eff:fe58:49dc/64 fe80::216:3eff:fe58:49dc/64 
enp6s0           UP             10.99.0.13/24 metric 100 fe80::216:3eff:fe6e:e51f/64 
cilium_net@cilium_host UP             fe80::f4bb:d0ff:fe77:4fa0/64 
cilium_host@cilium_net UP             10.1.1.192/32 fe80::3493:bcff:fe0d:fb34/64 
cilium_vxlan     UNKNOWN        fe80::4418:f1ff:fe91:5459/64 
lxc_health@if7   UP             fe80::cde:30ff:fe15:733c/64 
lxc01514f8aafbd@if9 UP             fe80::1840:b4ff:fe7f:4315/64 
lxc52be64369953@if13 UP             fe80::8409:21ff:feee:c58c/64 
lxc092325280ac8@if17 UP             fe80::f0fd:a1ff:fe3b:d9cd/64 
lxc4755afa10133@if19 UP             fe80::98f7:6eff:fe02:b1a2/64 
lxc2c84ceb860f3@if29 UP             fe80::6034:b5ff:fef5:8bc8/64 

ubuntu@rookceph-lab-k8s-3:~$ ip -br addr show
lo               UNKNOWN        127.0.0.1/8 ::1/128 
enp5s0           UP             10.28.93.135/24 metric 100 fd42:e001:314f:f19d:216:3eff:fef3:2a37/64 fe80::216:3eff:fef3:2a37/64 
enp6s0           UP             10.99.0.38/24 metric 100 fe80::216:3eff:fe14:d45a/64 
cilium_net@cilium_host UP             fe80::584b:e3ff:fecd:11f2/64 
cilium_host@cilium_net UP             10.1.0.31/32 fe80::308b:6cff:fe9d:8b4e/64 
cilium_vxlan     UNKNOWN        fe80::1ce3:faff:fe26:1e1a/64 
lxc_health@if7   UP             fe80::78fb:9bff:fe7b:6a51/64 
lxc423b7e20101c@if9 UP             fe80::10c6:30ff:fe90:8f93/64 
lxcd53969f52fcd@if11 UP             fe80::781a:23ff:feba:bbce/64 
lxce1b5804b4f48@if13 UP             fe80::781b:8bff:feeb:7021/64 
lxc5b608ef8d6e2@if15 UP             fe80::ecc3:f8ff:fe59:e977/64 

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph config dump
WHO         MASK  LEVEL     OPTION                                   VALUE          RO
global            advanced  bdev_flock_retry                         20               
global            advanced  bluefs_buffered_io                       false            
global            advanced  cluster_network                          10.99.0.0/24   * 
global            basic     log_to_file                              false            
global            basic     mds_cache_memory_limit                   134217728        
global            advanced  mon_allow_pool_delete                    true             
global            advanced  mon_allow_pool_size_one                  true             
global            advanced  mon_clock_drift_allowed                  0.150000         
global            advanced  mon_cluster_log_file                                      
global            advanced  mon_data_avail_warn                      10               
global            basic     mon_memory_target                        268435456        
global            dev       osd_memory_base                          268435456        
global            dev       osd_memory_cache_min                     134217728        
global            basic     osd_memory_target                        939524096        
global            advanced  public_network                           10.28.93.0/24  * 
mon               advanced  auth_allow_insecure_global_id_reclaim    false            
mgr               advanced  mgr/dashboard/PROMETHEUS_API_SSL_VERIFY  false          * 
mgr               advanced  mgr/dashboard/server_port                8443           * 
mds.myfs-a        basic     mds_join_fs                              myfs             
mds.myfs-b        basic     mds_join_fs                              myfs             

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph mon dump
epoch 4
fsid 21ff1d6f-709f-466e-82d4-3e4460ebb5b8
last_changed 2026-12-16T07:24:05.780392+0000
created 2026-12-16T07:23:44.378182+0000
min_mon_release 20 (tentacle)
election_strategy: 1
0: [v2:10.28.93.168:3300/0,v1:10.28.93.168:6789/0] mon.a
1: [v2:10.28.93.114:3300/0,v1:10.28.93.114:6789/0] mon.b
2: [v2:10.28.93.135:3300/0,v1:10.28.93.135:6789/0] mon.c
auth_epoch 0
auth_service_cipher aes256k
auth_allowed_ciphers aes, aes256k
auth_preferred_cipher aes256k
dumped monmap epoch 4

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd dump | grep '^osd\.'
osd.0 up   in  weight 1 up_from 14 up_thru 37 down_at 0 last_clean_interval [0,0) [v2:10.28.93.168:6800/3552261331,v1:10.28.93.168:6801/3552261331] [v2:10.99.0.13:6800/3552261331,v1:10.99.0.13:6801/3552261331] exists,up 71eeebd2-f64e-4485-9b39-0e0a7ba00ac8
osd.1 up   in  weight 1 up_from 19 up_thru 37 down_at 0 last_clean_interval [0,0) [v2:10.28.93.114:6806/1938957127,v1:10.28.93.114:6807/1938957127] [v2:10.99.0.148:6804/1938957127,v1:10.99.0.148:6805/1938957127] exists,up 75590c36-f089-43d3-8686-cb1afc00ad93
osd.2 up   in  weight 1 up_from 14 up_thru 37 down_at 0 last_clean_interval [0,0) [v2:10.28.93.168:6804/933764596,v1:10.28.93.168:6805/933764596] [v2:10.99.0.13:6804/933764596,v1:10.99.0.13:6805/933764596] exists,up 1c79147c-1c7c-4be7-a4f4-d08be95e44b2
osd.3 up   in  weight 1 up_from 18 up_thru 37 down_at 0 last_clean_interval [0,0) [v2:10.28.93.135:6800/344328572,v1:10.28.93.135:6801/344328572] [v2:10.99.0.38:6800/344328572,v1:10.99.0.38:6801/344328572] exists,up 24193f4d-9177-4143-bfe1-088f12f10f50
osd.4 up   in  weight 1 up_from 18 up_thru 37 down_at 0 last_clean_interval [0,0) [v2:10.28.93.114:6802/4220303579,v1:10.28.93.114:6803/4220303579] [v2:10.99.0.148:6800/4220303579,v1:10.99.0.148:6801/4220303579] exists,up 1cce50b1-978c-46bc-a938-367fc8390485
osd.5 up   in  weight 1 up_from 22 up_thru 37 down_at 0 last_clean_interval [0,0) [v2:10.28.93.135:6804/107376877,v1:10.28.93.135:6805/107376877] [v2:10.99.0.38:6804/107376877,v1:10.99.0.38:6805/107376877] exists,up efc7857f-aeaa-4384-9f66-14936043339b
```

### 5. ConfigMap、Secret 檢視與外部備份（`rookceph-lab-juju`）實測

```text
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get configmap
NAME                                    DATA   AGE
ceph-csi-config                         1      21m
kube-root-ca.crt                        1      21m
rook-ceph-csi-config                    1      20m
rook-ceph-csi-mapping-config            1      18m
rook-ceph-mon-endpoints                 6      18m
rook-ceph-operator-config               12     21m
rook-config-override                    1      18m
rook-csi-operator-image-set-configmap   7      21m

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o yaml
apiVersion: v1
data:
  csi-cluster-config-json: '[{"clusterID":"rook-ceph","monitors":["10.28.93.135:6789","10.28.93.168:6789","10.28.93.114:6789"],"cephFS":{"netNamespaceFilePath":"","subvolumeGroup":"","radosNamespace":"","kernelMountOptions":"","fuseMountOptions":""},"rbd":{"netNamespaceFilePath":"","radosNamespace":"","mirrorDaemonCount":0},"nfs":{"netNamespaceFilePath":""},"readAffinity":{"enabled":false,"crushLocationLabels":null},"namespace":""}]'
  data: c=10.28.93.135:6789,a=10.28.93.168:6789,b=10.28.93.114:6789
  externalMons: ""
  mapping: '{"node":{"a":{"Name":"rookceph-lab-k8s-2","Hostname":"rookceph-lab-k8s-2","Address":"10.28.93.168"},"b":{"Name":"rookceph-lab-k8s-1","Hostname":"rookceph-lab-k8s-1","Address":"10.28.93.114"},"c":{"Name":"rookceph-lab-k8s-3","Hostname":"rookceph-lab-k8s-3","Address":"10.28.93.135"}}}'
  maxMonId: "2"
  outOfQuorum: ""
kind: ConfigMap
metadata:
  creationTimestamp: "2026-12-16T07:22:30Z"
  finalizers:
  - ceph.rook.io/disaster-protection
  name: rook-ceph-mon-endpoints
  namespace: rook-ceph
  ownerReferences:
  - apiVersion: ceph.rook.io/v1
    blockOwnerDeletion: true
    controller: true
    kind: CephCluster
    name: rook-ceph
    uid: 1d7038a2-1161-4fc8-973f-1f3dc3a07df1
  resourceVersion: "10725"
  uid: 032fb1c8-bba7-416f-9794-ab308c6030f7

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get configmap ceph-csi-config -o yaml
apiVersion: v1
data:
  config.json: '[{"clusterID":"rook-ceph","monitors":["10.28.93.135:6789","10.28.93.168:6789","10.28.93.114:6789"],"cephFS":{"kernelMountOptions":"","fuseMountOptions":"","controllerPublishSecretRef":{"name":"rook-csi-cephfs-provisioner","namespace":"rook-ceph"}},"rbd":{"controllerPublishSecretRef":{"name":"rook-csi-rbd-provisioner","namespace":"rook-ceph"},"nodePublishSecretRef":{"name":"rook-csi-rbd-node","namespace":"rook-ceph"}},"nfs":{},"nvmeof":{"controllerPublishSecretRef":{}},"readAffinity":{}},{"clusterID":"e1026845ad66577abae1d16671b464c8","monitors":["10.28.93.135:6789","10.28.93.168:6789","10.28.93.114:6789"],"cephFS":{"subvolumeGroup":"csi","kernelMountOptions":"","fuseMountOptions":"","controllerPublishSecretRef":{"name":"rook-csi-cephfs-provisioner","namespace":"rook-ceph"}},"rbd":{"controllerPublishSecretRef":{},"nodePublishSecretRef":{}},"nfs":{},"nvmeof":{"controllerPublishSecretRef":{}},"readAffinity":{}}]'
kind: ConfigMap
metadata:
  creationTimestamp: "2026-12-16T07:18:59Z"
  name: ceph-csi-config
  namespace: rook-ceph
  ownerReferences:
  - apiVersion: csi.ceph.io/v1
    kind: Driver
    name: rook-ceph.cephfs.csi.ceph.com
    uid: ae6025fa-0660-4aae-b71b-a2f5a7e256ae
  - apiVersion: csi.ceph.io/v1
    kind: Driver
    name: rook-ceph.rbd.csi.ceph.com
    uid: f077ede1-d068-45ff-88e7-f1522074aafa
  - apiVersion: csi.ceph.io/v1
    kind: ClientProfile
    name: rook-ceph
    uid: 0e05bf63-0888-46eb-b44f-7d18080656ab
  - apiVersion: csi.ceph.io/v1
    kind: ClientProfile
    name: e1026845ad66577abae1d16671b464c8
    uid: 56b7132e-4dff-43d1-a6af-33de72dad62f
  resourceVersion: "10743"
  uid: 3b2e016f-003f-4bd3-82d5-82b0442af521

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get configmap rook-ceph-csi-config -o yaml
apiVersion: v1
data:
  csi-cluster-config-json: '[]'
kind: ConfigMap
metadata:
  creationTimestamp: "2026-12-16T07:20:31Z"
  name: rook-ceph-csi-config
  namespace: rook-ceph
  ownerReferences:
  - apiVersion: apps/v1
    blockOwnerDeletion: false
    controller: true
    kind: Deployment
    name: rook-ceph-operator
    uid: 6866b0ee-a42d-4fca-bb4f-392393a9b0b3
  resourceVersion: "5958"
  uid: e9c7362e-bf54-4d73-9eb8-f864b6c4691a

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get secret
NAME                                TYPE                 DATA   AGE
cluster-peer-token-rook-ceph        kubernetes.io/rook   2      16m
rook-ceph-admin-keyring             kubernetes.io/rook   1      18m
rook-ceph-config                    kubernetes.io/rook   2      18m
rook-ceph-crash-collector-keyring   kubernetes.io/rook   1      16m
rook-ceph-dashboard-password        kubernetes.io/rook   1      15m
rook-ceph-exporter-keyring          kubernetes.io/rook   1      16m
rook-ceph-mds-myfs-a-keyring        kubernetes.io/rook   1      7m48s
rook-ceph-mds-myfs-b-keyring        kubernetes.io/rook   1      7m47s
rook-ceph-mgr-a-keyring             kubernetes.io/rook   1      16m
rook-ceph-mgr-b-keyring             kubernetes.io/rook   1      16m
rook-ceph-mon                       kubernetes.io/rook   4      18m
rook-ceph-mons-keyring              kubernetes.io/rook   1      18m
rook-csi-cephfs-node                kubernetes.io/rook   2      16m
rook-csi-cephfs-provisioner         kubernetes.io/rook   2      16m
rook-csi-rbd-node                   kubernetes.io/rook   2      16m
rook-csi-rbd-provisioner            kubernetes.io/rook   2      16m

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get secret rook-ceph-mon -o yaml
apiVersion: v1
data:
  ceph-secret: QWdBMlBDSnJPSnRITVNBQWp6bC9VOTNGcVllRGpsWlVMSXhOR0tLemhMaExYalgySVkxWkJwdWVUWnc9
  ceph-username: Y2xpZW50LmFkbWlu
  fsid: MjFmZjFkNmYtNzA5Zi00NjZlLTgyZDQtM2U0NDYwZWJiNWI4
  mon-secret: QWdBMlBDSnJSZnFCTHlBQW55WGM1Q0J1Ymc4N3EvbkQzblN4RnhiUjVRdlBtWjVDczNUM0J3ZjA1NUE9
kind: Secret
metadata:
  creationTimestamp: "2026-12-16T07:22:30Z"
  finalizers:
  - ceph.rook.io/disaster-protection
  name: rook-ceph-mon
  namespace: rook-ceph
  ownerReferences:
  - apiVersion: ceph.rook.io/v1
    blockOwnerDeletion: true
    controller: true
    kind: CephCluster
    name: rook-ceph
    uid: 1d7038a2-1161-4fc8-973f-1f3dc3a07df1
  resourceVersion: "6417"
  uid: 9b82d7f6-698d-4359-84d6-d02a94297b13
type: kubernetes.io/rook

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get secret rook-ceph-admin-keyring -o yaml
apiVersion: v1
data:
  keyring: CltjbGllbnQuYWRtaW5dCglrZXkgPSBBZ0EyUENKck9KdEhNU0FBanpsL1U5M0ZxWWVEamxaVUxJeE5HS0t6aExoTFhqWDJJWTFaQnB1ZVRadz0KCWNhcHMgbWRzID0gImFsbG93ICoiCgljYXBzIG1vbiA9ICJhbGxvdyAqIgoJY2FwcyBvc2QgPSAiYWxsb3cgKiIKCWNhcHMgbWdyID0gImFsbG93ICoiCg==
kind: Secret
metadata:
  creationTimestamp: "2026-12-16T07:22:32Z"
  name: rook-ceph-admin-keyring
  namespace: rook-ceph
  ownerReferences:
  - apiVersion: ceph.rook.io/v1
    blockOwnerDeletion: true
    controller: true
    kind: CephCluster
    name: rook-ceph
    uid: 1d7038a2-1161-4fc8-973f-1f3dc3a07df1
  resourceVersion: "10752"
  uid: 9a739fd9-736f-4243-9d6d-b1f9c75564d5
type: kubernetes.io/rook

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get secret rook-ceph-admin-keyring -o jsonpath='{.data.keyring}' | base64 --decode && echo

[client.admin]
	key = AgA2PCJrOJtHMSAAjzl/U93FqYeDjlZULIxNGKKzhLhLXjX2IY1ZBpueTZw=
	caps mds = "allow *"
	caps mon = "allow *"
	caps osd = "allow *"
	caps mgr = "allow *"

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o yaml
apiVersion: v1
data:
  password: I0RCNyxFPXA4IzBlVCpLV0dUMGc=
kind: Secret
metadata:
  creationTimestamp: "2026-12-16T07:24:57Z"
  name: rook-ceph-dashboard-password
  namespace: rook-ceph
  ownerReferences:
  - apiVersion: ceph.rook.io/v1
    blockOwnerDeletion: true
    controller: true
    kind: CephCluster
    name: rook-ceph
    uid: 1d7038a2-1161-4fc8-973f-1f3dc3a07df1
  resourceVersion: "7310"
  uid: c03b3f6d-91a1-4912-b517-a4f44c222494
type: kubernetes.io/rook

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get secret rook-csi-cephfs-node -o yaml
apiVersion: v1
data:
  userID: Y3NpLWNlcGhmcy1ub2RlLjE=
  userKey: QVFDcFBDSnJ2b3pYRlJBQW8xbmMrWkwwV2VwKzdxNmIrZ2RhY3c9PQ==
kind: Secret
metadata:
  creationTimestamp: "2026-12-16T07:24:25Z"
  name: rook-csi-cephfs-node
  namespace: rook-ceph
  ownerReferences:
  - apiVersion: ceph.rook.io/v1
    blockOwnerDeletion: true
    controller: true
    kind: CephCluster
    name: rook-ceph
    uid: 1d7038a2-1161-4fc8-973f-1f3dc3a07df1
  resourceVersion: "7060"
  uid: f56eb26e-7ec1-4e0f-9197-1b1d83c9289d
type: kubernetes.io/rook

ubuntu@rookceph-lab-juju:~$ ls -la ~/rookceph-stage2-backup
total 36
drwx------ 2 ubuntu ubuntu 4096 Dec 16 07:41 .
drwxr-x--- 9 ubuntu ubuntu 4096 Dec 16 07:40 ..
-rw-rw-r-- 1 ubuntu ubuntu 1698 Dec 16 07:41 ceph-csi-config.yaml
-rw-rw-r-- 1 ubuntu ubuntu  672 Dec 16 07:40 rook-ceph-admin-keyring.yaml
-rw-rw-r-- 1 ubuntu ubuntu  435 Dec 16 07:40 rook-ceph-csi-config.yaml
-rw-rw-r-- 1 ubuntu ubuntu  473 Dec 16 07:40 rook-ceph-dashboard-password.yaml
-rw-rw-r-- 1 ubuntu ubuntu 1313 Dec 16 07:40 rook-ceph-mon-endpoints.yaml
-rw-rw-r-- 1 ubuntu ubuntu  750 Dec 16 07:40 rook-ceph-mon.yaml
-rw-rw-r-- 1 ubuntu ubuntu  527 Dec 16 07:40 rook-csi-cephfs-node.yaml
```

### 6. 3GiB VM 記憶體水位與 `snap-stage2` 檢查點實測

```text
ubuntu@rookceph-lab-k8s-1:~$ free -m
               total        used        free      shared  buff/cache   available
Mem:            2838        2182         193          26         734         656
Swap:              0           0           0

ubuntu@rookceph-lab-k8s-2:~$ free -m
               total        used        free      shared  buff/cache   available
Mem:            2838        2040         124          26         962         798
Swap:              0           0           0

ubuntu@rookceph-lab-k8s-3:~$ free -m
               total        used        free      shared  buff/cache   available
Mem:            2838        2283         119          26         710         554
Swap:              0           0           0

vincent@demo-ubuntu:~$ for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do echo "=== VM ${vm} ==="; lxc info "${vm}" | grep "snap-stage2"; done
=== VM rookceph-lab-juju ===
| snap-stage2 | 2026/12/16 15:41 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-1 ===
| snap-stage2 | 2026/12/16 15:41 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-2 ===
| snap-stage2 | 2026/12/16 15:41 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-3 ===
| snap-stage2 | 2026/12/16 15:41 CST |            | NO       |                  |

vincent@demo-ubuntu:~$ for node in 1 2 3; do for slot in a b; do echo "=== OSD rookceph-lab-osd-${node}${slot} ==="; lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage2"; done; done
=== OSD rookceph-lab-osd-1a ===
| snap-stage2 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-1b ===
| snap-stage2 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-2a ===
| snap-stage2 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-2b ===
| snap-stage2 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-3a ===
| snap-stage2 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-3b ===
| snap-stage2 |             | 0001/01/01 08:06 LMT |
```

---

完成以上項目後，即可前往 **[階段 3：Application 動態 PV 與原生 Snapshot 實測](03_app_dynamic_pv_and_snapshot.md)**。
