# 05｜階段 5：僅 Ceph 服務損毀之叢集快速重建（原 3 節點與 `/var/lib/rook` 存活）

> **適用環境**：LXD 宿主機（`demo-ubuntu`）＋ `rookceph-lab-juju` 主控台 VM（`10.28.93.233`）＋ 原 3 台 Kubernetes 節點 VM（`rookceph-lab-k8s-1..3`，保留 `/var/lib/rook/mon-*`）＋ `btrfs-pool` 內 6 顆 `6GB` OSD 獨立裸碟（延續階段 4 `snap-stage4`）  
> **使用軟體來源**：`kubectl`（`v1.35.11`）、Rook Operator（`v1.21.1`：`crds.yaml`、`common.yaml`、`csi-operator.yaml`、`operator.yaml`、`toolbox.yaml`）、Ceph（`quay.io/ceph/ceph:v20.2.4`）、`curl`、`systemctl`  
> **配套宣告檔**：[`manifests/01-cluster.yaml`](manifests/01-cluster.yaml)、[`manifests/02-filesystem.yaml`](manifests/02-filesystem.yaml)、[`manifests/05-app-pvc-pod.yaml`](manifests/05-app-pvc-pod.yaml)  
> **配套腳本**：[`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh)  
> **實作與驗證狀態**：本指南**已於 2026-12-16 在測試機完成端到端實機驗證並更新 `snap-stage5` 檢查點**（`./scripts/rookceph_lab.sh verify all` 實測 `PASS=23 FAIL=0`）。實測同時捕捉到 **`rook-ceph-mon-endpoints` 映射未先還原導致 `mon-a`/`mon-b` 交換節點的實戰踩坑與修正**，並驗證在原 3 節點 IP 與 `/var/lib/rook` 存活條件下，**無需 `ceph-monstore-tool` 也不需 `cephfs-data-scan`**，且**刻意不刪除 `app-cephfs-demo` Pod 與 `/mnt/app-pv` 皆會於數秒內自動恢復正常讀寫**（標準還原耗時 **3 分 19 秒**，含排錯實測總耗時 **6 分 03 秒**）。

相較於 [階段 7：全節點 OS 重建之終極災難還原](07_full_node_rebuild_dr.md) 模擬 3 台 K8s VM 徹底毀滅，本階段演練生產環境更常見的 **「控制平面誤刪／Ceph 服務層毀損（Rook Namespace 被刪除），但底層 3 台 Kubernetes 節點、節點本機 `/var/lib/rook` 與 6 顆 OSD 裸碟仍完好存活」** 場景。我們會在**刻意保留 `default` Namespace 中的 `app-cephfs-demo` 與 `app-cephfs-pvc`** 的前提下徹底刪除 `rook-ceph` 服務，捕捉應用程式與叢集外 `/mnt/app-pv` 遭遇的真實掛起錯誤，再透過從 `rookceph-lab-juju` 還原乾淨憑證與映射快速重建 Ceph 服務，實證應用程式究竟會不會在無須刪 Pod 重啟的情況下自動修復，並記錄精確復原時間（`T_start` → `T_end`）。

---

## 架構總覽與學習目標

先掌握本階段與階段 7 的關鍵差異——**「K8s 節點與 `/var/lib/rook/mon-*` 仍活著」**，代表 Monitor 歷史地圖（OSDMap / FSMap / Auth）並未遺失，只要讓 `mon-a/b/c` 精準回到原本對應的節點目錄，就能原盤直接起死回生：

```mermaid
flowchart TB
    subgraph S1["步驟 A：災難前外部備份核對 (rookceph-lab-juju)"]
        B1["確認 ~/rookceph-stage2-backup/ 齊備"]
        B2["產出乾淨 rook-ceph-mon-clean.yaml 與 rook-ceph-mon-endpoints-clean.yaml"]
    end

    subgraph S2["步驟 B：模擬僅 Ceph 服務損毀 (保留 k8s-1..3 / /var/lib/rook / App)"]
        D1["停用 Operator/CSI 並 patch finalizers，刪除 rook-ceph Namespace"]
        D2["驗證 /var/lib/rook/mon-* 與 6 顆 ceph_bluestore 完好；捕捉 :8080 與 /mnt/app-pv 阻塞錯誤"]
    end

    subgraph S3["步驟 C：原盤快速重建 (記錄 T_start)"]
        R1["套用 CRDs / Common / CSI / Operator"]
        R2["同時注入 rook-ceph-mon-clean.yaml 與 mon-endpoints-clean.yaml (a→k8s-2, b→k8s-1, c→k8s-3)"]
        R3["套用 01-cluster.yaml 與 02-filesystem.yaml → 3 MON + 6 OSD + myfs 直接 HEALTH_OK"]
    end

    subgraph S4["步驟 D：App 自動修復觀察與 snap-stage5 (記錄 T_end)"]
        A1["不刪 app-cephfs-demo 與不重掛 /mnt/app-pv 觀察"]
        A2["Kernel libceph 自動續約 mds0 caps → :8080、:8443 與 /mnt/app-pv 全數自動恢復"]
        A3["計算 T_end - T_start、更新 snap-stage5 (--reuse) 並重掛 /mnt/app-pv 供查驗"]
    end

    S1 --> S2 --> S3 --> S4
```

### 拓撲架構圖（階段 5）

![階段 5 架構圖](assets/stage5_arch.svg)

### 學習目標

完成本階段後，你將能夠：
- 釐清 **「僅 `rook-ceph` 服務損毀（節點與 `/var/lib/rook` 存活）」** 與 **「全節點 OS 重建（階段 7）」** 在復原機制、工具需求與耗時上的根本差異。
- 正確清理 Kubernetes `Secret` / `ConfigMap` 備份檔中的 `uid`、`resourceVersion`、`ownerReferences`、`creationTimestamp`、`managedFields` 欄位，產出可隨時 `kubectl apply` 的災難復原檔案。
- 理解為何刪除 `CephFilesystem` / `CephCluster` / `rook-ceph` Namespace 時會受 `finalizers`（包括 `cephfilesystem.ceph.rook.io` 與 `ceph.rook.io/disaster-protection`）保護而卡住，並學會在不觸發硬碟 wipe 的前提下安全清除 Rook 服務層。
- 避開實戰關鍵地雷：**必須同時還原 `rook-ceph-mon` Secret 與 `rook-ceph-mon-endpoints` ConfigMap（含 `mapping` 欄位）**，否則 Rook Operator 可能將 `mon-a`/`mon-b` 調度到錯誤節點，導致新建空白 `store.db` 而無法與存活的 `mon-c` 組成 Quorum。
- 透過 `dmesg` 與 HTTP 實測驗證 Linux Kernel `libceph` 用戶端在 Monitor IP（`network.provider: host`）與 FSID/金鑰不變時，如何自動重連並續約 `mds0 caps`，讓存續中的 `app-cephfs-demo` Pod 與 `/mnt/app-pv` 免重建自動恢復服務。

---

## 1. 核心觀念：為什麼保留 `/var/lib/rook` 就能「免工具原盤復活」？

> **白話一句話（階段 5 vs 階段 7 差在哪？）**：
> 階段 7（全節點毀滅）像是「點餐電腦與帳本（`/var/lib/rook/mon-*`）全部燒毀，只剩地下室 6 座冷凍庫（OSD 裸碟）」，所以必須動用 `ceph-monstore-tool` 一顆顆去冷凍庫抄寫資料回來重寫帳本。而**階段 5（僅 Ceph 服務損毀）像是「店長與服務生（`rook-ceph` Namespace 裡的 Pod）集體離職，但店裡的收銀機硬碟（`/var/lib/rook/mon-*`）和冷凍庫都好端端留在原位」**——只要請回新店長（Rook Operator）、把店名與保險箱密碼（`rook-ceph-mon`）以及**「哪台收銀機原本放哪張桌子（`rook-ceph-mon-endpoints` 的 `mapping`）」**交給他，3 個 MON、6 顆 OSD 與 `myfs` 就會直接認回原本的帳本上線。

> **白話一句話（為什麼只還原 `rook-ceph-mon` Secret 還不夠，一定要連 `rook-ceph-mon-endpoints` 一起還原？）**：
> 在本實驗室中，原本的 `mon-a` 帳本住在 `rookceph-lab-k8s-2`、`mon-b` 住在 `k8s-1`、`mon-c` 住在 `k8s-3`。如果沒有先還原記錄這份座位表的 `rook-ceph-mon-endpoints` ConfigMap，新上任的 Rook Operator 可能會依序把 `mon-a` 派去 `k8s-1`、`mon-b` 派去 `k8s-2`——結果 `mon-a` 在 `k8s-1` 找不到 `/var/lib/rook/mon-a` 而建立一本**全新空白（epoch 1）的帳本**，最後與 `k8s-3` 裡保有舊歷史（epoch 28+）的 `mon-c` 發生世代衝突而無法加入 Quorum！先還原 `rook-ceph-mon-endpoints`，就能確保 `a`、`b`、`c` 精準對位回原目錄。

---

## 2. 步驟 A：災難前外部備份核對（於 `rookceph-lab-juju`）

### 前半段流程圖：災難前備份核對、服務刪除與故障捕捉（步驟 A → 步驟 B）

![階段 5 前半段流程圖：災難前備份、Ceph 服務刪除與故障捕捉](assets/stage5_flow_failure.svg)

在動手破壞 `rook-ceph` 服務之前，先登入位於 K8s 叢集之外的 **`rookceph-lab-juju`**，核對階段 2 留存的 `~/rookceph-stage2-backup/` 目錄是否齊備，並補齊 [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml) 與 [`manifests/02-filesystem.yaml`](manifests/02-filesystem.yaml)，同時產出**清理掉叢集動態中繼欄位（`uid`、`resourceVersion`、`creationTimestamp`、`managedFields`、`ownerReferences`）** 的 `rook-ceph-mon-clean.yaml` 與 `rook-ceph-mon-endpoints-clean.yaml`。

```bash
# 在 rookceph-lab-juju 核對並補齊 ~/rookceph-stage2-backup/ 檔案
export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
cp -v ~/rookceph-lab-manifests/01-cluster.yaml ~/rookceph-lab-manifests/02-filesystem.yaml ~/rookceph-stage2-backup/
kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.ceph.fsid}{"\n"}' > ~/rookceph-stage2-backup/fsid.txt
```

接著從即時叢集或備份檔中產出乾淨可直接 `kubectl apply` 的 `rook-ceph-mon-clean.yaml` 與 `rook-ceph-mon-endpoints-clean.yaml`，並以 `--dry-run=client` 驗證格式無誤。

```bash
# 產出清理掉 uid/resourceVersion/ownerReferences 的 rook-ceph-mon-clean.yaml
kubectl -n rook-ceph get secret rook-ceph-mon -o json | python3 -c '
import json, sys, yaml
obj = json.load(sys.stdin)
for k in ("uid", "resourceVersion", "creationTimestamp", "managedFields", "ownerReferences"):
    obj["metadata"].pop(k, None)
