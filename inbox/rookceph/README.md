# Rook-Ceph on Canonical Kubernetes 實戰實驗室（`rookceph/`）

> **驗證狀態聲明**：本模組採用 **八階段架構**——**階段 1（[`01_lxd_canonical_k8s.md`](01_lxd_canonical_k8s.md)）、階段 2（[`02_rook_ceph_deployment.md`](02_rook_ceph_deployment.md)）、階段 3（[`03_app_dynamic_pv_and_snapshot.md`](03_app_dynamic_pv_and_snapshot.md)）、階段 4（[`04_juju_vm_cephfs_mount.md`](04_juju_vm_cephfs_mount.md)）、階段 5（[`05_ceph_cluster_recovery.md`](05_ceph_cluster_recovery.md)）與階段 7（[`07_full_node_rebuild_dr.md`](07_full_node_rebuild_dr.md)，原階段 5 重編）** 以及 [`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh)（階段 5 環境實測 `PASS=23 FAIL=0`；階段 7 `k8s-dr` 環境實測 `PASS=21 FAIL=0`）皆已完成實機端到端驗證，並建立 `snap-stage1`～`snap-stage5` 檢查點。**階段 6（[`06_commvault_poc_architecture.md`](06_commvault_poc_architecture.md)）與階段 8（[`08_commvault_full_node_rebuild_poc.md`](08_commvault_full_node_rebuild_poc.md)）為 Commvault `11.44` POC 架構與流程設計手冊（尚未於本實驗室實作 — 交付 Commvault 工程師對接客戶開發／災難演練環境執行）**。
> **實機環境現況**：階段 7 測試建立之 `rookceph-lab-k8s-dr-1..3` 已於實機清除，測試機已還原回 `snap-stage4` 並重測完成新版階段 5；目前實機停留在新版 `snap-stage5`（4 台活動 VM `rookceph-lab-juju` ＋ `rookceph-lab-k8s-1..3` 運行中，6 顆 OSD 卷皆已更新 `snap-stage5`）。

---

## 1. 核心主題

本目錄專注於在 **LXD（`btrfs-pool`）** 虛擬機基礎設施上，透過 **Canonical Juju 3.6** 部署 **Canonical Kubernetes（`k8s` Charm `1.35/stable`）** 三節點叢集，並以八階段實戰架構建置、驗證與演練 **Rook-Ceph** 分散式儲存系統（涵蓋 CephFS 共享檔案系統、Dashboard 監控、CSI 原生快照、跨節點故障重建／全毀 DR，以及對接 Commvault `11.44` 企業備份 POC 設計）。

---

## 2. 職責邊界

### 涵蓋範圍
- **八階段實驗室與 POC 設計**：`01`～`05`、`07` 涵蓋從 LXD 雙網卡 VM、`btrfs-pool`、Juju K8s 1.35、Rook-Ceph 分步部署、動態 PV/Snapshot、外部 `mount.ceph` 直連、控制平面快速原盤重建到全節點重建 DR 的實機驗證；`06` 與 `08` 則涵蓋 Commvault `11.44` POC 架構設計（尚未實作）。
- **Rook-Ceph 內部元件剖析**：CRDs、Ceph-CSI Operator、Rook Operator、`CephCluster`、`CephFilesystem`、Toolbox，以及 Kubernetes `ConfigMap` / `Secret`（`Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）運作機制。
- **自動化驗證與隔離治理**：維護具備 `status`、`checkpoint`、`restore`、`verify` 與 `--cleanup --yes` 之 [`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh)，確保測試資源與檢查點快照可重複建置與安全清理。

### 排除範圍
- LXD 基礎指令、Storage Pool 建立與一般網路／叢集原理（歸屬 [`../LXD/README.md`](../LXD/README.md)）。
- Juju CLI 通用安裝、Model 管理與基礎教學（歸屬 [`../Juju/README.md`](../Juju/README.md)）。

---

## 3. 實驗室環境規格與資源隔離規範

### 3.1 硬體、儲存與雙網路拓撲

| 角色 | 資源名稱（前綴 `rookceph-lab-`） | 數量 | CPU / RAM | Root Disk（`btrfs-pool`） | 額外 OSD 裸碟（`btrfs-pool` Block Volume） | 網路介面 | 用途 |
| :--- | :--- | :---: | :---: | :---: | :---: | :--- | :--- |
| Juju 主控台 VM | `rookceph-lab-juju` | 1 | `2 vCPU` / `2GiB` | `15GB` | — | `eth0`（`lxdbr0`） | 承載 Juju Controller 與階段 4 CephFS 客端掛載 |
| K8s 叢集節點 VM | `rookceph-lab-k8s-1` ~ `3` | 3 | `4 vCPU` / `3GiB` | `30GB` / 台 | 每台 2 顆 `6GB`（共 6 顆，合計 `36GB`） | `eth0`（`lxdbr0`）+ `eth1`（`rookceph-lab-cn`） | 執行 Canonical K8s 1.35 與 Rook-Ceph 雙網卡叢集 |

- **雙網路流量分離（`CephCluster.spec.network.provider: host`）**：
  - **Public Network（`lxdbr0`，`10.28.93.0/24`）**：沿用既有橋接網路，承載 K8s 控制平面、Ceph Mon/Mgr/Client、CSI 與階段 4 `rookceph-lab-juju` CephFS 掛載流量。
  - **Ceph Data / Cluster Network（`rookceph-lab-cn`，`10.99.0.0/24`）**：獨立 LXD bridge（`ipv4.nat=false`、`ipv6.address=none`），掛載於 `rookceph-lab-k8s-1..3` 第二張網卡（`eth1` / `enp6s0`），專門承載 OSD 資料複寫與同步流量。

### 3.2 隔離與清理紅線（依 `AGENTS.md` 第 8 節）
- **專屬資源前綴**：`rookceph-lab-`（`btrfs-pool` 承載 VM Root Disk 與 OSD Volume）
  - 基準叢集識別：`Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`（貫穿階段 2～8 跨階段驗收）
  - 虛擬機：`rookceph-lab-juju`、`rookceph-lab-k8s-1`、`rookceph-lab-k8s-2`、`rookceph-lab-k8s-3`（階段 7 測試用 `rookceph-lab-k8s-dr-1..3` 已於驗證後清除）
  - OSD 區塊卷：`rookceph-lab-osd-1a`、`rookceph-lab-osd-1b`、`rookceph-lab-osd-2a`、`rookceph-lab-osd-2b`、`rookceph-lab-osd-3a`、`rookceph-lab-osd-3b`
  - 專屬網路：`rookceph-lab-cn`（Public 網路沿用既有 `lxdbr0`，清理時嚴禁觸碰 `lxdbr0`）
- **檢查點快照命名**：`snap-stage1`、`snap-stage2`、`snap-stage3`、`snap-stage4`、`snap-stage5`
- **安全清理限制**：任何清理指令或腳本僅能比對並移除符合 `^rookceph-lab-` 前綴之 VM、儲存卷與 LXD 網路，**嚴禁**影響宿主機其他專案實例、磁碟或 `lxdbr0`；執行 `scripts/rookceph_lab.sh --cleanup --yes` 需雙重確認旗標。
- **驗證腳本路徑**：[`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh)（支援 `status`、`verify`、`checkpoint`、`restore` 與 `--cleanup --yes`）。

---

## 4. 主要檔案清單

### 4.1 總指南與八階段實戰指南（階段 1–5、7 已實測；階段 6、8 為 POC 設計）

| 階段 | 檔案名稱 | 核心內容 | 目前狀態 |
| :---: | :--- | :--- | :--- |
| 總覽 | [`00_MASTER_GUIDE.md`](00_MASTER_GUIDE.md) | **實驗室總指南與入口**：全環境規格表、漸進式 SVG 架構演進圖與各階段流程圖（[`assets/`](assets)）、階段核心驗證對照與 `rookceph_lab.sh` 檢查點／隔離守則總表 | **已對齊重組架構** |
| 01 | [`01_lxd_canonical_k8s.md`](01_lxd_canonical_k8s.md) | 確認 `btrfs-pool`、建立 `rookceph-lab-cn` 雙網路、建置 `rookceph-lab-juju`（`2GiB` / `15GB`）與 3 台雙網卡 K8s VM（各 `3GiB` / `30GB`）、於 `rookceph-lab-juju` 透過 Juju 部署 `k8s` (`1.35/stable`)、設定 `kubectl`/`helm`、建立 `snap-stage1` | **已完成實機驗證**（`snap-stage1` 已建立，詳見指南驗證日誌） |
| 02 | [`02_rook_ceph_deployment.md`](02_rook_ceph_deployment.md) | 掛載 6 顆 `6GB` 裸碟（`36GB`）、逐步部署 Rook-Ceph（`crds` → `common` → `csi-operator` → `operator` → `01-cluster.yaml` → `02-filesystem.yaml` → `toolbox` → `Dashboard`）、驗證雙網卡分離（`ip addr` / `ceph config dump`）與介面/磁碟/ConfigMap/Secret、建立 `snap-stage2` | **已完成實機驗證**（`HEALTH_OK`、`snap-stage2` 已建立，詳見指南驗證日誌） |
| 03 | [`03_app_dynamic_pv_and_snapshot.md`](03_app_dynamic_pv_and_snapshot.md) | 建立 `rook-cephfs` `StorageClass`、部署 `python:3.12-alpine` 輕量互動 Web App 動態配置 `RWX` `PV` 並支援瀏覽器寫入測試檔、安裝 `external-snapshotter`（`v8.6.0`）與 `csi-cephfsplugin-snapclass` 實測 `VolumeSnapshot` 拍照 → 模擬誤刪 → 還原新 `PVC` 驗證、建立 `snap-stage3` | **已完成實機驗證**（`snap-stage3` 已建立，詳見指南驗證日誌） |
| 04 | [`04_juju_vm_cephfs_mount.md`](04_juju_vm_cephfs_mount.md) | 從 `PV` 反查 CephFS `subvolumePath`、`FSID` 與 `rook-csi-cephfs-node`（`keyType: aes`）憑證、於 K8s 外部的 `rookceph-lab-juju` 安裝 `ceph-common` 並透過 `lxdbr0` 執行 `mount -t ceph` 跨界讀寫階段 3 資料、建立 4 台 VM ＋ 6 顆 OSD `snap-stage4` | **已完成實機驗證**（`snap-stage4` 已建立，並保留 `/mnt/app-pv` 掛載供查驗，詳見指南驗證日誌） |
| 05 | [`05_ceph_cluster_recovery.md`](05_ceph_cluster_recovery.md) | 保留 3 台 `k8s-1..3`、`/var/lib/rook/mon-*`、6 顆裸碟與 `app-cephfs-demo`/`app-cephfs-pvc` 刪除 `rook-ceph` 服務並捕捉 `:8080` 超時與 `/mnt/app-pv` 阻塞錯誤；由 `rookceph-lab-juju` 注入 `rook-ceph-mon-clean.yaml` 與 `rook-ceph-mon-endpoints-clean.yaml` 原盤重建 `HEALTH_OK`（免 `monstore-tool`/`data-scan`），實證 `app-cephfs-demo` 與 `/mnt/app-pv` 免重建自動修復（標準復原 `3 分 19 秒`／含排錯 `6 分 03 秒`），並以 `--reuse` 更新 `snap-stage5` | **已完成實機驗證**（`HEALTH_OK`、`PASS=23 FAIL=0`、`snap-stage5` 已更新，詳見指南驗證日誌） |
| 06 | [`06_commvault_poc_architecture.md`](06_commvault_poc_architecture.md) | **Commvault 11.44 POC 流程手冊（接軌客戶 K8s 開發環境）**：以單機 All-in-One（`CommServe` + `MediaAgent` + `Backup Gateway（K8s Access Node）` + `Linux File System Agent`）對接客戶 K8s 叢集，涵蓋 **4 大驗收情境**（1. `Backup Gateway（K8s Access Node）` + CephFS `mount -t ceph` + FS Agent；2. 無狀態 App + CSI Snapshot Worker；3. PostgreSQL `kscripts/` 成對 Hook 一致性備份，驗收 1～3 皆還原至 `poc-restore-ns`；4. 借鏡階段 5 順序還原 `rook-ceph` Namespace 接回原叢集 `Cluster ID (FSID): 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`） | **POC 流程手冊（尚未實作 — 交付 Commvault 工程師執行 POC）** |
| 07 | [`07_full_node_rebuild_dr.md`](07_full_node_rebuild_dr.md) | **全節點 OS 重建之終極災難還原**（原階段 5）：於 `rookceph-lab-juju` 完成外部 DR 備份、卸載 6 顆 `6GB` 裸碟並停用舊 `k8s-1..3`（保留 `snap-stage1..4`）與捕捉 Juju 斷線錯誤、新建 `k8s-dr-1..3` 接管 6 顆 OSD 救回全部資料、紀錄實測時間（`time-recovery` `23 分 52 秒`／`time-dr-lab` `72 分 21 秒`）並建立階段 7 `snap-stage5` | **已完成實機驗證**（`HEALTH_OK`、`PASS=21 FAIL=0`；驗證後已清除 `k8s-dr-1..3` 並還原 `snap-stage4` 重測階段 5） |
| 08 | [`08_commvault_full_node_rebuild_poc.md`](08_commvault_full_node_rebuild_poc.md) | **Commvault 11.44 POC — K8s 全節點損壞重建之終極災難還原**：承接階段 7 原理並結合 Commvault `AG-RookCeph-ControlPlane` 與原 `PV` 清單備份，在全節點換新、`/var/lib/rook` 清空下，由 `Backup Gateway（K8s Access Node）` 匯出 Manifests 分階段還原 `rook-ceph` Namespace（`epoch 14 vs 38`）、以 `ceph-objectstore-tool` / `ceph-monstore-tool rebuild` 重建 MON `store.db`、`ceph fs new --force` + `cephfs-data-scan` 恢復 `myfs`，並於 `poc-restore-ns` 建立 `staticVolume: "true"` 靜態 PV 讀出完整舊資料 | **架構與 POC 設計文件，尚未實作**（承接階段 7 原理，交付 Commvault 工程師執行 POC） |

### 4.2 Manifests 與自動化腳本清單

| 路徑 | 用途 | 目前狀態 |
| :--- | :--- | :--- |
| [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml) | `CephCluster` 宣告檔（3 Mon、2 Mgr、Dashboard SSL、`provider: host` 雙網路分離、`keyType: aes`、3GiB VM 低記憶體調校、自動納管所有裸碟） | **已完成實機驗證** |
| [`manifests/02-filesystem.yaml`](manifests/02-filesystem.yaml) | `CephFilesystem` (`myfs`) 與 `CephFilesystemSubVolumeGroup` (`myfs-csi`) 宣告檔（3 副本 `host` 故障域、1 Active + 1 Standby MDS） | **已完成實機驗證** |
| [`manifests/03-storageclass-cephfs.yaml`](manifests/03-storageclass-cephfs.yaml) | CephFS `StorageClass` 宣告檔（供階段 3 使用） | **已完成實機驗證** |
| [`manifests/04-volumesnapshotclass-cephfs.yaml`](manifests/04-volumesnapshotclass-cephfs.yaml) | CephFS `VolumeSnapshotClass` 宣告檔（供階段 3 使用） | **已完成實機驗證** |
| [`manifests/05-app-pvc-pod.yaml`](manifests/05-app-pvc-pod.yaml) | RWX PVC、Python 3.12 互動 Web App（`ConfigMap` + `Deployment`）與 `Service`（供階段 3/4 使用） | **已完成實機驗證** |
| [`manifests/06-snapshot-and-restore.yaml`](manifests/06-snapshot-and-restore.yaml) | VolumeSnapshot 建立與還原驗證範例（供階段 3 使用） | **已完成實機驗證** |
| [`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh) | 端到端自動化狀態管理、快照與驗證腳本（支援 `status` / `checkpoint --reuse` / `verify <1\|2\|3\|4\|5\|7\|all>` / `--cleanup --yes`，自動適配階段 5 與階段 7 `k8s-dr` 叢集環境） | **已完成實機驗證**（階段 5 環境 `PASS=23 FAIL=0`；階段 7 環境 `PASS=21 FAIL=0`） |
| [`assets/`](assets) | **架構圖（8 張 SVG）**：`stage1_arch.svg`、`stage2_arch.svg`、`stage3_arch.svg`、`stage4_arch.svg`、`stage5_arch.svg`、`stage6_arch.svg`、`stage7_arch.svg`、`stage8_arch.svg`<br>**流程圖（14 張 SVG）**：`stage1_flow_setup.svg`、`stage2_flow_deploy.svg`、`stage3_flow_app_snap.svg`、`stage4_flow_mount.svg`、`stage5_flow_failure.svg`、`stage5_flow_recovery.svg`、`stage6_flow_uc1_fs.svg`、`stage6_flow_uc2_app_snap.svg`、`stage6_flow_uc3_postgres.svg`、`stage6_flow_uc4_ceph_dr.svg`、`stage7_flow_disaster_negtest.svg`、`stage7_flow_deep_recovery.svg`、`stage8_flow_disaster_restore_ns.svg`、`stage8_flow_deep_rebuild.svg`<br>**實機驗證截圖（10 張 JPG/PNG）**：階段 2（`stage2_dashboard_login.jpg`、`stage2_dashboard_overview_alert.jpg`、`stage2_dashboard_overview.jpg`、`stage2_dashboard_osds.png`、`stage2_dashboard_myfs.png`）、階段 5（`stage5_dashboard_overview.png`、`stage5_dashboard_myfs.png`）、階段 7（`stage7_dr_webapp.png`、`stage7_dr_dashboard_overview.png`、`stage7_dr_dashboard_myfs.png`） | 已建立（全部 22 張 SVG 已通過 XML 解析檢查，10 張實機截圖已收錄） |

---

## 5. 階段指南結構慣例

為確保各階段指南（[`01_lxd_canonical_k8s.md`](01_lxd_canonical_k8s.md) ～ [`08_commvault_full_node_rebuild_poc.md`](08_commvault_full_node_rebuild_poc.md)）排版一致且便於後續實機驗收：

1. **宿主機人工驗證區塊位置**：各階段指南於 **「階段 X 驗收清單（Checklist）」** 與 **「實機驗證日誌（Stage X）」** 之間，統一包含 **`## 宿主機人工驗證指令（於 demo-ubuntu 執行）`** 區塊，集中列出可直接於 `demo-ubuntu` 執行的覆核指令（並視階段需要附帶 MacBook Air 遠端存取指引）。
2. **實機驗證日誌格式規範**：各階段之「實機驗證日誌」區塊一律逐字保留真實終端輸出與 `user@hostname:~$ ` 提示字元（如 `vincent@demo-ubuntu:~$ `、`ubuntu@rookceph-lab-juju:~$ `），嚴禁刪去提示字元或以預期輸出替代實機結果。
