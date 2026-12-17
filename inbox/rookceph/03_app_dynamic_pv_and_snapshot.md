# 03｜應用程式動態配置 CephFS PV 與原生 Snapshot 還原實測

> **適用環境**：`rookceph-lab-juju` 主控台 VM ＋ 3 台 Kubernetes 節點 VM（延續階段 2 `snap-stage2` 檢查點）  
> **使用軟體來源**：`kubectl`、Rook Operator（`rook-ceph` Namespace）、`CephFilesystem`（`myfs`）、`python:3.12-alpine`、`kubernetes-csi/external-snapshotter`（`v8.6.0`）  
> **配套宣告檔**：[`manifests/03-storageclass-cephfs.yaml`](manifests/03-storageclass-cephfs.yaml)、[`manifests/04-volumesnapshotclass-cephfs.yaml`](manifests/04-volumesnapshotclass-cephfs.yaml)、[`manifests/05-app-pvc-pod.yaml`](manifests/05-app-pvc-pod.yaml)、[`manifests/06-snapshot-and-restore.yaml`](manifests/06-snapshot-and-restore.yaml)  
> **配套腳本**：[`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh)  
> **實作狀態聲明**：本階段指南與配套宣告檔已於 `2026-12-16` 完成**實機端到端驗證**（已實測動態 PV、Python 3.12 互動 Web App 寫入與 `systemd-run` 雙重轉發、CSI `VolumeSnapshot` 拍照 → 模擬誤刪 → 還原驗證，並於 4 台 VM 與 6 顆 OSD 儲存卷建立 `snap-stage3` 檢查點）。

本階段會帶你把階段 2 建好的 `CephFilesystem`（`myfs`）正式開放給 Kubernetes 應用程式使用：先建立 `StorageClass`（`rook-cephfs`），再部署升級版的輕量 Python 3.12 互動 Web App（`app-cephfs-demo`）與 `RWX` `PVC` 觸發動態配置 `PV`，不僅在啟動時自動寫入含 UTC 時間戳記的 `/data/hello-rookceph.txt`，也能透過 MacBook Air 瀏覽器自由寫入測試檔案（如 `app-time.txt`）。接著實測透過 Rook-Ceph 原生 CSI `VolumeSnapshot` 拍下快照、模擬誤刪檔案、從快照還原出新 `PVC` 確認資料完整救回，最後為 4 台實驗室 VM 與 6 顆 OSD 儲存卷建立 `snap-stage3` 檢查點。

---

## 架構總覽與學習目標

先看清楚本階段中瀏覽器、Kubernetes 應用程式、CSI 驅動程式與 CephFS 後端儲存之間的協作流程：

```mermaid
flowchart TB
    Browser["MacBook Air 瀏覽器 (http://localhost:8080)"]
    PF["rook-app-pf.service (rookceph-lab-juju:8080)"]
    Svc["Service: app-cephfs-demo (ClusterIP :8080)"]
    App["app-cephfs-demo (python:3.12-alpine + ConfigMap Web App)"]
    PVC1["PVC: app-cephfs-pvc (RWX / 1Gi)"]
    SC["StorageClass: rook-cephfs (rook-ceph.cephfs.csi.ceph.com)"]
    PV1["動態 PV (subvolumePath: /volumes/csi/...)"]
    CephFS["CephFilesystem: myfs (Pool: myfs-replicated)"]
    VSC["VolumeSnapshotClass: csi-cephfsplugin-snapclass"]
    SnapCtrl["snapshot-controller + VolumeSnapshot CRD"]
    Snap["VolumeSnapshot: app-pvc-snap"]
    PVC2["還原 PVC: app-cephfs-pvc-restored"]
    Verifier["Pod: app-restore-verifier"]

    Browser -- "SSH -L 8080" --> PF
    PF -- "port-forward" --> Svc
    Svc --> App
    App -- "掛載 /data (GET / POST /save)" --> PVC1
    PVC1 -- "動態配置請求" --> SC
    SC -- "CephFS CSI 建立 Subvolume" --> PV1
    PV1 -- "儲存資料 /hello-rookceph.txt" --> CephFS
    Snap -- "指定類別" --> VSC
    SnapCtrl -- "協調 CephFS CSI Snapshotter" --> Snap
    Snap -- "拍攝時間點快照" --> PVC1
    PVC2 -- "dataSource 指向快照" --> Snap
    Verifier -- "掛載驗證還原內容" --> PVC2
```

### 拓撲架構圖（階段 3）

![階段 3 架構圖](assets/stage3_arch.svg)

### 資源產生、模擬誤刪與快照還原流程圖（階段 3）

![階段 3 資源產生與快照還原流程圖](assets/stage3_flow_app_snap.svg)

### 學習目標

完成本階段後，你將能夠：
- 建立對應 CephFS CSI（`rook-ceph.cephfs.csi.ceph.com`）的 `StorageClass`（`rook-cephfs`），並理解 `clusterID`、`fsName` 與 `pool` 參數的關聯。
- 部署無外部相依套件的 `python:3.12-alpine` 輕量 Web App 與 `ReadWriteMany`（`RWX`）模式 `PVC`，驗證 Rook-Ceph 動態建立 `PV`（`Bound`）、查詢 `subvolumePath`，並透過 `systemd-run` 與 SSH Tunnel 從本機瀏覽器讀寫 `/data` 檔案。
- 檢查並補齊 Canonical Kubernetes `1.35` 預設未內建之 `VolumeSnapshot` CRD 與 `snapshot-controller`（含低記憶體節點調校），建立 `VolumeSnapshotClass`（`csi-cephfsplugin-snapclass`）。
- 執行 `VolumeSnapshot` 拍攝、模擬誤刪應用程式資料、再從快照還原為新 `PVC` 並驗證資料與時間戳記完整復原。
- 為 4 台 `rookceph-lab-*` 實驗室 VM 與 6 顆 `rookceph-lab-osd-*` 儲存卷建立一致性的 `snap-stage3` LXD 檢查點。

---

## 1. 核心觀念：動態配置 PV 與 CSI VolumeSnapshot

> **白話一句話**：**`StorageClass`、`PVC` 與動態 `PV`** 就像是「自助租屋櫃檯」——開發者只要交出一張需求單（`PVC`：我要 1Gi、可多人同時讀寫的空間），櫃檯（`StorageClass` `rook-cephfs`）就會通知 CephFS CSI 自動隔出一個新房間（動態 `PV` 與 CephFS Subvolume）並完成綁定（`Bound`），完全不需要管理員事先手動切好磁碟。

> **白話一句話**：**`VolumeSnapshot` 與 `VolumeSnapshotClass`** 就像是「儲存空間的時光存檔點」——它不是把整個磁碟笨重地複製一份出來，而是透過底層 CephFS 的快照機制，瞬間記住某個時間點的檔案系統狀態；就算應用程式之後不小心把檔案 `rm` 刪掉，我們依然能從存檔點變出一顆一模一樣的新 `PVC`。

---

## 2. 確認階段 2 前置條件與 CephFS 就緒狀態

在 `rookceph-lab-juju` 主控台開始實作前，先設定 `KUBECONFIG` 並確認階段 2 部署的 `CephCluster`、`CephFilesystem`（`myfs`）皆處於 `Ready` / `HEALTH_OK` 狀態，且 `CephCluster` 的 **`FSID`（Cluster ID）為階段 2 創始叢集基準 `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**。

```bash
# 設定 kubeconfig 並檢查 CephCluster（確認 FSID=21ff1d6f-709f-466e-82d4-3e4460ebb5b8）與 CephFilesystem (myfs) 狀態
export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
kubectl -n rook-ceph get cephcluster,cephfilesystem
```

接著確認負責控制與掛載 CephFS 的 MDS（Metadata Server）與 CephFS CSI 元件 Pod 皆已就緒（實機 Rook CSI Operator v1.21.1 建立的標籤為 `app=rook-ceph.cephfs.csi.ceph.com-ctrlplugin` 與 `app=rook-ceph.cephfs.csi.ceph.com-nodeplugin`）。

```bash
# 確認 MDS 與 CephFS CSI Controller / Node Plugin Pods 皆為 Running
kubectl -n rook-ceph get pods -l app=rook-ceph-mds
kubectl -n rook-ceph get pods -l 'app in (rook-ceph.cephfs.csi.ceph.com-ctrlplugin,rook-ceph.cephfs.csi.ceph.com-nodeplugin)'
```

---

## 3. 建立 CephFS `StorageClass`（`rook-cephfs`）

確認後端檔案系統就緒後，將本專案 [`manifests/`](manifests) 目錄的階段 3 宣告檔同步至 `rookceph-lab-juju` 的 `~/rookceph-lab-manifests/`，接著建立名為 `rook-cephfs` 的 `StorageClass`。檢視 [`manifests/03-storageclass-cephfs.yaml`](manifests/03-storageclass-cephfs.yaml) 時，需特別留意以下核心欄位：
- `provisioner: rook-ceph.cephfs.csi.ceph.com`：對應 `rook-ceph` Namespace 內的 CephFS CSI 驅動程式。
- `clusterID: rook-ceph`、`fsName: myfs`、`pool: myfs-replicated`：指定資料寫入階段 2 建立的 `myfs` 檔案系統與三副本資料池。
- `provisioner-secret` 與 `node-stage-secret`：引用 Rook Operator 自動產生的 `rook-csi-cephfs-provisioner` 與 `rook-csi-cephfs-node` Secret。

> [!NOTE]
> **名詞區分：Kubernetes `parameters.clusterID: rook-ceph` vs 底層 Ceph Cluster ID（`FSID`: `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）**
> - `StorageClass` 與 `PV` `volumeAttributes` 裡的 `clusterID: rook-ceph` 是 **Kubernetes／Ceph-CSI 層的識別名稱**，用來對應 `ceph-csi-config` ConfigMap 內的 `ClientProfile`（指向 `rook-ceph` Namespace 的 Monitor 清單）。
> - 真正寫入每顆 OSD 裸碟與 Monitor 資料庫、代表底層儲存叢集唯一身分的 **Ceph Cluster ID（`FSID`）**，則是階段 2 產生的 **`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`**（可於 `kubectl -n rook-ceph get cephcluster` 的 `FSID` 欄與 `ceph status` 的 `cluster.id` 驗證）。後續階段 4 外部掛載與階段 5、7 災難復原，皆是以此組 `FSID` 作為跨階段認親基準。

```bash
# 於 rookceph-lab-juju 檢視 StorageClass 宣告檔並套用至叢集
cd ~/rookceph-lab-manifests
cat 03-storageclass-cephfs.yaml
kubectl apply -f 03-storageclass-cephfs.yaml
```

套用完成後，查詢叢集中的 `StorageClass`，確認 `rook-cephfs` 的 `PROVISIONER` 與 `ALLOWVOLUMEEXPANSION` 設定正確。

```bash
# 驗證 rook-cephfs StorageClass 已建立
kubectl get storageclass rook-cephfs
```

---

## 4. 部署輕量互動 Web App 與 `PVC`，驗證動態 `PV` 與寫入資料

接下來我們透過升級後的 [`manifests/05-app-pvc-pod.yaml`](manifests/05-app-pvc-pod.yaml) 一次建立四項資源：
1. `PersistentVolumeClaim`（`app-cephfs-pvc`）：向 `rook-cephfs` 申請 `1Gi`、存取模式為 `ReadWriteMany`（`RWX`）的儲存空間。
2. `ConfigMap`（`app-cephfs-web-script`）：內含僅使用 Python 3.12 標準函式庫（`http.server`）的輕量 Web 腳本 `app.py`——啟動時若 `/data/hello-rookceph.txt` 不存在則自動寫入含 UTC 時間戳記的初始測試檔；提供 `GET /` 列出 `/data` 檔案與內容、`HEAD /` 回應 `200 OK`，以及 `POST /save` 寫入使用者自訂檔案（並透過 `os.path.basename` 與 `os.path.realpath` 邊界檢查防範 path traversal 目錄穿越）。
3. `Deployment`（`app-cephfs-demo`）：使用 `python:3.12-alpine` 容器，將 `app-cephfs-pvc` 掛載至 `/data`、將腳本 ConfigMap 掛載至 `/app`。
4. `Service`（`app-cephfs-demo`）：以 `ClusterIP` 暴露埠號 `8080`。

```bash
# 部署 app-cephfs-pvc、ConfigMap、app-cephfs-demo Deployment 與 Service
kubectl apply -f 05-app-pvc-pod.yaml
```

等待 Deployment 完成滾動部署並進入 `Available` 狀態。

```bash
# 等待 app-cephfs-demo Pod 就緒（包含首次拉取 python:3.12-alpine 映像檔）
kubectl -n default rollout status deployment/app-cephfs-demo --timeout=180s
```

現在驗證 `app-cephfs-pvc` 是否已成功變成 `Bound`，並查看 Rook-Ceph CSI 自動為我們動態建立的 `PV` 名稱與底層 `subvolumePath`（階段 4 會直接拿這條路徑搭配底層 Ceph Cluster ID `FSID = 21ff1d6f-709f-466e-82d4-3e4460ebb5b8` 在叢集外掛載；注意 `volumeAttributes` 中的 `"clusterID":"rook-ceph"` 為 K8s CSI ConfigMap 參照名，底層 Ceph 叢集 `FSID` 仍為 `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）。

```bash
# 確認 PVC 狀態為 Bound、檢視動態 PV 名稱與 subvolumePath，並核對底層 Ceph FSID
kubectl -n default get pvc app-cephfs-pvc
PV_NAME=$(kubectl -n default get pvc app-cephfs-pvc -o jsonpath='{.spec.volumeName}')
echo "PV_NAME=${PV_NAME}"
kubectl get pv "${PV_NAME}" -o jsonpath='{.spec.csi.volumeAttributes}' && echo
kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.ceph.fsid}{"\n"}'
```

接著直接從運行中的 `app-cephfs-demo` Pod 讀取自動建立的 `/data/hello-rookceph.txt`，記錄其中的 UTC 時間戳記作為快照還原的比對基準。

```bash
# 驗證應用程式啟動時已自動寫入初始測試檔與 UTC 時間戳記
kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data
kubectl -n default exec deploy/app-cephfs-demo -- cat /data/hello-rookceph.txt
```

### 4.1 啟動常駐 `port-forward` 並驗證瀏覽器 HTTP 讀寫

回到 **LXD 宿主機（`vincent@demo-ubuntu`）**，比照階段 2 Dashboard 做法，透過 `systemd-run` 在 `rookceph-lab-juju`（`10.28.93.233`）啟動常駐背景轉發服務 `rook-app-pf.service`，將 `svc/app-cephfs-demo` 的 `8080` 埠轉發出來。

```bash
# 於 demo-ubuntu 啟動 rookceph-lab-juju 的背景常駐 port-forward (rook-app-pf.service)
lxc exec rookceph-lab-juju -- systemd-run --unit=rook-app-pf \
  --uid=ubuntu --gid=ubuntu \
  -p Restart=always -p RestartSec=3 \
  -E HOME=/home/ubuntu \
  -E KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml \
  /snap/bin/kubectl -n default port-forward --address 0.0.0.0 svc/app-cephfs-demo 8080:8080
```

在 `demo-ubuntu` 使用 `curl` 驗證 HTTP `HEAD` 回應 `200 OK`，並實測以 `POST /save` 寫入測試檔、讀回內容確認寫入成功（測試完畢後刪除臨時測試檔，保留乾淨的 `/data/hello-rookceph.txt`）。

```bash
# 驗證 Web App 服務正常回應 200 OK，並實測 POST 寫入與讀回
curl -sI http://10.28.93.233:8080
curl -sS -L -d "filename=curl-verify.txt&content=Hello+CephFS+from+curl" http://10.28.93.233:8080/save | grep -E "已寫入|curl-verify.txt"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default exec deploy/app-cephfs-demo -- cat /data/curl-verify.txt"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default exec deploy/app-cephfs-demo -- rm -f /data/curl-verify.txt"
```

> [!TIP]
> **從 MacBook Air 瀏覽器自由寫入測試檔案（如 `app-time.txt`）**：
> 在你本機 MacBook Air 終端機執行：
> ```bash
> ssh -N -L 8080:10.28.93.233:8080 vincent@100.69.198.82
> ```
> 接著在瀏覽器開啟 `http://localhost:8080`，即可直接在網頁表單輸入檔名（例如 `app-time.txt`）與內容，即時寫入 CephFS `/data` 並於下方檔案清單讀回驗證。

---

## 5. 確認並安裝 `VolumeSnapshot` CRD 與 `snapshot-controller`

Kubernetes 核心預設不包含 `VolumeSnapshot` 功能，必須依賴社群標準的 `kubernetes-csi/external-snapshotter` 元件，包含兩部分：
- **Snapshot CRDs**：定義 `VolumeSnapshotClass`、`VolumeSnapshotContent` 與 `VolumeSnapshot` 等資源格式。
- **Snapshot Controller**：常駐於 `kube-system` 的控制器，負責協調快照建立與綁定生命週期。

先檢查目前 Canonical Kubernetes `1.35` 叢集是否已預先安裝相關 CRD 與控制器（本環境實測預設**尚未安裝**）。

```bash
# 檢查是否已存在 snapshot.storage.k8s.io 群組的 CRD 與 snapshot-controller
kubectl get crd | grep snapshot.storage.k8s.io || echo "尚未安裝 VolumeSnapshot CRD"
kubectl -n kube-system get deploy snapshot-controller || echo "尚未安裝 snapshot-controller"
```

由於實測顯示 Canonical K8s `1.35.0` 預設未內建 `VolumeSnapshot` 元件，我們從官方 `kubernetes-csi/external-snapshotter` 部署與本叢集 Rook `csi-snapshotter:v8.6.0` 邊車一致的 `v8.6.0` 版本 CRD 與 `snapshot-controller`。

```bash
# 套用官方 VolumeSnapshot CRD (v8.6.0)
kubectl apply -k "https://github.com/kubernetes-csi/external-snapshotter/client/config/crd?ref=v8.6.0"
```

CRD 建立完成後，在 `kube-system` 部署官方 `snapshot-controller`。考量本實驗室 K8s VM 僅配置 `3GiB` 記憶體，部署後將其調整為 `1` 個副本並設定精簡資源配額（`32Mi`–`128Mi` RAM），再等待滾動部署就緒。

```bash
# 部署 snapshot-controller 至 kube-system 並進行低記憶體環境調校
kubectl apply -k "https://github.com/kubernetes-csi/external-snapshotter/deploy/kubernetes/snapshot-controller?ref=v8.6.0"
kubectl -n kube-system scale deploy/snapshot-controller --replicas=1
kubectl -n kube-system set resources deploy/snapshot-controller --requests=cpu=10m,memory=32Mi --limits=cpu=100m,memory=128Mi
kubectl -n kube-system rollout status deploy/snapshot-controller --timeout=120s
```

> [!NOTE]
> **確認 Rook CephFS CSI 的 Snapshotter Sidecar**：
> Rook-Ceph 部署 CephFS CSI Driver 時，會在 `rook-ceph` Namespace 的 `rook-ceph.cephfs.csi.ceph.com-ctrlplugin` Deployment 內自動掛載 `csi-snapshotter` 邊車容器（`5/5 Running`）。確認以下三大 Snapshot CRD 與 Controller Plugin Pod 皆就緒後即可建立快照。

```bash
# 再次確認三大 Snapshot CRD 與 CephFS CSI Controller Plugin Pod 狀態
kubectl get crd volumesnapshotclasses.snapshot.storage.k8s.io volumesnapshotcontents.snapshot.storage.k8s.io volumesnapshots.snapshot.storage.k8s.io
kubectl -n rook-ceph get pods -l app=rook-ceph.cephfs.csi.ceph.com-ctrlplugin
```

---

## 6. 建立 `VolumeSnapshotClass` 與拍下 `VolumeSnapshot`

現在套用 [`manifests/04-volumesnapshotclass-cephfs.yaml`](manifests/04-volumesnapshotclass-cephfs.yaml)，建立名為 `csi-cephfsplugin-snapclass` 的 `VolumeSnapshotClass`。其 `driver` 與 `clusterID` 同樣指向 `rook-ceph.cephfs.csi.ceph.com` 與 `rook-ceph`，並使用 `rook-csi-cephfs-provisioner` 作為快照授權憑證。

```bash
# 建立 CephFS VolumeSnapshotClass 並確認註冊成功
kubectl apply -f 04-volumesnapshotclass-cephfs.yaml
kubectl get volumesnapshotclass csi-cephfsplugin-snapclass
```

接著對正在運作中的 `app-cephfs-pvc` 拍下一張 `VolumeSnapshot`（命名為 `app-pvc-snap`）。這裡我們先**單獨建立** [`manifests/06-snapshot-and-restore.yaml`](manifests/06-snapshot-and-restore.yaml) 裡的 `VolumeSnapshot` 區段，避免在模擬誤刪前就提早建立還原用 PVC。

```bash
# 先針對 app-cephfs-pvc 建立 VolumeSnapshot (app-pvc-snap)
kubectl apply -f - <<'EOF'
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: app-pvc-snap
  namespace: default
spec:
  volumeSnapshotClassName: csi-cephfsplugin-snapclass
  source:
    persistentVolumeClaimName: app-cephfs-pvc
EOF
```

建立後稍待幾秒，查詢 `VolumeSnapshot` 狀態，必須確認 `READYTOUSE` 欄位轉為 `true` 且 `RESTORESIZE` 顯示 `1Gi`，才代表底層 CephFS 快照已經真正完成落盤。

```bash
# 檢查 VolumeSnapshot 與底層 VolumeSnapshotContent 是否已就緒 (READYTOUSE=true)
kubectl -n default get volumesnapshot app-pvc-snap
kubectl get volumesnapshotcontent
```

---

## 7. 模擬誤刪應用程式資料並從 `VolumeSnapshot` 還原驗證

在確認 `app-pvc-snap` 已經是 `READYTOUSE: true` 之後，我們刻意進入原本的 `app-cephfs-demo` Pod 把 `/data/hello-rookceph.txt` 刪除，模擬人為誤操作或應用程式異常清檔。

```bash
# 模擬誤刪應用程式資料並確認檔案已從原 PVC 消失
kubectl -n default exec deploy/app-cephfs-demo -- rm -f /data/hello-rookceph.txt
kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data
```

現在套用完整的 [`manifests/06-snapshot-and-restore.yaml`](manifests/06-snapshot-and-restore.yaml)。該檔案會保留既有的 `app-pvc-snap`，並透過 `dataSource` 指向 `app-pvc-snap` 建立一顆名為 `app-cephfs-pvc-restored` 的新 `PVC`，同時啟動驗證用 Pod `app-restore-verifier` 掛載這顆還原後的新 `PVC`。

```bash
# 從 VolumeSnapshot 還原出 app-cephfs-pvc-restored 並啟動驗證 Pod
kubectl apply -f 06-snapshot-and-restore.yaml
```

檢查還原出的 `app-cephfs-pvc-restored` 是否已變成 `Bound`，並等待一次性驗證 Pod `app-restore-verifier` 執行完畢（`Succeeded`）。

```bash
# 確認還原 PVC 綁定成功，並等待驗證 Pod 完成
kubectl -n default get pvc app-cephfs-pvc app-cephfs-pvc-restored
kubectl -n default wait --for=jsonpath='{.status.phase}'=Succeeded pod/app-restore-verifier --timeout=120s
```

最後讀取 `app-restore-verifier` 的執行日誌，核對還原出來的 `/data/hello-rookceph.txt` 內容與第 4 節記錄的原始 UTC 時間戳記是否完全一致。

```bash
# 查看還原驗證 Pod 的輸出，確認原始時間戳記檔案完整恢復
kubectl -n default logs pod/app-restore-verifier
```

### 7.1 恢復原始 `/data/hello-rookceph.txt` 供瀏覽器與階段 4 使用

為了讓後續階段 4 從 `rookceph-lab-juju` 直接掛載 `app-cephfs-pvc` 也能立刻看到 `/data/hello-rookceph.txt`（同時維持 `app-cephfs-pvc-restored` 保留快照還原基準），我們於測試完成後重啟一次 `app-cephfs-demo` 讓啟動腳本自動重建 `/data/hello-rookceph.txt`，並於 `demo-ubuntu` 重新啟動 `rook-app-pf.service` 保持瀏覽器 8080 轉發暢通：

```bash
# 於 rookceph-lab-juju 重啟 app-cephfs-demo 以重建 /data/hello-rookceph.txt
kubectl -n default rollout restart deploy/app-cephfs-demo
kubectl -n default rollout status deploy/app-cephfs-demo --timeout=120s
kubectl -n default exec deploy/app-cephfs-demo -- cat /data/hello-rookceph.txt
```

```bash
# 於 demo-ubuntu 重新啟動 rook-app-pf.service 以重新對接新 Pod
lxc exec rookceph-lab-juju -- systemctl stop rook-app-pf.service
lxc exec rookceph-lab-juju -- systemd-run --unit=rook-app-pf \
  --uid=ubuntu --gid=ubuntu \
  -p Restart=always -p RestartSec=3 \
  -E HOME=/home/ubuntu \
  -E KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml \
  /snap/bin/kubectl -n default port-forward --address 0.0.0.0 svc/app-cephfs-demo 8080:8080
curl -sI http://10.28.93.233:8080
```

> [!NOTE]
> **為何務必加上 `-p Restart=always -p RestartSec=3`**：
> 1. 若後續 `app-cephfs-demo` Pod 重啟造成 `kubectl port-forward` 斷線結束，systemd 會於 3 秒後自動重新建立轉發。
> 2. Ubuntu 上透過 Snap 安裝的 `/snap/bin/kubectl` 若在 `su - ubuntu` 剛結束的 10 秒寬限期內啟動，可能會暫時被 `snap` 歸入 `user@1000.service` 的 `snap.kubectl.*.scope`，進而在 `user@1000.service` 閒置回收時連帶被終止；加上 `Restart=always` 可確保服務於 3 秒後在 `system.slice/rook-app-pf.service` 內重新拉起並穩定常駐。

> [!NOTE]
> **目前資料狀態說明**：
> - `app-cephfs-pvc`（`pvc-3112fe21-4c14-48db-bc4b-af774857bbc6`）：`/data/hello-rookceph.txt` 已重建（`timestamp=2026-12-16T08:04:18Z`），且 Web App 已於 `10.28.93.233:8080` 就緒，等待使用者自 MacBook Air 瀏覽器寫入如 `app-time.txt` 等自訂檔案。
> - `app-cephfs-pvc-restored`（`pvc-bdd55c1f-cb29-465c-917a-b4d04f91ae67`）：完整保存了誤刪前從 `app-pvc-snap` 還原出的 `/data/hello-rookceph.txt`（`timestamp=2026-12-16T07:59:40Z`）。

---

## 8. 建立階段 3 乾淨檢查點（`snap-stage3`）

回到 **LXD 宿主機（`vincent@demo-ubuntu`）**，為符合 `AGENTS.md` 第 8 節「多階段相依的有狀態實驗室保留環境並建立檢查點」規範，我們為全部 4 台 `rookceph-lab-*` VM 與 `btrfs-pool` 上的 6 顆 `rookceph-lab-osd-*` 獨立區塊卷同步建立名為 `snap-stage3` 的快照，確保計算節點狀態與底層 Ceph 資料時間點完全一致。

```bash
# 在 LXD 宿主機以 ^rookceph-lab- 前綴建立 4 台 VM 與 6 顆 OSD 卷的 snap-stage3 快照
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "Creating snap-stage3 on VM ${vm}..."
  lxc snapshot "${vm}" snap-stage3
done

for node in 1 2 3; do
  for slot in a b; do
    vol="rookceph-lab-osd-${node}${slot}"
    echo "Creating snap-stage3 on OSD volume ${vol}..."
    lxc storage volume snapshot btrfs-pool "${vol}" snap-stage3
  done
done
```

最後檢查所有 VM 與 OSD 儲存卷的快照狀態，確認 `snap-stage3` 皆已正確建立。

```bash
# 驗證 4 台 VM 與 6 顆 OSD 儲存卷皆具備 snap-stage3 快照
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== VM ${vm} ==="
  lxc info "${vm}" | grep "snap-stage3"
done

for node in 1 2 3; do
  for slot in a b; do
    echo "=== OSD rookceph-lab-osd-${node}${slot} ==="
    lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage3"
  done
done
```

---

## 階段 3 驗收清單（Checklist）

- [x] 已確認 `CephCluster`（`HEALTH_OK`）、`CephFilesystem`（`myfs` `Ready`）及 `rook-ceph-mds`、`rook-ceph.cephfs.csi.ceph.com-*` Pods 正常運行。
- [x] 已建立 `rook-cephfs` `StorageClass`，且 `app-cephfs-pvc`（`RWX` `1Gi`）成功動態配置並綁定（`Bound`）至 `PV`（`pvc-3112fe21-4c14-48db-bc4b-af774857bbc6`）。
- [x] 已部署 `python:3.12-alpine` + `ConfigMap` 互動 Web App（`app-cephfs-demo` Deployment 與 Service `:8080`），透過 `rook-app-pf.service` 驗證 `curl -sI` 回應 `HTTP/1.0 200 OK`、實測 `POST /save` 寫入讀回成功，並保留 `/data/hello-rookceph.txt` 供瀏覽器建立自訂檔案。
- [x] 已確認 Canonical K8s `1.35` 預設未內建後補齊 `external-snapshotter`（`v8.6.0`）CRDs 與低記憶體調校之 `snapshot-controller`，並建立 `csi-cephfsplugin-snapclass` `VolumeSnapshotClass`。
- [x] 已對 `app-cephfs-pvc` 拍下 `app-pvc-snap`（`READYTOUSE: true`），模擬刪除 `/data/hello-rookceph.txt` 後，透過 `app-cephfs-pvc-restored` 與 `app-restore-verifier` 驗證原始時間戳記檔案完整還原，並重建 `/data/hello-rookceph.txt` 供下一階段使用。
- [x] 已為 4 台 `rookceph-lab-*` VM 與 6 顆 `rookceph-lab-osd-*` 儲存卷建立 `snap-stage3` 檢查點。

---

## 宿主機人工驗證指令（於 demo-ubuntu 執行）

以下指令可直接於 LXD 宿主機（`vincent@demo-ubuntu`）複製執行，覆核階段 3 的動態 `PV`、`PVC`、Web App 通道、CSI `VolumeSnapshot` 還原與 `snap-stage3` 檢查點：

```bash
# 1. 檢查 StorageClass、PVC、動態 PV、Snapshot Controller 與 VolumeSnapshot 資源狀態
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl get storageclass rook-cephfs"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default get pvc app-cephfs-pvc app-cephfs-pvc-restored"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl get pv"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n kube-system get deploy snapshot-controller"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl get volumesnapshotclass csi-cephfsplugin-snapclass"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default get volumesnapshot app-pvc-snap"

# 2. 檢查 Web App Pod /data 目錄與快照還原驗證 Pod（app-restore-verifier）日誌
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default logs pod/app-restore-verifier"

# 3. 檢查 rook-app-pf.service 與 HTTP 200 OK
lxc exec rookceph-lab-juju -- systemctl status rook-app-pf.service --no-pager
curl -sI http://10.28.93.233:8080

# 4. 檢查 4 台實驗室 VM 與 6 顆 OSD 儲存卷是否皆已建立 snap-stage3 快照
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== VM ${vm} ==="
  lxc info "${vm}" | grep "snap-stage3"
done
for node in 1 2 3; do
  for slot in a b; do
    echo "=== OSD rookceph-lab-osd-${node}${slot} ==="
    lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage3"
  done
done
```

### 從 MacBook Air 瀏覽器開啟 Web App 並自由寫入測試檔案（如 `app-time.txt`）

階段 3 已於 `rookceph-lab-juju`（`10.28.93.233`）背景啟動常駐轉發 `rook-app-pf.service`（轉發 `svc/app-cephfs-demo` `8080:8080`）。若要從本機 MacBook Air 瀏覽器操作並寫入自訂檔案（如 `app-time.txt`）：

1. **於 MacBook Air 本機終端機建立 SSH Tunnel 連往 `demo-ubuntu`（`100.69.198.82`）**：

   ```bash
   ssh -N -L 8080:10.28.93.233:8080 vincent@100.69.198.82
   ```

2. **於 MacBook Air 瀏覽器開啟與寫入檔案**：
   - 開啟 `http://localhost:8080`，於表單輸入檔名（例如 `app-time.txt`）與任意文字內容，點擊 **寫入 CephFS (`/data`)**，即可在下方檔案清單即時看到檔案已寫入 `app-cephfs-pvc`。
   - 亦可在 `demo-ubuntu` 驗證寫入結果是否已透過 CephFS 同步保存：

   ```bash
   lxc exec rookceph-lab-juju -- su - ubuntu -c \
     "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data"
   lxc exec rookceph-lab-juju -- su - ubuntu -c \
     "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default exec deploy/app-cephfs-demo -- cat /data/app-time.txt"
   ```

---

## 實機驗證日誌（Stage 3）

以下為 `2026-12-16` 於測試機實際執行之未經修改終端輸出日誌（已依隔離規範僅涵蓋 `rookceph-lab-*` 與 `btrfs-pool`）。

### 1. 階段 2 CephFS 與 CSI 前置檢查實測

```text
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get cephcluster,cephfilesystem
NAME                                 DATADIRHOSTPATH   MONCOUNT   AGE   PHASE   MESSAGE                        HEALTH      EXTERNAL   FSID
cephcluster.ceph.rook.io/rook-ceph   /var/lib/rook     3          42m   Ready   Cluster created successfully   HEALTH_OK              21ff1d6f-709f-466e-82d4-3e4460ebb5b8

NAME                               ACTIVEMDS   AGE   PHASE
cephfilesystem.ceph.rook.io/myfs   1           32m   Ready

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get pods -l app=rook-ceph-mds
NAME                                   READY   STATUS    RESTARTS   AGE
rook-ceph-mds-myfs-a-dfc54c5d5-5j8hr   1/1     Running   0          32m
rook-ceph-mds-myfs-b-d7cf48b59-wb4mp   1/1     Running   0          32m

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get pods -l 'app in (rook-ceph.cephfs.csi.ceph.com-ctrlplugin,rook-ceph.cephfs.csi.ceph.com-nodeplugin)'
NAME                                                        READY   STATUS    RESTARTS   AGE
rook-ceph.cephfs.csi.ceph.com-ctrlplugin-77f8fcbb97-24nwv   5/5     Running   0          46m
rook-ceph.cephfs.csi.ceph.com-ctrlplugin-77f8fcbb97-dmz72   5/5     Running   0          46m
rook-ceph.cephfs.csi.ceph.com-nodeplugin-4pgp8              2/2     Running   0          46m
rook-ceph.cephfs.csi.ceph.com-nodeplugin-6rttk              2/2     Running   0          46m
rook-ceph.cephfs.csi.ceph.com-nodeplugin-76mbb              2/2     Running   0          46m
```

### 2. `rook-cephfs` StorageClass、動態 PV 與輕量 Python Web App 部署實測

```text
ubuntu@rookceph-lab-juju:~$ cd ~/rookceph-lab-manifests && kubectl apply -f 03-storageclass-cephfs.yaml
storageclass.storage.k8s.io/rook-cephfs created

ubuntu@rookceph-lab-juju:~$ kubectl get storageclass rook-cephfs
NAME          PROVISIONER                     RECLAIMPOLICY   VOLUMEBINDINGMODE   ALLOWVOLUMEEXPANSION   AGE
rook-cephfs   rook-ceph.cephfs.csi.ceph.com   Delete          Immediate           true                   0s

ubuntu@rookceph-lab-juju:~$ kubectl apply -f 05-app-pvc-pod.yaml
persistentvolumeclaim/app-cephfs-pvc created
configmap/app-cephfs-web-script created
deployment.apps/app-cephfs-demo created
service/app-cephfs-demo created

ubuntu@rookceph-lab-juju:~$ kubectl -n default rollout status deployment/app-cephfs-demo --timeout=180s
Waiting for deployment spec update to be observed...
Waiting for deployment "app-cephfs-demo" rollout to finish: 0 out of 1 new replicas have been updated...
Waiting for deployment "app-cephfs-demo" rollout to finish: 0 of 1 updated replicas are available...
deployment "app-cephfs-demo" successfully rolled out

ubuntu@rookceph-lab-juju:~$ kubectl -n default get pvc app-cephfs-pvc
NAME             STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
app-cephfs-pvc   Bound    pvc-3112fe21-4c14-48db-bc4b-af774857bbc6   1Gi        RWX            rook-cephfs    <unset>                 25s

ubuntu@rookceph-lab-juju:~$ kubectl get pv pvc-3112fe21-4c14-48db-bc4b-af774857bbc6 -o jsonpath='{.spec.csi.volumeAttributes}' && echo
{"clusterID":"rook-ceph","fsName":"myfs","pool":"myfs-replicated","storage.kubernetes.io/csiProvisionerIdentity":"1797405602519-6025-rook-ceph.cephfs.csi.ceph.com","subvolumeName":"csi-vol-624e4a00-9f3f-4fd1-b72c-68de61542944","subvolumePath":"/volumes/csi/csi-vol-624e4a00-9f3f-4fd1-b72c-68de61542944/71620c96-b94b-4d17-a463-87ed5a58cc65"}

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data
total 5
drwxr-xr-x    2 root     root             1 Dec 16 07:59 .
drwxr-xr-x    1 root     root          4096 Dec 16 07:59 ..
-rw-r--r--    1 root     root            50 Dec 16 07:59 hello-rookceph.txt

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- cat /data/hello-rookceph.txt
Hello Rook CephFS! timestamp=2026-12-16T07:59:40Z
```

### 3. `rook-app-pf.service` 背景轉發與 HTTP `HEAD` / `POST` 讀寫實測

```text
vincent@demo-ubuntu:~$ lxc exec rookceph-lab-juju -- systemd-run --unit=rook-app-pf --uid=ubuntu --gid=ubuntu -E HOME=/home/ubuntu -E KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml /snap/bin/kubectl -n default port-forward --address 0.0.0.0 svc/app-cephfs-demo 8080:8080
Running as unit: rook-app-pf.service; invocation ID: d6d55c15fcce43889fee65df6f45483b

vincent@demo-ubuntu:~$ curl -sI http://10.28.93.233:8080
HTTP/1.0 200 OK
Server: BaseHTTP/0.6 Python/3.12.16
Date: Wed, 16 Dec 2026 08:01:07 GMT
Content-Type: text/html; charset=utf-8

vincent@demo-ubuntu:~$ curl -sS -L -d "filename=curl-verify.txt&content=Hello+CephFS+from+curl" http://10.28.93.233:8080/save | grep -E "已寫入|curl-verify.txt|Hello CephFS from curl"
    <div class="banner ok">已寫入 /data/curl-verify.txt</div>
                    <span class="file-name">curl-verify.txt</span>
                  <pre class="file-body">Hello CephFS from curl

vincent@demo-ubuntu:~$ lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default exec deploy/app-cephfs-demo -- cat /data/curl-verify.txt"
Hello CephFS from curl
```

### 4. `external-snapshotter`（`v8.6.0`）部署與 `VolumeSnapshotClass` 實測

```text
ubuntu@rookceph-lab-juju:~$ kubectl get crd | grep snapshot || echo "NO_SNAPSHOT_CRD"
NO_SNAPSHOT_CRD

ubuntu@rookceph-lab-juju:~$ kubectl -n kube-system get deploy snapshot-controller || echo "NO_SNAPSHOT_CTRL"
Error from server (NotFound): deployments.apps "snapshot-controller" not found
NO_SNAPSHOT_CTRL

ubuntu@rookceph-lab-juju:~$ kubectl apply -k "https://github.com/kubernetes-csi/external-snapshotter/client/config/crd?ref=v8.6.0"
customresourcedefinition.apiextensions.k8s.io/volumegroupsnapshotclasses.groupsnapshot.storage.k8s.io created
customresourcedefinition.apiextensions.k8s.io/volumegroupsnapshotcontents.groupsnapshot.storage.k8s.io created
customresourcedefinition.apiextensions.k8s.io/volumegroupsnapshots.groupsnapshot.storage.k8s.io created
customresourcedefinition.apiextensions.k8s.io/volumesnapshotclasses.snapshot.storage.k8s.io created
customresourcedefinition.apiextensions.k8s.io/volumesnapshotcontents.snapshot.storage.k8s.io created
customresourcedefinition.apiextensions.k8s.io/volumesnapshots.snapshot.storage.k8s.io created

ubuntu@rookceph-lab-juju:~$ kubectl apply -k "https://github.com/kubernetes-csi/external-snapshotter/deploy/kubernetes/snapshot-controller?ref=v8.6.0"
serviceaccount/snapshot-controller created
role.rbac.authorization.k8s.io/snapshot-controller-leaderelection created
clusterrole.rbac.authorization.k8s.io/snapshot-controller-runner created
rolebinding.rbac.authorization.k8s.io/snapshot-controller-leaderelection created
clusterrolebinding.rbac.authorization.k8s.io/snapshot-controller-role created
deployment.apps/snapshot-controller created

ubuntu@rookceph-lab-juju:~$ kubectl -n kube-system scale deploy/snapshot-controller --replicas=1 && kubectl -n kube-system set resources deploy/snapshot-controller --requests=cpu=10m,memory=32Mi --limits=cpu=100m,memory=128Mi
deployment.apps/snapshot-controller scaled
deployment.apps/snapshot-controller resource requirements updated

ubuntu@rookceph-lab-juju:~$ kubectl -n kube-system rollout status deploy/snapshot-controller --timeout=120s
Waiting for deployment "snapshot-controller" rollout to finish: 0 out of 1 new replicas have been updated...
Waiting for deployment "snapshot-controller" rollout to finish: 0 of 1 updated replicas are available...
deployment "snapshot-controller" successfully rolled out

ubuntu@rookceph-lab-juju:~$ kubectl -n kube-system get deploy snapshot-controller -o wide
NAME                  READY   UP-TO-DATE   AVAILABLE   AGE     CONTAINERS            IMAGES                                                   SELECTOR
snapshot-controller   1/1     1            1           3m11s   snapshot-controller   registry.k8s.io/sig-storage/snapshot-controller:v8.5.0   app.kubernetes.io/name=snapshot-controller

ubuntu@rookceph-lab-juju:~$ kubectl apply -f 04-volumesnapshotclass-cephfs.yaml
volumesnapshotclass.snapshot.storage.k8s.io/csi-cephfsplugin-snapclass created

ubuntu@rookceph-lab-juju:~$ kubectl get volumesnapshotclass csi-cephfsplugin-snapclass
NAME                         DRIVER                          DELETIONPOLICY   AGE
csi-cephfsplugin-snapclass   rook-ceph.cephfs.csi.ceph.com   Delete           0s
```

### 5. `VolumeSnapshot` 拍照 → 模擬誤刪 → `app-restore-verifier` 還原驗證實測

```text
ubuntu@rookceph-lab-juju:~$ kubectl -n default get volumesnapshot app-pvc-snap
NAME           READYTOUSE   SOURCEPVC        SOURCESNAPSHOTCONTENT   RESTORESIZE   SNAPSHOTCLASS                SNAPSHOTCONTENT                                    CREATIONTIME   AGE
app-pvc-snap   true         app-cephfs-pvc                           1Gi           csi-cephfsplugin-snapclass   snapcontent-6a299686-9219-4554-be2a-1b2314bd004d   2s             3s

ubuntu@rookceph-lab-juju:~$ kubectl get volumesnapshotcontent
NAME                                               READYTOUSE   RESTORESIZE   DELETIONPOLICY   DRIVER                          VOLUMESNAPSHOTCLASS          VOLUMESNAPSHOT   VOLUMESNAPSHOTNAMESPACE   AGE
snapcontent-6a299686-9219-4554-be2a-1b2314bd004d   true         1073741824    Delete           rook-ceph.cephfs.csi.ceph.com   csi-cephfsplugin-snapclass   app-pvc-snap     default                   2s

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- rm -f /data/hello-rookceph.txt
ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data
total 4
drwxr-xr-x    2 root     root             0 Dec 16 08:03 .
drwxr-xr-x    1 root     root          4096 Dec 16 08:00 ..

ubuntu@rookceph-lab-juju:~$ kubectl apply -f 06-snapshot-and-restore.yaml
volumesnapshot.snapshot.storage.k8s.io/app-pvc-snap unchanged
persistentvolumeclaim/app-cephfs-pvc-restored created
pod/app-restore-verifier created

ubuntu@rookceph-lab-juju:~$ kubectl -n default wait --for=jsonpath='{.status.phase}'=Succeeded pod/app-restore-verifier --timeout=120s
pod/app-restore-verifier condition met

ubuntu@rookceph-lab-juju:~$ kubectl -n default get pvc app-cephfs-pvc app-cephfs-pvc-restored
NAME                      STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
app-cephfs-pvc            Bound    pvc-3112fe21-4c14-48db-bc4b-af774857bbc6   1Gi        RWX            rook-cephfs    <unset>                 4m28s
app-cephfs-pvc-restored   Bound    pvc-bdd55c1f-cb29-465c-917a-b4d04f91ae67   1Gi        RWX            rook-cephfs    <unset>                 19s

ubuntu@rookceph-lab-juju:~$ kubectl get pv
NAME                                       CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS   CLAIM                             STORAGECLASS   VOLUMEATTRIBUTESCLASS   REASON   AGE
pvc-3112fe21-4c14-48db-bc4b-af774857bbc6   1Gi        RWX            Delete           Bound    default/app-cephfs-pvc            rook-cephfs    <unset>                          4m27s
pvc-bdd55c1f-cb29-465c-917a-b4d04f91ae67   1Gi        RWX            Delete           Bound    default/app-cephfs-pvc-restored   rook-cephfs    <unset>                          16s

ubuntu@rookceph-lab-juju:~$ kubectl -n default logs pod/app-restore-verifier
=== Verifying restored CephFS PVC contents ===
total 5
drwxr-xr-x    2 root     root             1 Dec 16 08:01 .
drwxr-xr-x    1 root     root          4096 Dec 16 08:03 ..
-rw-r--r--    1 root     root            50 Dec 16 07:59 hello-rookceph.txt
Hello Rook CephFS! timestamp=2026-12-16T07:59:40Z
```

### 6. 重建 `/data/hello-rookceph.txt`、Ceph 健康與 `snap-stage3` 檢查點實測

```text
ubuntu@rookceph-lab-juju:~$ kubectl -n default rollout restart deploy/app-cephfs-demo && kubectl -n default rollout status deploy/app-cephfs-demo --timeout=120s
deployment.apps/app-cephfs-demo restarted
Waiting for deployment spec update to be observed...
Waiting for deployment spec update to be observed...
Waiting for deployment "app-cephfs-demo" rollout to finish: 0 out of 1 new replicas have been updated...
Waiting for deployment "app-cephfs-demo" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "app-cephfs-demo" rollout to finish: 1 old replicas are pending termination...
deployment "app-cephfs-demo" successfully rolled out

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- cat /data/hello-rookceph.txt
Hello Rook CephFS! timestamp=2026-12-16T08:04:18Z

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
  cluster:
    id:     21ff1d6f-709f-466e-82d4-3e4460ebb5b8
    health: HEALTH_OK
            (muted: AUTH_INSECURE_CLIENT_KEY_TYPE AUTH_INSECURE_KEYS_ALLOWED AUTH_INSECURE_KEYS_CREATABLE AUTH_INSECURE_ROTATING_SERVICE_KEY_TYPE)
 
  services:
    mon: 3 daemons, quorum a,b,c (age 30m) [leader: a]
    mgr: a(active, since 39m), standbys: b
    mds: 1/1 daemons up, 1 hot standby
    osd: 6 osds: 6 up (since 31m), 6 in (since 32m)
 
  data:
    volumes: 1/1 healthy
    pools:   3 pools, 65 pgs
    objects: 37 objects, 1.0 MiB
    usage:   163 MiB used, 36 GiB / 36 GiB avail
    pgs:     65 active+clean
 
  io:
    client:   1.1 KiB/s rd, 341 B/s wr, 1 op/s rd, 0 op/s wr

vincent@demo-ubuntu:~$ lxc exec rookceph-lab-juju -- systemctl status rook-app-pf.service --no-pager
● rook-app-pf.service - /snap/bin/kubectl -n default port-forward --address 0.0.0.0 svc/app-cephfs-demo 8080:8080
     Loaded: loaded (/run/systemd/transient/rook-app-pf.service; transient)
  Transient: yes
     Active: active (running) since Wed 2026-12-16 08:04:25 UTC; 2s ago
   Main PID: 19283 (kubectl)
      Tasks: 0 (limit: 2177)
     Memory: 12.0K (peak: 12.0M)
        CPU: 50ms
     CGroup: /system.slice/rook-app-pf.service
             ‣ 19283 /snap/kubectl/3882/kubectl -n default port-forward --address 0.0.0.0 svc/app-cephfs-demo 8080:8080

Dec 16 08:04:25 rookceph-lab-juju systemd[1]: Started rook-app-pf.service - /snap/bin/kubectl -n default port-forward --address 0.0.0.0 svc/app-cephfs-demo 8080:8080.

vincent@demo-ubuntu:~$ curl -sI http://10.28.93.233:8080
HTTP/1.0 200 OK
Server: BaseHTTP/0.6 Python/3.12.16
Date: Wed, 16 Dec 2026 08:04:27 GMT
Content-Type: text/html; charset=utf-8

vincent@demo-ubuntu:~$ for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do echo "=== VM ${vm} ==="; lxc info "${vm}" | grep "snap-stage3"; done
=== VM rookceph-lab-juju ===
| snap-stage3 | 2026/12/16 16:04 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-1 ===
| snap-stage3 | 2026/12/16 16:04 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-2 ===
| snap-stage3 | 2026/12/16 16:04 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-3 ===
| snap-stage3 | 2026/12/16 16:04 CST |            | NO       |                  |

vincent@demo-ubuntu:~$ for node in 1 2 3; do for slot in a b; do echo "=== OSD rookceph-lab-osd-${node}${slot} ==="; lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage3"; done; done
=== OSD rookceph-lab-osd-1a ===
| snap-stage3 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-1b ===
| snap-stage3 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-2a ===
| snap-stage3 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-2b ===
| snap-stage3 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-3a ===
| snap-stage3 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-3b ===
| snap-stage3 |             | 0001/01/01 08:06 LMT |
```

---

完成以上項目後，即可前往 **[階段 4：從 Kubernetes 叢集外部掛載 CephFS PV（Juju 主控台實戰）](04_juju_vm_cephfs_mount.md)**。