yaml.safe_dump(obj, sys.stdout, sort_keys=False)
' > ~/rookceph-stage2-backup/rook-ceph-mon-clean.yaml

# 同步產出乾淨的 rook-ceph-mon-endpoints-clean.yaml（保留原 data 與 node mapping）
python3 - <<'PY'
import os, yaml
src = os.path.expanduser("~/rookceph-stage2-backup/rook-ceph-mon-endpoints.yaml")
dst = os.path.expanduser("~/rookceph-stage2-backup/rook-ceph-mon-endpoints-clean.yaml")
with open(src) as f:
    obj = yaml.safe_load(f)
for k in ("uid", "resourceVersion", "creationTimestamp", "managedFields", "ownerReferences"):
    obj["metadata"].pop(k, None)
with open(dst, "w") as f:
    yaml.safe_dump(obj, f, sort_keys=False)
PY

kubectl apply --dry-run=client -f ~/rookceph-stage2-backup/rook-ceph-mon-clean.yaml
kubectl apply --dry-run=client -f ~/rookceph-stage2-backup/rook-ceph-mon-endpoints-clean.yaml
ls -la ~/rookceph-stage2-backup/
```

確認災難前 `ceph status` 維持 `HEALTH_OK`（`3 mons`、`6 osds`、`myfs` 正常）且 `app-cephfs-demo`（`:8080`）、Ceph Dashboard（`:8443`）與 `/mnt/app-pv` 皆運作正常後，即可進行災難模擬。

```bash
# 記錄災難前叢集基準狀態
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
```

---

## 3. 步驟 B：模擬「僅 Ceph 服務損毀」（保留 3 節點、`/var/lib/rook` 與 App）

### 3.1 安全刪除 `rook-ceph` 服務（避免觸發硬碟 wipe 並處理 `finalizers`）

在清理前先確認兩項防呆條件：
1. [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml) **未設定** `spec.cleanupPolicy.confirmation: yes-really-destroy-data`，因此刪除 `CephCluster` 不會觸發 `rook-ceph-cleanup` 抹除磁碟或清空 `/var/lib/rook`。
2. [`manifests/02-filesystem.yaml`](manifests/02-filesystem.yaml) 已設定 `preserveFilesystemOnDelete: true`，保護底層 `myfs-metadata` 與 `myfs-replicated` 儲存池。

> [!WARNING]
> **實機實測踩坑提醒（為何直接 `kubectl delete cephfilesystem` 與 `cephcluster` 會卡住逾時？）**：
> 因為我們刻意保留 `default` Namespace 中的 `app-cephfs-pvc` 與其底層 CSI Subvolume，Rook Operator 的控制器會偵測到 `myfs` 內仍有活躍的 Subvolume 依賴，刻意將 `CephFilesystemSubVolumeGroup`（`myfs-csi`）、`CephFilesystem`（`myfs`）與 `CephCluster`（`rook-ceph`）擋在 `Deleting` 狀態；此外，`rook-ceph-mon` Secret 與 `rook-ceph-mon-endpoints` ConfigMap 也帶有 `ceph.rook.io/disaster-protection` Finalizer。
> **正確模擬方式**：先刪除 Operator、CSI Operator 與 Common 資源停用控制器，再對殘留於 `rook-ceph` 內的 CR、Secret 與 ConfigMap 清除 `finalizers`，即可迅速且不傷及底層資料地移除整個 `rook-ceph` Namespace。

```bash
# 1. 先停用 Operator、CSI Operator 與 Common 權限（--wait=false 不阻塞等待）
export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
cd ~/rookceph-lab-manifests/rook/deploy/examples
kubectl -n rook-ceph delete cephfilesystemsubvolumegroup myfs-csi --wait=false --ignore-not-found
kubectl -n rook-ceph delete cephfilesystem myfs --wait=false --ignore-not-found
kubectl -n rook-ceph delete cephcluster rook-ceph --wait=false --ignore-not-found
kubectl delete -f operator.yaml --ignore-not-found --wait=false
kubectl delete -f csi-operator.yaml --ignore-not-found --wait=false
kubectl delete -f common.yaml --ignore-not-found --wait=false
kubectl -n rook-ceph delete deploy,ds,pod,svc --all --wait=false 2>/dev/null || true

# 2. 解除卡住的 Rook/CSI CR、Secret 與 ConfigMap finalizers
for res in cephfilesystemsubvolumegroup cephfilesystem cephcluster clientprofile.csi.ceph.io cephconnection.csi.ceph.io driver.csi.ceph.io operatorconfig.csi.ceph.io secret configmap; do
  for item in $(kubectl -n rook-ceph get "${res}" -o name 2>/dev/null); do
    kubectl -n rook-ceph patch "${item}" --type=merge -p '{"metadata":{"finalizers":null}}' 2>/dev/null || true
  done
done

# 3. 刪除 rook-ceph Namespace 並確認已徹底消失（NotFound）
kubectl delete ns rook-ceph --ignore-not-found --timeout=60s || true
kubectl get ns rook-ceph
```

### 3.2 驗證底層 `/var/lib/rook`、6 顆裸碟與 `default` App 完好留存，並捕捉真實錯誤

在 **LXD 宿主機（`demo-ubuntu`）** 確認 3 台 K8s 節點的 `/var/lib/rook/mon-*` 目錄與 6 顆 `ceph_bluestore` 裸碟絲毫未損，同時確認 `default` Namespace 的 `app-cephfs-demo`、`app-cephfs-pvc` 與 `PV` 皆保持原狀。

```bash
# 1. 在 demo-ubuntu 驗證 k8s-1..3 的 /var/lib/rook 與 6 顆 OSD 裸碟完好
for n in 1 2 3; do
  echo "--- rookceph-lab-k8s-${n} ---"
  lxc exec "rookceph-lab-k8s-${n}" -- ls -la /var/lib/rook
  lxc exec "rookceph-lab-k8s-${n}" -- lsblk -o NAME,SIZE,TYPE,FSTYPE /dev/sdb /dev/sdc
