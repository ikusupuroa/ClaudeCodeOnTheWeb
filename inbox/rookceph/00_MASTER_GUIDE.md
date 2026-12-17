# Rook-Ceph on Canonical Kubernetes 1.35 八階段實戰總指南

> **Metadata 與驗證狀態聲明**
> - **文件定位**：`rookceph/` 模組總覽與八階段貫通實戰指南（含漸進式架構演進圖、各階段流程圖與操作總表）
> - **適用環境**：LXD 宿主機（`btrfs-pool`）＋ `rookceph-lab-juju` 主控台 VM ＋ `rookceph-lab-k8s-1..3` K8s 節點 VM
> - **核心軟體版本**：Canonical LXD、Canonical Juju 3.6、Canonical Kubernetes（`k8s` Charm `1.35/stable`）、Rook-Ceph（`v1.21.1` / `latest-release`）
> - **專屬資源前綴**：`rookceph-lab-`（嚴格隔離，嚴禁觸及宿主機既有資源或 `lxdbr0`）
> - **跨階段驗收基準叢集識別**：`Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`（由階段 2 創始叢集建立並貫穿階段 3、4、5、6、7、8，作為確認底層 Ceph 叢集與資料延續的唯一基準身分證）
> - **實作與驗證狀態**：本總指南之 **階段 1（[`01_lxd_canonical_k8s.md`](01_lxd_canonical_k8s.md)）、階段 2（[`02_rook_ceph_deployment.md`](02_rook_ceph_deployment.md)）、階段 3（[`03_app_dynamic_pv_and_snapshot.md`](03_app_dynamic_pv_and_snapshot.md)）、階段 4（[`04_juju_vm_cephfs_mount.md`](04_juju_vm_cephfs_mount.md)）、階段 5（[`05_ceph_cluster_recovery.md`](05_ceph_cluster_recovery.md)）與階段 7（[`07_full_node_rebuild_dr.md`](07_full_node_rebuild_dr.md)，原階段 5 重編）皆已完成實機端到端驗證，並建立 `snap-stage1`～`snap-stage5` 檢查點**（[`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh) `verify all` 於階段 5 環境實測 `PASS=23 FAIL=0`，於階段 7 `k8s-dr` 環境實測 `PASS=21 FAIL=0`）。**階段 6（[`06_commvault_poc_architecture.md`](06_commvault_poc_architecture.md)）與階段 8（[`08_commvault_full_node_rebuild_poc.md`](08_commvault_full_node_rebuild_poc.md)）皆為 Commvault `11.44` POC 流程與架構設計手冊（尚未於本實驗室實作 — 交付 Commvault 工程師對接客戶開發／災難演練環境 K8s 執行）**。
> - **實機環境現況**：階段 7 測試建立之 `rookceph-lab-k8s-dr-1..3` 已於實機清除，測試機已還原回 `snap-stage4` 並重測完成新版階段 5；目前實機停留在新版 `snap-stage5`（`rookceph-lab-juju` ＋ `rookceph-lab-k8s-1..3` 共 4 台 VM 運行中，搭配 6 顆 OSD Block Volume）。

---

## 架構總覽與學習目標

本實驗室從零開始，在一台具備 Btrfs 儲存池（`btrfs-pool`）的 LXD 宿主機上，以「**控制平面可拋棄重建、資料平面獨立掛載存活、網路流量雙網隔離**」為核心設計原則，完整走完 **基礎設施建置 → Rook-Ceph 叢集部署 → 動態 PV 與原生快照 → 叢集外 CephFS 直連掛載 → 僅 Ceph 服務損毀原盤快速重建 → Commvault 企業級備份 POC 設計 → K8s 全毀後保留硬碟終極災難復原 → Commvault K8s 全節點損壞重建 POC** 八大階段。

### 全實驗室硬體、儲存與雙網路規格表

| 角色 / 資源類別 | 資源名稱（前綴 `rookceph-lab-`） | 數量 | CPU / RAM | 系統碟（`btrfs-pool`） | 額外裸碟（`btrfs-pool` Block Volume） | 網路配置 | 核心職責與設計原則 |
| :--- | :--- | :---: | :---: | :---: | :--- | :--- | :--- |
| **LXD 儲存池** | `btrfs-pool` | 1 | — | 承載所有 VM Root Disk | 承載 6 顆獨立 OSD Block Volume | — | 提供 CoW Btrfs 快速快照（`snap-stage1`～`snap-stage5`）與獨立區塊卷 |
| **Juju 主控台 VM** | `rookceph-lab-juju` | 1 | `2 vCPU` / `2GiB` | `15GB` | — | `eth0`（`lxdbr0` `10.28.93.0/24`） | **位於 K8s 叢集之外**：承載 Juju Controller、階段 2 `ConfigMap`/`Secret` 備份、階段 4 `mount -t ceph` 直連驗證、階段 7 `~/rookceph-dr-backup` 災難備份中心 |
| **K8s 叢集節點 VM** | `rookceph-lab-k8s-1` ～ `3` | 3 | `4 vCPU` / `3GiB` / 台 | `30GB` / 台 | 每台 2 顆 `6GB`（共 6 顆，合計 `36GB`） | `eth0`（`lxdbr0`）＋ `eth1`（`rookceph-lab-cn`） | 執行 Canonical K8s `1.35/stable` 三節點叢集與 Rook-Ceph（`provider: host`） |
| **OSD 獨立裸碟** | `rookceph-lab-osd-1a/1b`、`2a/2b`、`3a/3b` | 6 | — | — | `6GB` / 顆（共 `36GB`） | — | **生命週期獨立於 VM**：VM 毀滅時僅卸載（detach）而不刪除，供階段 7 新建 VM 掛回救回資料 |
| **Public 公開網路** | `lxdbr0`（既有橋接網路） | 1 | — | — | — | `10.28.93.0/24`（對外 / NAT） | 承載 Juju SSH、K8s API、`kubectl`、Ceph `public_network`（Mon/Mgr/Client/CSI）及階段 4 外部 CephFS 掛載 |
| **Ceph Data 隔離網** | `rookceph-lab-cn` | 1 | — | — | — | `10.99.0.0/24`（`ipv4.nat=false`、`ipv6.address=none`） | **不對外之純淨內網**：專責承載 Ceph `cluster_network`（OSD 三副本抄寫、Backfill 與 Rebalance 流量） |

### 關鍵架構原則：`rookceph-lab-juju` 外部備份與控制／資料分離

> **白話一句話（為什麼要把備份全部放在 `rookceph-lab-juju`，而不是放在 K8s 裡面？）**：
> 把備份放在 K8s 裡面，就像「把保險箱的備用鑰匙鎖在保險箱裡面」。一旦 K8s 三台節點全毀（`etcd` 與 `/var/lib/rook` 消失），叢集內的任何 `Secret` 或 `ConfigMap` 都會一起蒸發。因為 `rookceph-lab-juju` 是獨立於 K8s 之外的控制主機，把 `FSID`、`rook-ceph-mon` 金鑰、`ConfigMap` 與 `subvolumePath` 清冊備份在 `rookceph-lab-juju`，才能在 K8s 重建後讓 6 顆活著的 `6GB` 裸碟重新認主。

### 學習目標

完成本總指南貫通的八個階段後，你將能夠：
1. **建置雙網路與 Btrfs 隔離基礎設施**：在 `btrfs-pool` 上建置 4 台 LXD VM，落實 `lxdbr0` 與無 NAT `rookceph-lab-cn` 雙網分離，並以 Juju Manual Cloud 部署 Canonical Kubernetes `1.35/stable`。
2. **分步部署並剖析 Rook-Ceph 內部元件**：掛載 6 顆 `6GB` 裸碟（`36GB`），完成 Rook-Ceph 分步部署、雙網分離（`provider: host`）、Dashboard 登入、`lsblk`/`osd tree` 對照及 `ConfigMap`/`Secret` 解析與外部備份。
3. **驗證動態儲存與 CSI 原生快照生命週期**：透過 `rook-cephfs` `StorageClass` 動態配置 `RWX` `PV`，並以 `VolumeSnapshot` 實作拍照、模擬誤刪與快照還原驗證。
4. **突破 K8s 抽象層直連底層 CephFS**：從 K8s 外部主控台 `rookceph-lab-juju` 反查 `subvolumePath` 與憑證，透過 `lxdbr0` 執行 `mount -t ceph` 直接讀寫階段 3 資料。
5. **執行僅 Ceph 服務損毀之原盤快速重建**：在刪除 `rook-ceph` 服務但保留 K8s Node、`/var/lib/rook` 與 App PVC 下，同步注入 `rook-ceph-mon` 與 `rook-ceph-mon-endpoints` 映射快速復位 `HEALTH_OK`，並驗證 `libceph` 自動修復 App 與 `/mnt/app-pv`。
6. **規劃 Commvault 11.44 POC 流程**：以 All-in-One（`CommServe` + `MediaAgent` + `Backup Gateway（K8s Access Node）` + `Linux File System Agent`）對接客戶開發環境 K8s，涵蓋 CephFS 直掛備份、無狀態應用 CSI 快照、PostgreSQL `kscripts/` 一致性備份（驗收 1～3 皆不覆蓋原環境並還原至還原專用 Namespace `poc-restore-ns`）與 `rook-ceph` Namespace 還原 4 大驗收情境。
7. **執行真實級別的 K8s 全毀災難復原**：在強刪／停用 3 台舊 K8s VM 後保留 6 顆 `6GB` 裸碟，重建新 K8s 叢集並掛回裸碟，從 `rookceph-lab-juju` 注入備份金鑰與重建 MON 接管舊 OSD 完整救回資料。
8. **設計 Commvault K8s 全節點損壞重建之終極 DR POC**：承接階段 7 原理並結合 Commvault `AG-RookCeph-ControlPlane` 與原 `PV` 清單備份，在全節點換新、`/var/lib/rook` 為空下，透過分階段 Namespace 還原、`ceph-monstore-tool` 與 `cephfs-data-scan` 接管 6 顆舊 OSD 裸碟並於 `poc-restore-ns` 建立靜態 PV 讀出完整舊資料。

---

## 階段 1：LXD 基礎設施與 Canonical K8s 建置

- **詳細操作指南**：[`01_lxd_canonical_k8s.md`](01_lxd_canonical_k8s.md)
- **目標檢查點**：`snap-stage1`

> **白話一句話（為什麼階段 1 要先搭好 LXD VM 與 Juju Manual Cloud？）**：
> K8s 與 Ceph 都需要獨立的 Linux 核心模組（Cilium CNI、`rbd`、`ceph`），不能和宿主機共用核心的普通容器混跑；而先手動建好固定名字的 4 台 VM 再讓 Juju 納管（Manual Cloud），才能確保後續 6 顆硬碟能精準插到指定的 K8s 節點上。

### 本階段核心驗證項目
1. **確認 `btrfs-pool` 儲存池**：確認容量足以容納 `15GB + 3 × 30GB = 105GB` VM Root Disk 與後續 `36GB` OSD 裸碟。
2. **雙網路隔離建置**：保留既有 `lxdbr0`（`10.28.93.0/24`）作為 Public 網路，新建無 NAT 隔離橋接網路 `rookceph-lab-cn`（`10.99.0.0/24`、`ipv4.nat=false`、`ipv6.address=none`）。
3. **4 台 VM 規格配置**：建立 `rookceph-lab-juju`（`2 vCPU / 2GiB RAM / 15GB / eth0`）與 `rookceph-lab-k8s-1..3`（各 `4 vCPU / 3GiB RAM / 30GB / eth0+eth1`）。
4. **Juju Manual Cloud + Canonical K8s 1.35 部署**：透過 `juju bootstrap manual/...` 建立控制器並部署 `k8s` Charm（`1.35/stable`），驗證 3 節點皆為 `Ready`。
5. **建立檢查點 `snap-stage1`**：於 4 台 VM 皆進入穩態後建立基線快照。

### 架構圖與建置流程圖 1：基礎節點、雙網路層與 Juju 部署序列

![階段 1 架構圖](assets/stage1_arch.svg)

![階段 1 建置流程圖：從 LXD 儲存與雙網卡到 K8s v1.35.0 Ready](assets/stage1_flow_setup.svg)

---

## 階段 2：Rook-Ceph 部署、雙網分離與狀態展示

- **詳細操作指南**：[`02_rook_ceph_deployment.md`](02_rook_ceph_deployment.md)
- **配套宣告檔**：[`manifests/01-cluster.yaml`](manifests/01-cluster.yaml)、[`manifests/02-filesystem.yaml`](manifests/02-filesystem.yaml)
- **目標檢查點**：`snap-stage2`（4 台 VM ＋ 6 顆 OSD Block Volume 同步快照）

> **白話一句話（為什麼階段 2 要逐步套用多個 YAML，還要把 ConfigMap 與 Secret 備份到 Juju VM？）**：
> Rook-Ceph 的部署像開餐廳：先讓 K8s 認識名詞（CRDs）、設定權限（Common）、請出外掛主管（CSI Operator）與駐場經理（Rook Operator），再交出建廠藍圖（`CephCluster` 與 `CephFilesystem`）。完成後，必須把「身份證（`FSID`）與金鑰（`Secret`）」備份到 K8s 以外的 `rookceph-lab-juju`，才不會在未來叢集損毀時無法認領裸碟。

### 本階段核心驗證項目
1. **掛載 6 顆 `6GB` 裸碟（共 `36GB`）**：在 `btrfs-pool` 建立 `rookceph-lab-osd-1a/1b`、`2a/2b`、`3a/3b`（`--type=block`），各掛載 2 顆至 `rookceph-lab-k8s-1..3`，透過 `lsblk` 確認為未格式化空裸碟。
2. **分步部署 Rook-Ceph**：依序部署 `crds.yaml` → `common.yaml` → `csi-operator.yaml` → `operator.yaml` → `01-cluster.yaml` → `02-filesystem.yaml`（`myfs`）→ `toolbox.yaml` → 啟用 Dashboard。
3. **Dashboard 與磁碟／OSD 拓撲展示**：透過 `rook-ceph-dashboard-password` 登入 HTTPS `8443` 管理介面，並以 `lsblk` 與 `ceph osd tree` 交叉驗證 3 台主機共 6 顆 OSD（`HEALTH_OK`）。
4. **Public vs Cluster 雙網路流量分離**：透過 `01-cluster.yaml` 的 `provider: host` 綁定 `publicNetwork: 10.28.93.0/24`（`lxdbr0`）與 `clusterNetwork: 10.99.0.0/24`（`rookceph-lab-cn`），並以 `ceph config dump` 及節點 Socket 連線驗證。
5. **檢視與備份 `ConfigMap` / `Secret`**：解析並匯出 `rook-ceph-mon-endpoints`、`ceph-csi-config`、`rook-ceph-csi-config`、`rook-ceph-mon`（記錄創始 `Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8` 作為後續階段唯一基準）、`rook-ceph-admin-keyring`、`rook-ceph-dashboard-password` 與 `rook-csi-cephfs-node` 共 7 份 YAML 至 `rookceph-lab-juju:~/rookceph-stage2-backup/`。
6. **建立一致性檢查點 `snap-stage2`**：同步對 4 台 VM Root Disk 與 6 顆 OSD Block Volume 建立 `snap-stage2` 快照。

### 架構圖與部署流程圖 2：在階段 1 基礎上擴展 OSD 裸碟、Rook-Ceph 元件與雙網流向

![階段 2 架構圖](assets/stage2_arch.svg)

![階段 2 部署流程圖：從 6 顆裸碟掛載到 HEALTH_OK 與 snap-stage2](assets/stage2_flow_deploy.svg)

---

## 階段 3：Application 動態 PV 與原生 Snapshot 實測

- **詳細操作指南**：[`03_app_dynamic_pv_and_snapshot.md`](03_app_dynamic_pv_and_snapshot.md)
- **配套宣告檔**：[`manifests/03-storageclass-cephfs.yaml`](manifests/03-storageclass-cephfs.yaml)、[`manifests/04-volumesnapshotclass-cephfs.yaml`](manifests/04-volumesnapshotclass-cephfs.yaml)、[`manifests/05-app-pvc-pod.yaml`](manifests/05-app-pvc-pod.yaml)、[`manifests/06-snapshot-and-restore.yaml`](manifests/06-snapshot-and-restore.yaml)
- **目標檢查點**：`snap-stage3`

> **白話一句話（動態 PV 與 VolumeSnapshot 在實際做什麼？）**：
> `StorageClass` 就像自助租屋櫃檯，應用程式遞交 `PVC` 需求單後，CephFS CSI 會自動在 `myfs` 裡切出一間專屬隔間（動態 `PV` / Subvolume）；而 `VolumeSnapshot` 則是替這間房拍下時間點存檔，就算人員誤刪檔案，也能從存檔點瞬間變出一間資料完好無損的新 `PVC`。

### 本階段核心驗證項目
1. **建立 `rook-cephfs` `StorageClass`**：連接 `rook-ceph.cephfs.csi.ceph.com` 驅動程式與 `myfs` 檔案系統（`myfs-replicated` 資料池；區分 K8s CSI `clusterID: rook-ceph` 與底層 Ceph `Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）。
2. **動態配置 `PV` 與輕量 Web App 資料讀寫**：部署 `app-cephfs-pvc`（`RWX` `1Gi`）與 `python:3.12-alpine` 輕量互動 Web App（`app-cephfs-demo` Deployment + `ConfigMap` + Service `:8080`），自動建立並綁定動態 `PV`，於 `/data/hello-rookceph.txt` 寫入含 UTC 時間戳記的驗證資料，並透過 `rook-app-pf.service` 與 SSH Tunnel 支援瀏覽器與 HTTP 寫入測試檔。
3. **CSI `VolumeSnapshot` 拍照 → 模擬誤刪 → 還原驗證**：補齊 `external-snapshotter`（`v8.6.0`）CRDs 與低記憶體調校 `snapshot-controller`，建立 `csi-cephfsplugin-snapclass` 與 `app-pvc-snap` 快照，接著刻意刪除 `/data/hello-rookceph.txt` 模擬誤刪事故，最後從 `app-pvc-snap` 建立還原用 `app-cephfs-pvc-restored` 並透過 `app-restore-verifier` Pod 驗證資料與時間戳記完整復原（測試後重啟 `app-cephfs-demo` 重建 `/data/hello-rookceph.txt` 供階段 4 使用）。
4. **建立檢查點 `snap-stage3`**：為 4 台 VM 與 6 顆 OSD 儲存卷同步建立 `snap-stage3` 檢查點，保存包含動態 PV 與快照資料的階段狀態。

### 架構圖與快照流程圖 3：在階段 2 基礎上擴展 StorageClass、PVC/PV、App Pod 與 Snapshot 資料流

![階段 3 架構圖](assets/stage3_arch.svg)

![階段 3 資源產生與快照還原流程圖](assets/stage3_flow_app_snap.svg)

---

## 階段 4：Juju 主控台 VM 掛載 CephFS 真實路徑

- **詳細操作指南**：[`04_juju_vm_cephfs_mount.md`](04_juju_vm_cephfs_mount.md)
- **目標檢查點**：`snap-stage4`

> **白話一句話（為什麼能在 K8s 外部的 VM 直接掛載 Pod 的資料？）**：
> K8s 裡的 `PV` 只是一張「導引牌」，真正的檔案住在底層 CephFS 的 `/volumes/csi/...` 隔間裡。只要站在 K8s 外面的 `rookceph-lab-juju` 集齊「門牌號碼（`subvolumePath`）、問路地址（`Mon IP`）與鑰匙（`Secret`）」，就能透過 `lxdbr0` 直接把那間倉庫掛載進 `/mnt/app-pv` 讀取內容。

### 本階段核心驗證項目
1. **反查 `PV` 真實 `subvolumePath`**：從 `app-cephfs-pvc` 追查綁定的 `PV` `volumeAttributes.subvolumePath`（並透過 `rook-ceph-tools` 執行 `ceph fs subvolume getpath` 交叉確認）。
2. **從 `ConfigMap` / `Secret` 取得連線憑證**：從 `rook-ceph-mon-endpoints` 取出 `lxdbr0` 網段上的 Monitor IP，並從 `rook-csi-cephfs-node` 提取符合 Linux Kernel `6.8` 的 `keyType: aes` 金鑰（`csi-cephfs-node.1`，避免 Ceph v20 `client.admin` AES-256 金鑰遭核心拒絕）。
3. **於 `rookceph-lab-juju` 執行 `mount -t ceph`**：在 `rookceph-lab-juju` 安裝 `ceph-common`，透過 `lxdbr0`（`public_network`）以新版 `csi-cephfs-node.1@21ff1d6f-709f-466e-82d4-3e4460ebb5b8.myfs=<subvolumePath>` 語法（沿用階段 2/3 原叢集 `Cluster ID (FSID)`）將階段 3 的 CephFS Subvolume 掛載至 `/mnt/app-pv`，讀取 `hello-rookceph.txt`、`app-time.txt` 並寫入 `from-juju-vm.txt` 驗證跨界雙向互通。
4. **安全卸載並建立檢查點 `snap-stage4`**：安全卸載測試掛載點後，為 4 台 VM 與 6 顆 OSD Volume 建立 `snap-stage4` 快照（完成後可重新掛載 `/mnt/app-pv` 供現場查驗）。

### 架構圖與掛載流程圖 4：在階段 3 基礎上擴展 `rookceph-lab-juju` 跨出 K8s 透過 `lxdbr0` 直連 CephFS 掛載路徑

![階段 4 架構圖](assets/stage4_arch.svg)

![階段 4 跨界掛載時序流程圖](assets/stage4_flow_mount.svg)

---

## 階段 5：僅 Ceph 服務損毀之叢集快速重建（原 3 節點與 `/var/lib/rook` 存活）

- **詳細操作指南**：[`05_ceph_cluster_recovery.md`](05_ceph_cluster_recovery.md)
- **目標檢查點**：`snap-stage5`（以 `--reuse` 更新 4 台 VM 與 6 顆 OSD Volume）

> **白話一句話（為什麼保留 `/var/lib/rook` 就能「免工具原盤復活」，甚至 App 不用刪 Pod 就會自動好？）**：
> 階段 5 就像「店長與服務生（`rook-ceph` Namespace 內的 Pod）集體消失，但收銀機帳本（`/var/lib/rook/mon-*`）與冷凍庫（6 顆 OSD 裸碟）都還留在原本的三張桌子上」。只要把店名金鑰（`rook-ceph-mon`）與**原本的座位表（`rook-ceph-mon-endpoints` `mapping`）**交還給新 Operator，MON/OSD/`myfs` 就會直接原盤復位；又因 Host Network 的 MON IP 與 FSID 完全不變，Linux Kernel `libceph` 會自動續約 `mds0 caps`，讓存續中的 `app-cephfs-demo` 與 `/mnt/app-pv` 免重建自動恢復讀寫。

### 本階段核心驗證項目
1. **外部備份清理驗證（`rookceph-lab-juju`）**：於 `~/rookceph-stage2-backup/` 補齊 `01-cluster.yaml`、`02-filesystem.yaml`，並產出移除 `uid`/`resourceVersion`/`ownerReferences` 的 `rook-ceph-mon-clean.yaml` 與 `rook-ceph-mon-endpoints-clean.yaml`。
2. **模擬「僅 Ceph 服務損毀」與捕捉真實錯誤**：停用 Operator/CSI 並 `patch finalizers` 移除 `rook-ceph` Namespace（不觸發硬碟 wipe 且不動 `/var/lib/rook` 與 `default` `app-cephfs-demo`/`app-cephfs-pvc`），實測捕捉 `:8080` 超時（exit `28`）、`/mnt/app-pv` 阻塞（exit `124`）、`rook-dashboard-pf` 自動重啟及 `libceph socket closed` 核心訊息。
3. **原盤快速重建與避坑驗證**：套用 CRDs/Common/CSI/Operator → 同時注入 `rook-ceph-mon-clean.yaml` 與 `rook-ceph-mon-endpoints-clean.yaml`（鎖定 `a→k8s-2`、`b→k8s-1`、`c→k8s-3` 避免誤建空白 `store.db`）→ 套用 `01-cluster.yaml` 與 `02-filesystem.yaml`；驗證**免 `ceph-monstore-tool` 與 `cephfs-data-scan`** 直接恢復 `HEALTH_OK`（Dashboard `Cluster ID` 與 `ceph status` 維持原 `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`），且 `rook-dashboard-pf.service`（`:8443`）自動恢復並通過 `/api/auth` `201` 登入。
4. **App 免重啟自動恢復實測與計時**：實測不刪 `app-cephfs-demo` Pod 且不重掛 `/mnt/app-pv` 皆於數秒內透過 `mds0 caps renewed` 自動復原讀回全部 3 份檔案；實測標準復原耗時 **3 分 19 秒**（`199s`）、含排錯總耗時 **6 分 03 秒**（`363s`）。
5. **更新 `snap-stage5` 與全套自動化驗收**：卸載 `/mnt/app-pv` 後以 `--reuse` 更新 4 台 VM 與 6 顆 OSD 卷的 `snap-stage5` 並重掛供查驗，`./scripts/rookceph_lab.sh verify all` 實測 **`PASS=23 FAIL=0`**。

### 架構圖與復原流程圖 5：僅 Ceph 服務損毀、保留 `/var/lib/rook` 與 App 之原盤快速恢復拓撲

![階段 5 架構圖](assets/stage5_arch.svg)

![階段 5 前半段流程圖：災難前備份、Ceph 服務刪除與故障捕捉](assets/stage5_flow_failure.svg)

![階段 5 後半段流程圖：成對憑證還原、App 自動修復與計時驗收](assets/stage5_flow_recovery.svg)

---

## 階段 6：Commvault 11.44 POC 流程手冊（尚未實作）

- **詳細 POC 流程手冊**：[`06_commvault_poc_architecture.md`](06_commvault_poc_architecture.md)
- **目前狀態**：**Commvault 11.44 POC 流程手冊（尚未於本實驗室實作 — 交付 Commvault 工程師對接客戶開發環境 K8s 執行）**

> **白話一句話（為什麼在手動作完 DR 備份後，還需要規劃階段 6 的 Commvault POC？）**：
> 把 `FSID` 與 `Secret` 抄寫在 `rookceph-lab-juju` 雖然能在實驗室救回資料，但企業生產環境需要自動排程、應用一致性保護（`kscripts/` Pre/Post Hook），以及透過單機 All-in-One（`CommServe` + `MediaAgent` + `Backup Gateway（K8s Access Node）` + `Linux File System Agent`）把 CephFS 與 `PV` 裡的真實資料送離儲存叢集至獨立 `Disk Library`，才能同時涵蓋檔案級誤刪、無狀態/有狀態應用與整個 `rook-ceph` 控制平面還原。

### 本階段核心驗證與 POC 驗收項目
1. **All-in-One 建置與客戶 K8s 連線**：於單一 Linux 主機部署 `CommServe`、`MediaAgent`（本機 `Disk Library`）、`Backup Gateway（K8s Access Node）` 與 `Linux File System Agent`，以 `ServiceAccount` Token 納管客戶開發環境 K8s 叢集。
2. **驗收 1（`Backup Gateway（K8s Access Node）` + CephFS + FS Agent）**：安裝 `ceph-common` 以 `mount -t ceph` 直掛 CephFS Subvolume，透過 Linux File System Agent 完成檔案備份；並保留原 CephFS 檔案不覆蓋，還原至指定還原目錄 `/mnt/cv-cephfs-restore`（可對應掛載至 **還原專用 Namespace（`poc-restore-ns`）** 之驗證 PVC/Pod）比對 `sha256sum` 一致性。
3. **驗收 2（無狀態 Application + Ceph CSI Snapshot）**：透過 `Application Group` 結合 `csi-cephfsplugin-snapclass` 拍攝快照，由暫時 Worker Pod 將 YAML 與 PV 資料外送至 `Disk Library`；保留原 `default` Namespace 不異動，透過 **Out-of-Place Restore** 還原至 **還原專用 Namespace（`poc-restore-ns`）** 驗證全量還原與雜湊一致性。
4. **驗收 3（有狀態 Application PostgreSQL 一致性備份）**：依 Commvault `11.44` 官方規範於 `Backup Gateway（K8s Access Node）` `kscripts/` 配置成對 `{prescript,postscript}`（`CHECKPOINT; pg_backup_start` / `pg_backup_stop`），保留原 `postgres-poc` Namespace 透過 **Out-of-Place Restore** 還原至 **還原專用 Namespace（`poc-restore-ns`）** 驗證應用一致性備份還原（並對照 `Application-Aware Sidecar` 模式）。
5. **驗收 4（`rook-ceph` Namespace 備份還原 Ceph Cluster）**：借鏡階段 5 實測順序，嚴格遵循「CRDs/Operator → `rook-ceph-mon` + `rook-ceph-mon-endpoints` 成對先還原 → `CephCluster` + `CephFilesystem`」恢復 `HEALTH_OK` 與原 `Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`（以客戶實際叢集備份前擷取之 `FSID` 為準）。

### 架構圖與流程圖 6：Commvault 11.44 All-in-One 對接客戶 K8s 拓撲與 4 大驗收情境流程

![階段 6 架構圖](assets/stage6_arch.svg)

![階段 6 驗收 1 流程圖：Backup Gateway（K8s Access Node）+ CephFS + File System Agent 檔案備份還原](assets/stage6_flow_uc1_fs.svg)

![階段 6 驗收 2 流程圖：無狀態 Application + Ceph CSI Snapshot 備份還原](assets/stage6_flow_uc2_app_snap.svg)

![階段 6 驗收 3 流程圖：有狀態 Application（PostgreSQL）備份還原](assets/stage6_flow_uc3_postgres.svg)

![階段 6 驗收 4 流程圖：透過 Commvault Namespace 備份還原 Ceph Cluster](assets/stage6_flow_uc4_ceph_dr.svg)

---

## 階段 7：全節點 OS 重建之終極災難還原（K8s Node 全毀、僅 6 顆硬碟存活）

- **詳細操作指南**：[`07_full_node_rebuild_dr.md`](07_full_node_rebuild_dr.md)
- **目標檢查點**：實機檢查點 `snap-stage5`（原階段 5 重編為階段 7，階段 7 測試期間於 `juju` ＋ `k8s-dr-1..3` 建立 `snap-stage5`；驗證後測試機已清除 `k8s-dr-1..3` 並還原回 `snap-stage4` 重測完成新版階段 5，目前實機維持運行 `juju` ＋ `k8s-1..3` 與新版 `snap-stage5`）

> **白話一句話（K8s 三台 VM 全毀了，為什麼資料還能一字不漏救回來？）**：
> 這就像「點餐電腦與點菜本（K8s 3 台 VM 的 `30GB` 系統碟與 `etcd`）全部燒毀，但地下室 6 座獨立冷凍庫（`btrfs-pool` 上的 6 顆 `6GB` OSD 裸碟）完好無缺」。只要提前把「冷凍庫身分證（`FSID`）與大門鑰匙（`rook-ceph-mon` Secret）」抄寫在餐廳對面的備份亭（`rookceph-lab-juju`），等新電腦（3 台新 K8s VM）架好、接回 6 座冷凍庫、插回舊鑰匙，就能直接認主營業，把階段 3 的資料完整救回。

### 本階段核心驗證項目
1. **災難前外部備份（`rookceph-lab-juju`）**：建立 `~/rookceph-dr-backup/`，匯出原叢集 `FSID`（`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）、`rook-ceph-mon.json`、`rook-ceph-admin-keyring.yaml`、`rook-csi-cephfs-node.yaml`、`rook-ceph-mon-endpoints.yaml`、`01-cluster.yaml`、`02-filesystem.yaml`、`03-storageclass-cephfs.yaml`、舊 `kube-system` UID 與階段 3 `PV`/`PVC` 清冊。
2. **卸載裸碟停用舊機並捕捉 Juju 斷線錯誤**：於 LXD 宿主機對舊 `k8s-1..3` 執行 `lxc stop --force` 關機封存（保留 `snap-stage1`～`snap-stage4`）並以 `lxc config device remove` 安全卸載 6 顆 `6GB` 裸碟（`USED BY = 0`），隨後於 `rookceph-lab-juju` 捕捉 `No route to host` 與 `mount error: no mds (Metadata Server) is up` 並以 `umount -l` 清理。
3. **Juju `k8s-dr` 建置新叢集、掛回裸碟並捕捉無 PV 錯誤**：於實機測試階段新建 3 台雙網卡 `30GB` VM（`rookceph-lab-k8s-dr-1..3`，`2 vCPU / 3GiB RAM`），於 Juju `k8s-dr` 模型部署 K8s 1.35（`~/.kube/rookceph-dr.yaml`）、掛回 6 顆存活裸碟，並先行部署 `app-cephfs-pvc-dr` / `app-cephfs-demo-dr` 捕捉 `unbound immediate PersistentVolumeClaims. not found`。
4. **反面教材與標準 DR 接管救回資料**：先實測「未還原 Secret 誤用新 FSID」證明 Rook `osd-prepare` 主動跳過 `ceph_bluestore` 不洗資料；再注入原 `rook-ceph-mon` Secret，透過 `ceph-objectstore-tool` / `ceph-monstore-tool rebuild` 重建 MON `store.db`、`ceph fs new --force` ＋ `cephfs-data-scan` 恢復 `myfs` 目錄樹，並以 `staticVolume: "true"` 靜態 `pv-cephfs-dr` 救回 `hello-rookceph.txt`、`app-time.txt` 與 `from-juju-vm.txt`（Pod 與 Juju VM 雙重驗證通過）。
5. **建立階段 7 `snap-stage5` 與實測時間指標**：先卸載 `/mnt/app-pv` 再對當時活動 4 台 VM（`juju` + `k8s-dr-1..3`）與 6 顆 OSD 卷建立階段 7 驗收快照 `snap-stage5`（重掛 `/mnt/app-pv` 並完成 `verify all` `PASS=21 FAIL=0` 紀錄後，測試機已清除 `k8s-dr-1..3` 並還原回 `snap-stage4` 重測完成新版階段 5）；實測 **`time-dr-lab` = 72 分 21 秒**（含試錯與清理）、**`time-recovery` = 23 分 52 秒**（標準復原分段加總，含 12 分 12 秒 K8s 重建與 11 分 40 秒純儲存層＋App 復原）。

### 架構圖與災難復原流程圖 7：K8s 全毀、裸碟存活、重建接管與外部備份注入之完整災難復原（DR）拓撲

![階段 7 架構圖](assets/stage7_arch.svg)

![階段 7 流程圖（上）：全節點毀損模擬、App 失敗與未還原 Secret 反面教材](assets/stage7_flow_disaster_negtest.svg)

![階段 7 流程圖（下）：底層 MON / CephFS 重建與靜態 PV 救回資料](assets/stage7_flow_deep_recovery.svg)

---

## 階段 8：Commvault 11.44 POC — K8s 全節點損壞重建之終極災難還原（尚未實作）

- **詳細 POC 流程手冊**：[`08_commvault_full_node_rebuild_poc.md`](08_commvault_full_node_rebuild_poc.md)
- **目前狀態**：**架構與 POC 設計文件（尚未於本實驗室實作 — 承接階段 7 原理，交付 Commvault 工程師對接客戶全節點損壞重建情境執行）**

> **白話一句話（為什麼承接階段 7 還需要階段 8 的 Commvault Namespace 備份？）**：
> 階段 6 驗收 4 假設原 K8s Node 與 `/var/lib/rook` 仍活著；但當遭遇**整座 K8s 叢集節點損壞換新、`/var/lib/rook` 完全清空**時，光靠 Commvault 還原 K8s YAML 物件無法讓空白的 MON 直接啟動。此時必須結合 **Commvault `rook-ceph` Namespace 備份資產**（提供原 `FSID` 的 `rook-ceph-mon` Secret、`ConfigMap`、`CephCluster`/`CephFilesystem` YAML 與原 `PV` `subvolumePath` 清單）以及 **階段 7 驗證過的底層重組手術**（`ceph-objectstore-tool` / `ceph-monstore-tool rebuild` ＋ `ceph fs new --force` ＋ `cephfs-data-scan`），才能讓新 K8s 叢集無縫接管存活的 6 顆舊 OSD 裸碟並透過靜態 PV 救回資料。

### 本階段核心驗證與 POC 驗收項目
1. **確認 Commvault `AG-RookCeph-ControlPlane` 備份清冊**：透過 `Backup Gateway（K8s Access Node）` 於 Command Center 以 **Application manifests** 匯出並檢核 `rook-ceph-mon`（原 `Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）、`rook-ceph-admin-keyring`、`rook-csi-cephfs-node`、`rook-ceph-mon-endpoints`、`CephCluster`、`CephFilesystem`、`StorageClass` 與原 `PV` YAML（含 `subvolumePath`）。
2. **全節點換新、掛回 6 顆舊 OSD 裸碟與新叢集納管**：確認新 K8s 節點 `/var/lib/rook` 為空、記錄新 `kube-system` UID，唯讀驗證 6 顆存活 OSD 裸碟保留 `ceph_bluestore` 與原 `FSID`（零格式化），並於 Command Center 透過 `Backup Gateway（K8s Access Node）` 納管新叢集（`customer-dr-k8s`）。
3. **分階段還原 `rook-ceph` Namespace 與確認 `epoch 14 vs 38`**：清理備份 YAML 動態欄位並嚴格依序套用（`CRDs/Operator` → `Secret + ConfigMap` → `CephCluster`），實證原 `FSID` 成功配對 6 顆舊 OSD，並觀察因 `/var/lib/rook` 為空產生的 `epoch 14 vs 38` 現象。
4. **重建 MON `store.db` 達到 `HEALTH_OK`**：承接階段 7 原理，跨 3 節點對 6 顆 OSD 執行 `ceph-objectstore-tool --op update-mon-db` 並以 `ceph-monstore-tool rebuild` 重建完整 `store.db`，經單節點 `mon-a` 引導並擴回 `3 MON + 6 OSD` `HEALTH_OK`。
5. **恢復 `myfs` 並於 `poc-restore-ns` 靜態 PV 讀出舊資料**：執行 `ceph fs new --force` ＋ `cephfs-data-scan` 恢復 `myfs` 目錄樹，依 Commvault 備份出的原 `PV` `subvolumePath` 建立 `staticVolume: "true"` 靜態 `PV`，於還原專用 Namespace `poc-restore-ns` 啟動驗證 Pod 讀回完整舊資料。
6. **Cluster ID（`FSID`）前後比對驗收**：比對舊/新 `kube-system` UID 與還原前後 Ceph `Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`，證實控制平面換新而底層 `FSID` 與資料 100% 沿用。

### 架構圖與流程圖 8：Commvault `rook-ceph` Namespace 備份結合階段 7 重建機制之全節點 DR 拓撲

![階段 8 架構圖](assets/stage8_arch.svg)

![階段 8 流程圖（上）：災難模擬、新 K8s 納管與 Commvault Namespace 分階段還原](assets/stage8_flow_disaster_restore_ns.svg)

![階段 8 流程圖（下）：MON store.db 重建、CephFS 掃描與靜態 PV 還原驗證](assets/stage8_flow_deep_rebuild.svg)

---

## 彙整檢查點與實作守則總表

所有實驗室資源與快照狀態皆建議搭配專案自動化腳本 [`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh) 統一管理。

### 1. 檢查點生命週期與階段指南對照表

| 階段 | 對應實戰指南 | 檢查點快照名稱 | 基準 Cluster ID（`FSID`） / 涵蓋範圍 | 腳本快速指令 |
| :---: | :--- | :--- | :--- | :--- |
| 01 | [`01_lxd_canonical_k8s.md`](01_lxd_canonical_k8s.md) | `snap-stage1` | —（4 台 `rookceph-lab-*` VM Root Disk） | `./scripts/rookceph_lab.sh checkpoint stage1` |
| 02 | [`02_rook_ceph_deployment.md`](02_rook_ceph_deployment.md) | `snap-stage2` | **`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**（創始基準：4 台 VM ＋ 6 顆 OSD Volume） | `./scripts/rookceph_lab.sh checkpoint stage2` |
| 03 | [`03_app_dynamic_pv_and_snapshot.md`](03_app_dynamic_pv_and_snapshot.md) | `snap-stage3` | **`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**（4 台 VM ＋ 6 顆 OSD Volume，動態 PV 與 CSI Snapshot） | `./scripts/rookceph_lab.sh checkpoint stage3`（另依階段 3 同步快照 6 顆 OSD Volume） |
| 04 | [`04_juju_vm_cephfs_mount.md`](04_juju_vm_cephfs_mount.md) | `snap-stage4` | **`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**（4 台 VM ＋ 6 顆 OSD Volume，外部 `mount.ceph` 驗證） | `./scripts/rookceph_lab.sh checkpoint stage4`（另同步快照 6 顆 OSD Volume） |
| 05 | [`05_ceph_cluster_recovery.md`](05_ceph_cluster_recovery.md) | `snap-stage5` | **`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**（原 4 台 VM ＋ 6 顆 OSD Volume 原盤復位後 `--reuse` 建立） | `./scripts/rookceph_lab.sh checkpoint stage5 --reuse` |
| 06 | [`06_commvault_poc_architecture.md`](06_commvault_poc_architecture.md) | — | **`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**（Commvault 11.44 POC 流程手冊：All-in-One 對接客戶 K8s 4 大驗收情境，驗收 1～3 皆還原至 `poc-restore-ns`；**尚未實作**） | — |
| 07 | [`07_full_node_rebuild_dr.md`](07_full_node_rebuild_dr.md) | `snap-stage5` | **`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**（階段 7 測試時由新 K8s `f3540444-...` 沿用原 Ceph FSID 接管 6 顆 OSD 卷；驗證後已清除 `k8s-dr-1..3` 並還原 `snap-stage4` 重測完成新版階段 5） | `./scripts/rookceph_lab.sh checkpoint stage5` |
| 08 | [`08_commvault_full_node_rebuild_poc.md`](08_commvault_full_node_rebuild_poc.md) | — | **`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**（Commvault 11.44 POC：承接階段 7 原理＋`rook-ceph` Namespace 備份接管 6 顆 OSD 裸碟，於 `poc-restore-ns` 靜態 PV 還原；**架構與 POC 設計文件，尚未實作**） | — |

### 2. `scripts/rookceph_lab.sh` 常用指令總表

> **重要提醒**：`rookceph_lab.sh` 的 `checkpoint` / `restore` 子命令主要針對 4 台 `^rookceph-lab-` VM 執行批次快照與回滾；當已進入階段 2（掛載 6 顆 OSD Volume）後，若需完整回滾 Ceph 資料時間點，請依 [`02_rook_ceph_deployment.md`](02_rook_ceph_deployment.md) 第 5 章同步檢查並還原 6 顆 `rookceph-lab-osd-*` Block Volume 的同名快照。此外，腳本內的 `verify <1|2|3|4|5|7|all>` 檢查步驟依序對應：`1` 查 LXD 與雙網、`2` 查 K8s 3 節點、`3` 查 Rook 與 `CephCluster`、`4` 查 CephFS / `StorageClass` / App PVC、`5` 查階段 5 原盤復原與 `snap-stage5`、`7` 查階段 7 `k8s-dr` 靜態 PV/PVC 與 `snap-stage5`（階段 6 與 8 為 Commvault POC 設計手冊，未納入腳本驗證），使用時請對照腳本輸出摘要。

| 操作目的 | 指令格式 | 行為與安全特性 |
| :--- | :--- | :--- |
| 檢視資源與快照狀態 | `./scripts/rookceph_lab.sh status` | 唯讀列出所有符合 `^rookceph-lab-` 的 VM、`btrfs-pool` custom volumes、LXD 網路（排除 `lxdbr0`）與既有快照 |
| 建立階段檢查點 | `./scripts/rookceph_lab.sh checkpoint <stage>` | 檢查 4 台 VM 皆無同名衝突後建立 `snap-<stage>` 快照 |
| 還原至指定檢查點 | `./scripts/rookceph_lab.sh restore <stage>` | 預檢 4 台 VM 皆具備 `snap-<stage>` 後執行一致還原（不會刪除其他資源） |
| 執行唯讀健康檢查 | `./scripts/rookceph_lab.sh verify <1\|2\|3\|4\|5\|7\|all>` | 輸出 `[PASS]` / `[FAIL]` 紅綠燈總結報告，**預設保留實驗環境不自動刪除**（`all` 依目前 kubeconfig 自動選用階段 5 或階段 7） |
| 安全清理全數實驗資源 | `./scripts/rookceph_lab.sh --cleanup --yes` | 須同時提供 `--cleanup` 與 `--yes` 雙重確認，且僅移除符合 `^rookceph-lab-` 前綴之 VM、Volume 與網路 |

### 3. 實作與隔離安全紅線（依 `AGENTS.md` 第 8 節）

1. **強制前綴隔離（`^rookceph-lab-`）**：所有手動或腳本操作之 VM、Block Volume 與獨立網路名稱一律必須以 `rookceph-lab-` 開頭。`rookceph_lab.sh` 內建 `assert_prefix_guard`，遇到非此前綴資源會直接中止。
2. **嚴禁觸碰 `lxdbr0` 與既有環境**：`lxdbr0` 為宿主機共用預設橋接網路，清理與網卡調整時僅可刪除 `rookceph-lab-cn`，**嚴禁**修改或刪除 `lxdbr0`、宿主機既有 VM／容器或其他儲存池磁碟。
3. **階段 7 銷毀／隔離前雙重確認**：對舊 K8s VM 執行關機或刪除前，務必先確認已完成 6 顆 OSD 裸碟的 `lxc config device remove` 卸載、於 `rookceph-lab-juju` 備份 `FSID` 與 `rook-ceph-mon` Secret，且宿主機已存在 `snap-stage4` 檢查點。
4. **實機驗證誠實原則**：本模組階段 1 至階段 5、階段 7（原階段 5 重編）與 `rookceph_lab.sh verify all` 皆已完成實機端到端驗證（階段 5 環境 `PASS=23 FAIL=0`、階段 7 `k8s-dr` 環境 `PASS=21 FAIL=0`），所有終端輸出與耗時指標均來自測試機真實紀錄；階段 7 測試用 `rookceph-lab-k8s-dr-1..3` 已於實機清除並還原回 `snap-stage4` 重測完成新版階段 5，目前實機維持 4 台 VM（`rookceph-lab-juju` ＋ `rookceph-lab-k8s-1..3`）運行於新版 `snap-stage5`；階段 6 與階段 8 為尚未實作之架構與 POC 設計文件。