done

# 2. 確認 default Namespace 的 App、PVC、PV 刻意保留未刪
lxc exec rookceph-lab-juju -- su - ubuntu -c '
  export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
  kubectl -n default get pods,pvc,pv,svc -o wide
'
```

接著立刻實測並記錄 Ceph 服務完全消失後，對外服務（`:8080`、`:8443`）與外部掛載點（`/mnt/app-pv`）出現的真實故障現象（務必加上 `timeout` / `-m` 防止 VFS 永久阻塞）：

```bash
# 3. 捕捉 Web App (:8080) 與 Pod 內部 /data 存取超時錯誤
curl -sS -i -m 8 http://10.28.93.233:8080 || echo "CURL_8080_EXIT=$?"
lxc exec rookceph-lab-juju -- su - ubuntu -c '
  export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
  timeout 8 kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data || echo "EXEC_EXIT=$?"
'

# 4. 捕捉 Dashboard (:8443) 轉發失敗與 systemd auto-restart 狀態
curl -skI -m 5 https://10.28.93.233:8443 || echo "CURL_8443_EXIT=$?"
lxc exec rookceph-lab-juju -- systemctl status rook-dashboard-pf.service --no-pager -n 10

# 5. 捕捉 rookceph-lab-juju:/mnt/app-pv 阻塞超時與雙邊 Kernel dmesg 訊息
lxc exec rookceph-lab-juju -- bash -c '
  timeout 8 ls -la /mnt/app-pv || echo "JUJU_LS_EXIT=$?"
  timeout 8 cat /mnt/app-pv/app-time.txt || echo "JUJU_CAT_EXIT=$?"
  dmesg -T | grep -iE "ceph|libceph" | tail -n 10
'
lxc exec rookceph-lab-k8s-3 -- dmesg -T | grep -iE "ceph|libceph" | tail -n 10
```

實機觀察結果重點：
- **`app-cephfs-demo` Pod 維持 `1/1 Running`**：因 Kubernetes `livenessProbe`/`readinessProbe` 僅探測 `/healthz`（未存取 `/data`），Pod 不會自發重啟；但任何讀寫 `/data` 的請求（`curl :8080` 或 `kubectl exec ls /data`）皆會在 Linux Kernel CephFS VFS 層卡住直至逾時（`curl: (28) Operation timed out`，`EXEC_EXIT=124`）。
- **核心日誌（`dmesg`）**：`k8s-3` 與 `rookceph-lab-juju` 均持續記錄 `libceph: monX ... socket closed (con state V1_BANNER)` 與 `mds0 ... socket closed`。
- **Dashboard 轉發服務**：`rook-dashboard-pf.service` 因 `rook-ceph` Service 消失進入 `activating (auto-restart)`，`curl -skI` 回傳失敗（exit `7` / `35`）。

---

## 4. 步驟 C：啟動還原與精確計時（`T_start` → 原盤復活）

### 後半段流程圖：成對憑證還原、App 自動修復與計時驗收（步驟 C → 步驟 D）

![階段 5 後半段流程圖：成對憑證還原、App 自動修復與計時驗收](assets/stage5_flow_recovery.svg)

### 4.1 記錄起點時間 `T_start` 並依序重建 Rook 基礎層

回到 **`rookceph-lab-juju`**，記錄災難復原起點時間 **`T_start`**，並依序套用 `crds.yaml`（使用 `--server-side` 避免 CRD annotation 超過 262KB 上限）、`common.yaml`、`csi-operator.yaml` 與 `operator.yaml`。

```bash
# 1. 記錄還原精確起點時間 T_start（UTC）
export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
T_start=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
echo "T_start=${T_start}"

# 2. 重建 Rook Operator 與 CSI Operator
cd ~/rookceph-lab-manifests/rook/deploy/examples
kubectl apply --server-side -f crds.yaml
kubectl apply -f common.yaml
kubectl apply -f csi-operator.yaml
kubectl apply -f operator.yaml
kubectl -n rook-ceph wait --for=condition=Ready pod -l app=rook-ceph-operator --timeout=180s
```

### 4.2 同時還原 `rook-ceph-mon` Secret 與 `rook-ceph-mon-endpoints` ConfigMap，再套用叢集宣告

> [!IMPORTANT]
> **實戰關鍵避坑（必須同時注入 `rook-ceph-mon-clean.yaml` 與 `rook-ceph-mon-endpoints-clean.yaml`）**：
> 本次實測第一次還原時，若僅套用 `rook-ceph-mon-clean.yaml` 而未預先還原 `rook-ceph-mon-endpoints-clean.yaml`，Rook Operator 依隨機順序先在 `k8s-1` 起出 `mon-a`、在 `k8s-2` 起出 `mon-b`（與原本 `a→k8s-2`、`b→k8s-1` 相反），導致兩個新建 `mon` 建立空白 `store.db`（epoch 1），進而使保留真實資料的 `k8s-3`（`mon-c`，epoch 28+）卡在 `failed to find initial monitor c in mon map`！
> 因此，在套用 `01-cluster.yaml` 之前，**務必先將 `rook-ceph-mon-clean.yaml` 與 `rook-ceph-mon-endpoints-clean.yaml` 兩者一併套入 `rook-ceph` Namespace**，鎖定原有的 `a→k8s-2`、`b→k8s-1`、`c→k8s-3` 節點對應關係。

```bash
# 3. 還原備份的身分憑證 (Secret) 與節點對映表 (ConfigMap)
kubectl apply -f ~/rookceph-stage2-backup/rook-ceph-mon-clean.yaml
kubectl apply -f ~/rookceph-stage2-backup/rook-ceph-mon-endpoints-clean.yaml

# 4. 套用 01-cluster.yaml 與 toolbox.yaml，等待 CephCluster 進入 Ready
kubectl apply -f ~/rookceph-stage2-backup/01-cluster.yaml
kubectl apply -f ~/rookceph-lab-manifests/rook/deploy/examples/toolbox.yaml
kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephcluster/rook-ceph --timeout=240s
```

接著套用 `02-filesystem.yaml` 喚起 `rook-ceph-mds-myfs-a` 與 `rook-ceph-mds-myfs-b`，確認 **全程無需執行 `ceph-monstore-tool` 也不需 `cephfs-data-scan`**，3 個 MON、6 顆 OSD 與 `myfs` 即直接恢復 `HEALTH_OK`。

```bash
# 5. 套用 02-filesystem.yaml 恢復 myfs MDS 並驗證 HEALTH_OK
kubectl apply -f ~/rookceph-stage2-backup/02-filesystem.yaml
kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephfilesystem/myfs --timeout=180s
kubectl -n rook-ceph wait --for=jsonpath='{.status.ceph.health}'=HEALTH_OK cephcluster/rook-ceph --timeout=180s

kubectl -n rook-ceph get cephcluster,cephfilesystem,pods -l app=rook-ceph-mds
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd tree
```

### 4.3 確認 `rook-dashboard-pf.service`（`:8443`）自動恢復與 `/api/auth` 登入驗證

由於 `rook-dashboard-pf.service` 在先前部署時已設定 `Restart=always`，一旦 `rook-ceph-mgr-dashboard` Service 與 Pod 重建完成，轉發服務便自動連通。回到 **`demo-ubuntu`** 測試 HTTPS `8443` 與 `/api/auth` 登入：

```bash
# 確認 Dashboard Port-Forward 服務恢復 active 且 /api/auth 可取得 JWT Token
lxc exec rookceph-lab-juju -- systemctl status rook-dashboard-pf.service --no-pager -n 10
curl -skI https://10.28.93.233:8443

DASH_PW=$(lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o jsonpath='{.data.password}' | base64 --decode")
curl -sk -o /tmp/dash_auth.json -w "API_AUTH_HTTP=%{http_code}\n" \
  -X POST https://10.28.93.233:8443/api/auth \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/vnd.ceph.api.v1.0+json' \
  -d "{\"username\":\"admin\",\"password\":\"${DASH_PW}\"}"
rm -f /tmp/dash_auth.json
```

---

## 5. 步驟 D：關鍵觀察實錄——不刪 App 會不會自動修復？與還原計時

### 5.1 實測觀察：`app-cephfs-demo` 與 `/mnt/app-pv` 免重啟自動恢復！

在 Ceph 恢復 `HEALTH_OK` 與 `myfs` 就緒後，**刻意不刪除也不重啟 `app-cephfs-demo` Pod，也不重新掛載 `rookceph-lab-juju:/mnt/app-pv`**，直接向 `http://10.28.93.233:8080` 發送請求並於雙邊檢視檔案與 `dmesg` 核心日誌：

```bash
# 1. 不刪 Pod 直接驗證 Web App (:8080) 與 Pod 內部 /data 狀態
T_end=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
echo "T_end=${T_end}"
curl -sS -i -m 8 http://10.28.93.233:8080 | head -n 10
curl -s http://10.28.93.233:8080 | grep -E "app-time.txt|hello-rookceph.txt|from-juju-vm.txt"

lxc exec rookceph-lab-juju -- su - ubuntu -c '
  export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
  kubectl -n default get pods,pvc,pv -o wide
  kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data
  kubectl -n default exec deploy/app-cephfs-demo -- cat /data/hello-rookceph.txt /data/app-time.txt /data/from-juju-vm.txt
'

# 2. 不卸載也不重掛，直接驗證 rookceph-lab-juju:/mnt/app-pv 是否自動恢復
lxc exec rookceph-lab-juju -- bash -c '
  df -Th /mnt/app-pv
  cat /mnt/app-pv/hello-rookceph.txt /mnt/app-pv/app-time.txt /mnt/app-pv/from-juju-vm.txt
  dmesg -T | grep -iE "ceph|libceph" | tail -n 15
'

# 3. 查看 app-cephfs-demo 所在節點 (k8s-3) 的核心自動重連紀錄
lxc exec rookceph-lab-k8s-3 -- dmesg -T | grep -iE "ceph|libceph" | tail -n 15
```

#### 關鍵現象結論與原理剖析

**實測結論：會自動修復！** 原本維持 `Running`（未重啟、未重建）的 `app-cephfs-demo-f4f4b9d59-j2mfv` Pod 與 `rookceph-lab-juju:/mnt/app-pv` 在 `myfs` 上線後立即自動恢復正常讀寫，`curl -sS -i http://10.28.93.233:8080` 直接回傳 `HTTP/1.0 200 OK` 並完整呈現 3 份測試檔（`app-time.txt`、`from-juju-vm.txt`、`hello-rookceph.txt`）。

從 `k8s-3` 與 `rookceph-lab-juju` 擷取到的真實 `dmesg` 可清楚看見自動復原的底層機制：
1. **Monitor IP 與憑證身分未變**：因 [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml) 採用 `network.provider: host`，3 個 MON 恢復後依然綁定於原節點 IP（`10.28.93.168`、`10.28.93.114`、`10.28.93.135`），且還原後的叢集保有相同 `FSID`（`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）與 CephX 金鑰。
2. **Kernel `libceph` 自動刷新叢集地圖並踢除舊 Peer Nonce**：`dmesg` 記錄到 `libceph: wrong peer, want (1)10.28.93.114:6807/1120560972, got (1)10.28.93.114:6807/2241851816`，緊接著 Kernel 收到最新 `OSDMap`（`e61` → `e69`，`osd0..5 down` → `osd0..5 up`）與 `MDSMap`。
3. **CephFS Session 自動續約（`mds0 caps renewed`）**：Linux 核心模組向新上線的 `mds0` 續約檔案鎖定權限（`ceph: [21ff1d6f-709f-466e-82d4-3e4460ebb5b8 ...]: mds0 caps renewed`），原本卡在 VFS 等待隊列中的 `os.listdir('/data')` 與 `/mnt/app-pv` I/O 隨即解鎖成功。

> [!TIP]
> **何時不會自動恢復、需要刪除舊 Pod 重建？**
> 本實驗室因採用 `network.provider: host`（MON IP 不變）且保留原節點 `/var/lib/rook`（CephFS Session/Inode 狀態未重建），因此核心掛載能自動重連。若生產環境採用 **Pod IP（無 Host Network）** 導致 MON IP 全部改變，或因 **Blocklist**／MDS 逾時逐出客戶端（Client Eviction），已掛載的 Pod 會停留在 stale mount 狀態，此時才需要執行 `kubectl delete pod`（或 `rollout restart`）由 kubelet 重新掛載。

### 5.2 實測復原時間指標紀錄（`T_start` → `T_end`）

以下時間皆為本次於測試機實際執行記錄之真實 UTC 時間戳記：

| 指標名稱 | 起訖時間戳記（UTC） | 實測耗時 | 說明 |
| :--- | :---: | :---: | :--- |
| **含實戰踩坑總耗時（`T_end - T_start`）** | `11:32:30Z` → `11:38:33Z` | **6 分 03 秒**（`363` 秒） | 包含首次未預先還原 `rook-ceph-mon-endpoints` 導致 `mon-a`/`mon-b` 交換節點之診斷、清理錯置目錄與重新啟動 Operator |
| **標準一次到位耗時（`T_end - T_clean_start`）** | `11:35:14Z` → `11:38:33Z` | **3 分 19 秒**（`199` 秒） | 在正確同時注入 `rook-ceph-mon-clean.yaml` 與 `rook-ceph-mon-endpoints-clean.yaml` 後，從 Operator 上線、3 MON/6 OSD/MDS 恢復 `HEALTH_OK` 至 `:8080` App 自動讀出資料之純還原時間 |

---

## 6. 更新 `snap-stage5` 檢查點與全實驗室自動化驗證

確認叢集維持 `HEALTH_OK`、`:8080` 與 `:8443` 響應正常且 `/mnt/app-pv` 讀寫無誤後，比照階段 4 規範**先卸載 `/mnt/app-pv`**，再使用 `--reuse` 為 4 台 VM（`rookceph-lab-juju`、`rookceph-lab-k8s-1..3`）與 6 顆 OSD Volume 建立／更新 **`snap-stage5`** 快照，完成後重掛 `/mnt/app-pv` 供人工覆核，並執行 [`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh) 驗證全階段。

```bash
# 1. 先於 rookceph-lab-juju 安全卸載 /mnt/app-pv
lxc exec rookceph-lab-juju -- su - ubuntu -c "sudo umount /mnt/app-pv && mountpoint -q /mnt/app-pv || echo 'Unmounted cleanly'"

# 2. 使用 --reuse 更新 4 台 VM 與 6 顆 OSD Volume 的 snap-stage5 快照
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  lxc snapshot "${vm}" snap-stage5 --reuse
done
for node in 1 2 3; do
  for slot in a b; do
    lxc storage volume snapshot btrfs-pool "rookceph-lab-osd-${node}${slot}" snap-stage5 --reuse
  done
done

# 3. 驗證 snap-stage5 已建立後，重掛 /mnt/app-pv 供人工查驗
lxc exec rookceph-lab-juju -- su - ubuntu -c '
  export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
  PV_NAME=$(kubectl -n default get pvc app-cephfs-pvc -o jsonpath="{.spec.volumeName}")
  SUBVOL_PATH=$(kubectl get pv "${PV_NAME}" -o jsonpath="{.spec.csi.volumeAttributes.subvolumePath}")
  FSID=$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath="{.status.ceph.fsid}")
  MON_ADDRS=$(kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath="{.data.data}" | sed "s/[a-zA-Z0-9_-]*=//g; s/,/\//g")
  CSI_USER=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath="{.data.userID}" | base64 -d)
  sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=${SUBVOL_PATH}" /mnt/app-pv -o "mon_addr=${MON_ADDRS},secretfile=/etc/ceph/csi-node.secret"
  df -Th /mnt/app-pv && ls -la /mnt/app-pv
'

# 4. 執行自動化腳本全數檢查（預期 PASS=23 FAIL=0）
./scripts/rookceph_lab.sh status
./scripts/rookceph_lab.sh verify all
```

---

## 階段 5 驗收清單（Checklist）

- [x] 已於 `rookceph-lab-juju:~/rookceph-stage2-backup/` 核對齊備所有備份檔案（含 `01-cluster.yaml`、`02-filesystem.yaml`、`rook-ceph-admin-keyring.yaml`、`rook-csi-cephfs-node.yaml`、`rook-ceph-mon-endpoints.yaml`），並產出清理動態欄位的 `rook-ceph-mon-clean.yaml` 與 `rook-ceph-mon-endpoints-clean.yaml`。
- [x] 已於不觸發硬碟 wipe 且保留 3 台 `rookceph-lab-k8s-1..3`、`/var/lib/rook/mon-*`、6 顆 `ceph_bluestore` 裸碟與 `default` Namespace（`app-cephfs-demo`、`app-cephfs-pvc`）的情況下刪除 `rook-ceph` Namespace，並實測捕捉 `:8080` 超時（exit `28`）、`:8443` 失敗、`rook-dashboard-pf` 自動重啟及 `/mnt/app-pv` 阻塞（exit `124`）等真實錯誤。
- [x] 已依序重建 `crds` / `common` / `csi-operator` / `operator`、還原 `rook-ceph-mon-clean.yaml` 與 `rook-ceph-mon-endpoints-clean.yaml`，並套用 `01-cluster.yaml` 與 `02-filesystem.yaml`；驗證在**無需 `ceph-monstore-tool` 也不需 `cephfs-data-scan`** 下，3 MON + 6 OSD + `myfs` 直接恢復 `HEALTH_OK`。
- [x] 已驗證 `rook-dashboard-pf.service`（`:8443`）自動恢復連通（`HTTP/1.1 200 OK`）且 `/api/auth` 回傳 `201` 成功登入。
- [x] 已完成關鍵觀察：**刻意不刪 `app-cephfs-demo` Pod 與不重掛 `/mnt/app-pv` 皆於數秒內自動修復**（`dmesg` 實測 `mds0 caps renewed`），`:8080` 與 `/mnt/app-pv` 皆讀回 `hello-rookceph.txt`、`app-time.txt` 與 `from-juju-vm.txt`；實測 `T_end - T_start = 6 分 03 秒`（含踩坑排錯）、標準一次到位 `3 分 19 秒`。
- [x] 已先卸載 `/mnt/app-pv`、使用 `--reuse` 更新 4 台 VM 與 6 顆 OSD 卷的 `snap-stage5`、重掛 `/mnt/app-pv` 供查驗，並通過 `./scripts/rookceph_lab.sh verify all`（`PASS=23 FAIL=0`）。

---

## 宿主機人工驗證指令（於 demo-ubuntu 執行）

以下指令可直接於 LXD 宿主機（`vincent@demo-ubuntu`）複製執行，覆核階段 5 重建後的 `rook-ceph` 健康度、原有 `app-cephfs-demo` Pod 未重建且正常服務、`/mnt/app-pv` 掛載內容、`:8080`/`:8443` 回應與 `snap-stage5` 檢查點：

```bash
# 1. 檢查 4 台實驗室 VM 狀態與 snap-stage5 快照（含 6 顆 OSD 卷）
lxc list rookceph-lab- -c ns4tS
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== VM ${vm} ==="
  lxc info "${vm}" | grep "snap-stage5"
done
for node in 1 2 3; do
  for slot in a b; do
    echo "=== OSD rookceph-lab-osd-${node}${slot} ==="
    lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage5"
  done
done

# 2. 檢查 rook-ceph 叢集健康、3 MON 節點對應與 myfs 狀態（FSID 應維持 21ff1d6f-709f-466e-82d4-3e4460ebb5b8）
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph get cephcluster,cephfilesystem"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph get pods -l app=rook-ceph-mon -o wide"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status"

# 3. 檢查原 app-cephfs-demo Pod 與 PVC 未重建（AGE 維持數小時）且可讀出 3 份檔案，以及 /mnt/app-pv
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default get pods,pvc,pv"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl -n default exec deploy/app-cephfs-demo -- cat /data/hello-rookceph.txt /data/app-time.txt /data/from-juju-vm.txt"
lxc exec rookceph-lab-juju -- bash -c "df -Th /mnt/app-pv && cat /mnt/app-pv/hello-rookceph.txt /mnt/app-pv/app-time.txt /mnt/app-pv/from-juju-vm.txt"

# 4. 檢查 Web App (:8080) 與 Ceph Dashboard (:8443) 轉發與登入驗證
lxc exec rookceph-lab-juju -- systemctl status rook-app-pf.service rook-dashboard-pf.service --no-pager -n 5
curl -sI http://10.28.93.233:8080
curl -s http://10.28.93.233:8080 | grep -E "app-time.txt|hello-rookceph.txt|from-juju-vm.txt"
curl -skI https://10.28.93.233:8443
```

### 從 MacBook Air 瀏覽器檢視服務（`http://localhost:8080` 與 `https://localhost:8443`）

1. **於 MacBook Air 本機終端機建立 SSH Tunnel 連往 `demo-ubuntu`（`100.69.198.82`）**：

   ```bash
   ssh -N -L 8080:10.28.93.233:8080 -L 8443:10.28.93.233:8443 vincent@100.69.198.82
   ```

2. **於 MacBook Air 瀏覽器開啟驗證**：
   - `http://localhost:8080`：確認頁面列出 `app-time.txt`、`from-juju-vm.txt` 與 `hello-rookceph.txt` 3 份檔案。
   - `https://localhost:8443`：以 `admin` 與 `rook-ceph-dashboard-password` Secret 密碼登入（注意重建後的 `rook-ceph-dashboard-password` 為本次 Rook Operator 新產生之密碼，請執行 `kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o jsonpath='{.data.password}' | base64 --decode && echo` 取得），確認叢集狀態為綠燈 `HEALTH_OK`。

   以下為實際於 MacBook Air 瀏覽器驗證階段 5 原盤快速重建後 Ceph Dashboard 之實機截圖：

   - **Ceph Dashboard `Overview`（`https://localhost:8443`）**：`Details` 顯示 `Cluster ID: 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`，`Status` 為綠燈 `Cluster`，`Capacity` 維持原資料量 `0.47% of 36 GiB`（`Used: 172.3 MiB`），`Inventory` 顯示 `3 Hosts`、`3 Monitors`、`2 Managers`（1 active + 1 standby）與 `6 OSDs` 全數在線正常：

     ![階段 5 原盤重建後 Ceph Dashboard Overview 叢集健康總覽](assets/stage5_dashboard_overview.png)

   - **Ceph Dashboard `File / File Systems`**：`myfs` 為 `Enabled` 且建立時間 **`Created: 4 hours ago`**，`Clients: 3`，Rank `0` 為 `active`（`myfs-a`，`Caps: 13`）、Rank `0-s` 為 `standby-replay`（`myfs-b`），完整保留原本的 CephFS 元資料與檔案：

     ![階段 5 原盤重建後 Ceph Dashboard File Systems (myfs) 狀態](assets/stage5_dashboard_myfs.png)

   > [!IMPORTANT]
   > **為什麼截圖中的 `Cluster ID` 與 `Created` 時間能直接證明「接回原本的叢集與資料」？**
   >
   > 1. **唯一識別碼完全一致（`Details → Cluster ID: 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）**：此 `Cluster ID`（即 Ceph `FSID`）與 [階段 2](02_rook_ceph_deployment.md)、[階段 3](03_app_dynamic_pv_and_snapshot.md) 及 [階段 4](04_juju_vm_cephfs_mount.md) 的原叢集 `FSID` 完全相同，直接證明重建後的 `rook-ceph` 服務接回的是**原本的 Ceph 叢集與 6 顆 OSD 既有資料**，而非重新初始化的全新空叢集（對照 [階段 7](07_full_node_rebuild_dr.md) 反面實測：若未先還原 `rook-ceph-mon` Secret 裡的原 `FSID`，Operator 會抽出截然不同的新隨機 `FSID`，例如 `e6c8f6bb-ed46-4c0a-bb87-d97ec7e836b1`，且無法納管既有 `ceph_bluestore` 裸碟）。
   > 2. **檔案系統歷史延續（`File / File Systems` → `myfs` `Created: 4 hours ago`）**：雖然 `rook-ceph` Namespace 是在幾分鐘前才剛重新建立，但 Dashboard 顯示 `myfs` 的建立時間依然是 **4 小時前（`4 hours ago`）**，正是階段 2 最初建立 `myfs` 的真實時間戳記——證實 `CephFilesystem` 直接從既有 `/var/lib/rook/mon-*` 與 `myfs-metadata` Pool 接回原檔案系統狀態。

   #### 跨階段 Cluster ID（`FSID`）前後逐字比對驗收表

   | 檢查階段與來源 | 查詢指令 / 檢視介面 | 實測 Cluster ID（`FSID`） | 比對判定 |
   | :--- | :--- | :--- | :---: |
   | **階段 2（創始部署基準）** | Dashboard `Overview → Details → Cluster ID` / `ceph status` | `21ff1d6f-709f-466e-82d4-3e4460ebb5b8` | 基準身分證 |
   | **階段 3（動態 PV / `myfs`）** | `kubectl -n rook-ceph get cephcluster` / `ceph status` | `21ff1d6f-709f-466e-82d4-3e4460ebb5b8` | 100% 一致 |
   | **階段 4（外部 `mount.ceph`）** | `df -Th /mnt/app-pv`（`csi-cephfs-node.1@<FSID>.myfs=...`） | `21ff1d6f-709f-466e-82d4-3e4460ebb5b8` | 100% 一致 |
   | **階段 5 災難前外部備份** | `~/rookceph-stage2-backup/fsid.txt` & `rook-ceph-mon-clean.yaml`（`MjFmZjFk...` 解碼） | `21ff1d6f-709f-466e-82d4-3e4460ebb5b8` | 100% 一致 |
   | **階段 5 原盤重建後（Dashboard / CLI / Kernel）** | Dashboard `Cluster ID` / `ceph status` / `dmesg`（`mds0 caps renewed`） | `21ff1d6f-709f-466e-82d4-3e4460ebb5b8` | **原叢集與資料延續成立** |

---

## 實機驗證日誌（Stage 5）

以下為 `2026-12-16` 於測試機（`demo-ubuntu` ＋ `rookceph-lab-juju` ＋ `rookceph-lab-k8s-1..3`）實際執行之未經修改終端輸出日誌（已依隔離規範僅涵蓋 `rookceph-lab-*` 與 `btrfs-pool`）。

### 1. 步驟 A：災難前備份核對與清理檔產出

```text
ubuntu@rookceph-lab-juju:~$ export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
ubuntu@rookceph-lab-juju:~$ cp -v ~/rookceph-lab-manifests/01-cluster.yaml ~/rookceph-lab-manifests/02-filesystem.yaml ~/rookceph-stage2-backup/
'/home/ubuntu/rookceph-lab-manifests/01-cluster.yaml' -> '/home/ubuntu/rookceph-stage2-backup/01-cluster.yaml'
'/home/ubuntu/rookceph-lab-manifests/02-filesystem.yaml' -> '/home/ubuntu/rookceph-stage2-backup/02-filesystem.yaml'

ubuntu@rookceph-lab-juju:~$ kubectl apply --dry-run=client -f ~/rookceph-stage2-backup/rook-ceph-mon-clean.yaml
secret/rook-ceph-mon configured (dry run)

ubuntu@rookceph-lab-juju:~$ ls -la ~/rookceph-stage2-backup/
total 52
drwx------ 2 ubuntu ubuntu 4096 Dec 16 11:23 .
drwxr-x--- 9 ubuntu ubuntu 4096 Dec 16 07:40 ..
-rw-r--r-- 1 ubuntu ubuntu 2588 Dec 16 11:23 01-cluster.yaml
-rw-r--r-- 1 ubuntu ubuntu 1184 Dec 16 11:23 02-filesystem.yaml
-rw-rw-r-- 1 ubuntu ubuntu 1698 Dec 16 07:41 ceph-csi-config.yaml
-rw-r--r-- 1 ubuntu ubuntu   37 Dec 16 11:23 fsid.txt
-rw-rw-r-- 1 ubuntu ubuntu  672 Dec 16 07:40 rook-ceph-admin-keyring.yaml
-rw-rw-r-- 1 ubuntu ubuntu  435 Dec 16 07:40 rook-ceph-csi-config.yaml
-rw-rw-r-- 1 ubuntu ubuntu  473 Dec 16 07:40 rook-ceph-dashboard-password.yaml
-rw-r--r-- 1 ubuntu ubuntu  447 Dec 16 11:23 rook-ceph-mon-clean.yaml
-rw-rw-r-- 1 ubuntu ubuntu 1313 Dec 16 07:40 rook-ceph-mon-endpoints.yaml
-rw-rw-r-- 1 ubuntu ubuntu  750 Dec 16 07:40 rook-ceph-mon.yaml
-rw-rw-r-- 1 ubuntu ubuntu  527 Dec 16 07:40 rook-csi-cephfs-node.yaml

ubuntu@rookceph-lab-juju:~$ cat ~/rookceph-stage2-backup/rook-ceph-mon-clean.yaml
apiVersion: v1
data:
  ceph-secret: QWdBMlBDSnJPSnRITVNBQWp6bC9VOTNGcVllRGpsWlVMSXhOR0tLemhMaExYalgySVkxWkJwdWVUWnc9
  ceph-username: Y2xpZW50LmFkbWlu
  fsid: MjFmZjFkNmYtNzA5Zi00NjZlLTgyZDQtM2U0NDYwZWJiNWI4
  mon-secret: QWdBMlBDSnJSZnFCTHlBQW55WGM1Q0J1Ymc4N3EvbkQzblN4RnhiUjVRdlBtWjVDczNUM0J3ZjA1NUE9
kind: Secret
metadata:
  finalizers:
  - ceph.rook.io/disaster-protection
  name: rook-ceph-mon
  namespace: rook-ceph
type: kubernetes.io/rook
```

### 2. 步驟 B：刪除 `rook-ceph` 服務（finalizer 實測）、保留底層目錄與捕捉真實錯誤

```text
# 直接刪除 CephFilesystem / CephCluster 時受 finalizer 保護而逾時：
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph logs deploy/rook-ceph-operator --tail=8
2026-12-16 11:28:19.477525 I | file-controller: CephFilesystem "rook-ceph/myfs" will not be deleted until all dependents are removed: CephFilesystemSubVolumeGroups: [myfs-csi], filesystem subvolume groups that contain subvolumes (could be from CephFilesystem PVCs or CephNFS exports): [csi]
2026-12-16 11:28:22.813947 I | cluster-controller: CephCluster "rook-ceph/rook-ceph" will not be deleted until all dependents are removed: CephFilesystem: [myfs], CephFilesystemSubVolumeGroup: [myfs-csi]

# 停用 Operator/CSI 後 patch finalizers 並刪除 rook-ceph Namespace：
ubuntu@rookceph-lab-juju:~$ for res in cephfilesystemsubvolumegroup cephfilesystem cephcluster clientprofile.csi.ceph.io cephconnection.csi.ceph.io driver.csi.ceph.io operatorconfig.csi.ceph.io secret configmap; do for item in $(kubectl -n rook-ceph get "${res}" -o name 2>/dev/null); do kubectl -n rook-ceph patch "${item}" --type=merge -p '{"metadata":{"finalizers":null}}' 2>/dev/null || true; done; done
cephfilesystemsubvolumegroup.ceph.rook.io/myfs-csi patched
cephfilesystem.ceph.rook.io/myfs patched
cephcluster.ceph.rook.io/rook-ceph patched
clientprofile.csi.ceph.io/e1026845ad66577abae1d16671b464c8 patched
clientprofile.csi.ceph.io/rook-ceph patched
secret/rook-ceph-mon patched
configmap/kube-root-ca.crt patched (no change)
configmap/rook-ceph-mon-endpoints patched

ubuntu@rookceph-lab-juju:~$ kubectl get ns rook-ceph
Error from server (NotFound): namespaces "rook-ceph" not found
```

```text
vincent@demo-ubuntu:~$ for n in 1 2 3; do echo "--- rookceph-lab-k8s-${n} ---"; lxc exec "rookceph-lab-k8s-${n}" -- ls -la /var/lib/rook; lxc exec "rookceph-lab-k8s-${n}" -- lsblk -o NAME,SIZE,TYPE,FSTYPE /dev/sdb /dev/sdc; done
--- rookceph-lab-k8s-1 ---
total 20
drwxr-xr-x  5 root root 4096 Dec 16 07:22 .
drwxr-xr-x 49 root root 4096 Dec 16 07:22 ..
drwxr-xr-x  2  167  167 4096 Dec 16 11:29 exporter
drwxr-xr-x  3 root root 4096 Dec 16 07:22 mon-b
drwxr-xr-x  6 root root 4096 Dec 16 07:32 rook-ceph
NAME SIZE TYPE FSTYPE
sdb    6G disk ceph_bluestore
sdc    6G disk ceph_bluestore
--- rookceph-lab-k8s-2 ---
total 20
drwxr-xr-x  5 root root 4096 Dec 16 07:23 .
drwxr-xr-x 49 root root 4096 Dec 16 07:43 ..
drwxr-xr-x  2  167  167 4096 Dec 16 11:29 exporter
drwxr-xr-x  3 root root 4096 Dec 16 07:23 mon-a
drwxr-xr-x  6 root root 4096 Dec 16 07:32 rook-ceph
NAME SIZE TYPE FSTYPE
sdb    6G disk ceph_bluestore
sdc    6G disk ceph_bluestore
--- rookceph-lab-k8s-3 ---
total 20
drwxr-xr-x  5 root root 4096 Dec 16 07:23 .
drwxr-xr-x 49 root root 4096 Dec 16 07:35 ..
drwxr-xr-x  2  167  167 4096 Dec 16 11:29 exporter
drwxr-xr-x  3 root root 4096 Dec 16 07:23 mon-c
drwxr-xr-x  6 root root 4096 Dec 16 07:32 rook-ceph
NAME SIZE TYPE FSTYPE
sdb    6G disk ceph_bluestore
sdc    6G disk ceph_bluestore

ubuntu@rookceph-lab-juju:~$ kubectl -n default get pods,pvc,pv,svc -o wide
NAME                                  READY   STATUS      RESTARTS      AGE     IP          NODE                 NOMINATED NODE   READINESS GATES
pod/app-cephfs-demo-f4f4b9d59-j2mfv   1/1     Running     1 (21m ago)   3h26m   10.1.0.61   rookceph-lab-k8s-3   <none>           <none>
pod/app-restore-verifier              0/1     Completed   0             3h27m   <none>      rookceph-lab-k8s-3   <none>           <none>

NAME                                            STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE     VOLUMEMODE
persistentvolumeclaim/app-cephfs-pvc            Bound    pvc-3112fe21-4c14-48db-bc4b-af774857bbc6   1Gi        RWX            rook-cephfs    <unset>                 3h31m   Filesystem
persistentvolumeclaim/app-cephfs-pvc-restored   Bound    pvc-bdd55c1f-cb29-465c-917a-b4d04f91ae67   1Gi        RWX            rook-cephfs    <unset>                 3h27m   Filesystem

ubuntu@rookceph-lab-juju:~$ timeout 8 kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data || echo "EXEC_EXIT=$?"
EXEC_EXIT=124

vincent@demo-ubuntu:~$ curl -sS -i -m 8 http://10.28.93.233:8080 || echo "CURL_8080_EXIT=$?"
curl: (28) Operation timed out after 8002 milliseconds with 0 bytes received
CURL_8080_EXIT=28

vincent@demo-ubuntu:~$ curl -skI -m 5 https://10.28.93.233:8443 || echo "CURL_8443_EXIT=$?"
CURL_8443_EXIT=7

ubuntu@rookceph-lab-juju:~$ sudo systemctl status rook-dashboard-pf.service --no-pager -n 4
● rook-dashboard-pf.service - /snap/bin/kubectl -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443
     Loaded: loaded (/run/systemd/transient/rook-dashboard-pf.service; transient)
  Transient: yes
     Active: activating (auto-restart) (Result: exit-code) since Wed 2026-12-16 11:31:28 UTC; 1s ago
    Process: 6250 ExecStart=/snap/bin/kubectl -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443 (code=exited, status=1/FAILURE)

ubuntu@rookceph-lab-juju:~$ timeout 8 ls -la /mnt/app-pv || echo "JUJU_LS_EXIT=$?"
JUJU_LS_EXIT=124
ubuntu@rookceph-lab-juju:~$ sudo dmesg -T | grep -iE "ceph|libceph" | tail -n 5
[Wed Dec 16 11:31:20 2026] libceph: mds0 (1)10.28.93.114:6801 socket closed (con state V1_BANNER)
[Wed Dec 16 11:31:27 2026] libceph: mon2 (1)10.28.93.135:6789 socket closed (con state V1_BANNER)
[Wed Dec 16 11:31:28 2026] libceph: mon2 (1)10.28.93.135:6789 socket closed (con state V1_BANNER)
[Wed Dec 16 11:31:29 2026] libceph: mon2 (1)10.28.93.135:6789 socket closed (con state V1_BANNER)

vincent@demo-ubuntu:~$ lxc exec rookceph-lab-k8s-3 -- dmesg -T | grep -iE 'ceph|libceph' | tail -n 5
[Wed Dec 16 11:31:31 2026] libceph: mon1 (1)10.28.93.114:6789 socket closed (con state V1_BANNER)
[Wed Dec 16 11:31:35 2026] libceph: mon1 (1)10.28.93.114:6789 socket closed (con state V1_BANNER)
[Wed Dec 16 11:31:37 2026] libceph: mds0 (1)10.28.93.114:6801 socket closed (con state V1_BANNER)
[Wed Dec 16 11:31:43 2026] libceph: mon1 (1)10.28.93.114:6789 socket closed (con state V1_BANNER)
```

### 3. 步驟 C：啟動還原（含 `mon-endpoints` 踩坑修正）、`HEALTH_OK` 與 Dashboard 驗證

```text
ubuntu@rookceph-lab-juju:~$ T_start=$(date -u +"%Y-%m-%dT%H:%M:%SZ") && echo "T_start=${T_start}"
T_start=2026-12-16T11:32:30Z

# 第一次未預先還原 rook-ceph-mon-endpoints 時，mon-a/b 誤建於 k8s-1/k8s-2 造成 mon-c 無法加入：
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph logs deploy/rook-ceph-operator --tail=4
2026-12-16 11:33:57.294558 I | op-mon: [rook-ceph] mons running: [a b c]
2026-12-16 11:33:57.441566 W | op-mon: failed to find initial monitor c in mon map
2026-12-16 11:33:57.441588 W | op-mon: [rook-ceph] monitor c is not in quorum list

# 停下 Operator 刪除錯置的空 mon-a(k8s-1)/mon-b(k8s-2) 並注入 rook-ceph-mon-endpoints-clean.yaml：
ubuntu@rookceph-lab-juju:~$ T_clean_start=$(date -u +"%Y-%m-%dT%H:%M:%SZ") && echo "T_clean_start=${T_clean_start}"
T_clean_start=2026-12-16T11:35:14Z
ubuntu@rookceph-lab-juju:~$ kubectl apply -f ~/rookceph-stage2-backup/rook-ceph-mon-endpoints-clean.yaml
configmap/rook-ceph-mon-endpoints configured
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph scale deploy/rook-ceph-operator --replicas=1
deployment.apps/rook-ceph-operator scaled

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephcluster/rook-ceph --timeout=240s
cephcluster.ceph.rook.io/rook-ceph condition met

ubuntu@rookceph-lab-juju:~$ kubectl apply -f ~/rookceph-stage2-backup/02-filesystem.yaml
cephfilesystem.ceph.rook.io/myfs created
cephfilesystemsubvolumegroup.ceph.rook.io/myfs-csi created

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephfilesystem/myfs --timeout=180s && kubectl -n rook-ceph wait --for=jsonpath='{.status.ceph.health}'=HEALTH_OK cephcluster/rook-ceph --timeout=180s
cephfilesystem.ceph.rook.io/myfs condition met
cephcluster.ceph.rook.io/rook-ceph condition met

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
  cluster:
    id:     21ff1d6f-709f-466e-82d4-3e4460ebb5b8
    health: HEALTH_OK
            (muted: AUTH_INSECURE_CLIENT_KEY_TYPE AUTH_INSECURE_KEYS_ALLOWED AUTH_INSECURE_KEYS_CREATABLE AUTH_INSECURE_ROTATING_SERVICE_KEY_TYPE)
 
  services:
    mon: 3 daemons, quorum a,b,c (age 2m) [leader: a]
    mgr: a(active, since 112s), standbys: b
    mds: 1/1 daemons up, 1 hot standby
    osd: 6 osds: 6 up (since 53s), 6 in (since 4h)
 
  data:
    volumes: 1/1 healthy
    pools:   3 pools, 65 pgs
    objects: 40 objects, 1.3 MiB
    usage:   172 MiB used, 36 GiB / 36 GiB avail
    pgs:     65 active+clean
 
  io:
    client:   6.7 KiB/s rd, 6.1 KiB/s wr, 2 op/s rd, 2 op/s wr

vincent@demo-ubuntu:~$ curl -skI https://10.28.93.233:8443 | head -n 5
HTTP/1.1 200 OK
Content-Type: text/html;charset=utf-8
Server: Ceph-Dashboard
Date: Wed, 16 Dec 2026 11:38:16 GMT
Content-Security-Policy: frame-ancestors 'self';
```

### 4. 步驟 D：App 免重建自動修復觀察、計時、`snap-stage5` 與 `verify all`

```text
vincent@demo-ubuntu:~$ date -u +"%Y-%m-%dT%H:%M:%SZ"
2026-12-16T11:38:33Z
vincent@demo-ubuntu:~$ curl -sS -i -m 8 http://10.28.93.233:8080 | head -n 5
HTTP/1.0 200 OK
Server: BaseHTTP/0.6 Python/3.12.16
Date: Wed, 16 Dec 2026 11:38:33 GMT
Content-Type: text/html; charset=utf-8
Content-Length: 4968

vincent@demo-ubuntu:~$ curl -s http://10.28.93.233:8080 | grep -E 'app-time.txt|hello-rookceph.txt|from-juju-vm.txt'
        <input id="filename" name="filename" type="text" placeholder="例如：app-time.txt" required />
                    <span class="file-name">app-time.txt</span>
                    <span class="file-name">from-juju-vm.txt</span>
                    <span class="file-name">hello-rookceph.txt</span>

ubuntu@rookceph-lab-juju:~$ kubectl -n default get pods,pvc,pv -o wide
NAME                                  READY   STATUS      RESTARTS      AGE     IP          NODE                 NOMINATED NODE   READINESS GATES
pod/app-cephfs-demo-f4f4b9d59-j2mfv   1/1     Running     1 (29m ago)   3h34m   10.1.0.61   rookceph-lab-k8s-3   <none>           <none>
pod/app-restore-verifier              0/1     Completed   0             3h35m   <none>      rookceph-lab-k8s-3   <none>           <none>

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- cat /data/hello-rookceph.txt /data/app-time.txt /data/from-juju-vm.txt
Hello Rook CephFS! timestamp=2026-12-16T08:04:18Z
Hello From Macbook Air
Verified from rookceph-lab-juju at 2026-12-16T09:07:46Z

ubuntu@rookceph-lab-juju:~$ cat /mnt/app-pv/hello-rookceph.txt /mnt/app-pv/app-time.txt /mnt/app-pv/from-juju-vm.txt
Hello Rook CephFS! timestamp=2026-12-16T08:04:18Z
Hello From Macbook Air
Verified from rookceph-lab-juju at 2026-12-16T09:07:46Z

vincent@demo-ubuntu:~$ lxc exec rookceph-lab-k8s-3 -- dmesg -T | grep -iE 'ceph|libceph' | tail -n 8
[Wed Dec 16 11:37:57 2026] ceph: [21ff1d6f-709f-466e-82d4-3e4460ebb5b8 44670]: mds0 caps renewed
[Wed Dec 16 11:37:57 2026] libceph: wrong peer, want (1)10.28.93.114:6807/1120560972, got (1)10.28.93.114:6807/2241851816
[Wed Dec 16 11:37:57 2026] libceph: osd4 (1)10.28.93.114:6807 wrong peer at address
[Wed Dec 16 11:37:57 2026] libceph (21ff1d6f-709f-466e-82d4-3e4460ebb5b8 e66): osd3 down
[Wed Dec 16 11:37:57 2026] libceph (21ff1d6f-709f-466e-82d4-3e4460ebb5b8 e67): osd3 up
[Wed Dec 16 11:37:57 2026] libceph (21ff1d6f-709f-466e-82d4-3e4460ebb5b8 e69): osd1 up
[Wed Dec 16 11:37:57 2026] libceph (21ff1d6f-709f-466e-82d4-3e4460ebb5b8 e69): osd4 up
```

```text
vincent@demo-ubuntu:~$ for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do echo "=== VM ${vm} ==="; lxc info "${vm}" | grep "snap-stage5"; done
=== VM rookceph-lab-juju ===
| snap-stage5 | 2026/12/16 19:39 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-1 ===
| snap-stage5 | 2026/12/16 19:39 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-2 ===
| snap-stage5 | 2026/12/16 19:39 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-3 ===
| snap-stage5 | 2026/12/16 19:39 CST |            | NO       |                  |

vincent@demo-ubuntu:~$ ./scripts/rookceph_lab.sh verify all
...
=== 紅綠燈驗證總結報告 (環境已保留，未自動刪除) ===
[PASS] [Stage 1] LXD Storage Pool 存在 (btrfs-pool)
[PASS] [Stage 1] LXD Ceph Data 隔離網路存在 (rookceph-lab-cn)
[PASS] [Stage 1] 實驗室 VM 已建立（含 4 台基礎或含 k8s-dr 共存） (共 4 台: rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3)
[PASS] [Stage 1] 4 台 VM 皆處於 RUNNING 狀態
[PASS] [Stage 1] btrfs-pool OSD 專屬磁碟 Volume 已建立 (共 6 顆)
[PASS] [Stage 1] VM 節點間 IPv4 互通檢查 (10.28.93.233 10.28.93.114 10.28.93.168 10.28.93.135)
[PASS] [Stage 2] 偵測 Kubernetes Control Plane (rookceph-lab-juju (/home/ubuntu/.kube/rookceph-lab.yaml))
[PASS] [Stage 2] Kubernetes 3 節點皆為 Ready (3/3)
[PASS] [Stage 2] kube-system 核心 Pod 狀態正常
[PASS] [Stage 3] rook-ceph Namespace 存在
[PASS] [Stage 3] rook-ceph-operator Deployment 就緒 (availableReplicas=1)
[PASS] [Stage 3] CephCluster rook-ceph 健康狀態 (phase=Ready, health=HEALTH_OK)
[PASS] [Stage 3] Ceph OSD Pod 數量滿足 3 副本需求 (Running OSDs=6)
[PASS] [Stage 3] Ceph Dashboard Service 已建立
[PASS] [Stage 4] CephFilesystem myfs 狀態就緒 (phase=Ready)
[PASS] [Stage 4] StorageClass rook-cephfs 已設定 (rook-ceph.cephfs.csi.ceph.com)
[PASS] [Stage 4] PVC app-cephfs-pvc 已綁定 (Bound)
[PASS] [Stage 4] 範例 Pod 已掛載 CephFS 並讀取測試檔 (Hello Rook CephFS! timestamp=2026-12-16T08:04:18Z)
[PASS] [Stage 5] Juju VM Stage 2 外部備份與清理檔齊備 (~/rookceph-stage2-backup/)
[PASS] [Stage 5] VolumeSnapshotClass csi-cephfsplugin-snapclass 已保留 (rook-ceph.cephfs.csi.ceph.com)
[PASS] [Stage 5] app-cephfs-demo 原 Pod 恢復讀寫階段 3/4 全部資料 (Hello From Macbook Air | Verified from rookceph-lab-juju at 2026-12-16T09:07:46Z)
[PASS] [Stage 5] rook-app-pf 與 rook-dashboard-pf 轉發服務自動恢復運行
[PASS] [Stage 5] 4 台活動 VM（juju + k8s-1..3）具備 snap-stage5

總計：PASS=23  FAIL=0
```

---

完成以上項目後，即可銜接後續進階章節：**[階段 6：Commvault 企業級備份 POC 架構設計](06_commvault_poc_architecture.md)** 與 **[階段 7：全節點 OS 重建之終極災難還原（K8s Node 全毀、僅 6 顆硬碟存活）](07_full_node_rebuild_dr.md)**。
