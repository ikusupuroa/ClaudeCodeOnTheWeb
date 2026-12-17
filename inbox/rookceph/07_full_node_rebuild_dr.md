# 07｜階段 7：全節點 OS 重建之終極災難還原（K8s Node 全毀、僅 6 顆硬碟存活）

> **適用環境**：LXD 宿主機（`demo-ubuntu`）＋ `rookceph-lab-juju` 主控台 VM ＋ `rookceph-lab-k8s-1..3`（關機離線保留 `snap-stage1`～`snap-stage4`）＋ `rookceph-lab-k8s-dr-1..3`（新 K8s 接管叢集）＋ `btrfs-pool` 內 6 顆 `6GB` OSD 獨立裸碟（延續階段 4 `snap-stage4` 與後續演練架構）  
> **使用軟體來源**：`lxc`（LXD CLI）、`juju`（`3.6.31`）、`kubectl`（`v1.35.11`）、Rook Operator（`v1.21.1`：`crds.yaml`、`common.yaml`、`csi-operator.yaml`、`operator.yaml`）、`quay.io/ceph/ceph:v20.2.4`（`ceph-objectstore-tool`、`ceph-monstore-tool`、`monmaptool`、`cephfs-journal-tool`、`cephfs-data-scan`）  
> **配套宣告檔**：[`manifests/01-cluster.yaml`](manifests/01-cluster.yaml)、[`manifests/02-filesystem.yaml`](manifests/02-filesystem.yaml)、[`manifests/03-storageclass-cephfs.yaml`](manifests/03-storageclass-cephfs.yaml)、[`manifests/05-app-pvc-pod.yaml`](manifests/05-app-pvc-pod.yaml)  
> **配套腳本**：[`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh)  
> **實作與驗證狀態**：本指南**已於 2026-12-16 在實機完成端到端災難復原驗證並建立 `snap-stage5` 檢查點**（註：因文件重組，原階段 5 調整為**階段 7**，實機宿主機 LXD 快照名稱與自動化腳本 `rookceph_lab.sh verify all` 仍沿用既有真實標籤 `snap-stage5` / `[Stage 5]`，取得 `PASS=21 FAIL=0`）。驗證過程特別保留舊 `rookceph-lab-k8s-1..3`（關機 `STOPPED`，完整保存 `snap-stage1`～`snap-stage4`）並改以全新 `rookceph-lab-k8s-dr-1..3`（Juju `k8s-dr` 模型）接管 6 顆存活 OSD 裸碟；同時實測「先建 App 找不到 PV」、「Juju VM 失聯錯誤」、「未還原 Secret 誤用新 FSID 不會洗掉資料」等反面情境與 CephFS 元資料完整救回（真實輸出詳見文末「實機驗證日誌（階段 7／實機檢查點 snap-stage5）」）。

本階段模擬最嚴峻的基礎設施災難：**3 台 Kubernetes 節點 VM（連同 Etcd、Kubelet 與系統碟 `/var/lib/rook`）全毀失聯，但掛載於 `btrfs-pool` 的 6 顆 `6GB` OSD 獨立裸碟全數存活**。為了同時保護階段 1～4 已建立的檢查點快照（`snap-stage1`～`snap-stage4`），我們將舊 `rookceph-lab-k8s-1..3` 卸載 6 顆裸碟後關機封存（等同於生產環境的 `lxc delete --force` 全毀效果），先捕捉 `rookceph-lab-juju` CephFS 失聯錯誤，再新建 `rookceph-lab-k8s-dr-1..3` 叢集與 `app-cephfs-demo-dr`（捕捉找不到 `PV` 的 `Pending` 錯誤），接著實測「忘記還原 `rook-ceph-mon` Secret 誤用新 FSID」的反面教材驗證 Rook 防呆不傷檔機制，最後依標準 DR 流程注入原 `FSID`、`ceph-monstore-tool` 重建 MON 資料庫、`ceph fs new --force` ＋ `cephfs-data-scan` 恢復 `myfs` 目錄樹，透過靜態 `PV`/`PVC` 完整救回階段 3/4 全部檔案，並建立 `snap-stage5` 與計算實測恢復時間指標。

---

## 架構總覽與學習目標

先看清楚整場災難復原演練的脈絡——核心關鍵在於 **「控制平面（K8s VM）可拋棄重建，資料平面（6 顆 `6GB` OSD 裸碟）實體隔離存活」**：

```mermaid
flowchart TB
    subgraph S1["步驟 A：災難前外部備份 (rookceph-lab-juju)"]
        B1["FSID + rook-ceph-mon Secret + Keyrings + Endpoints"]
        B2["01-cluster.yaml + 02-filesystem.yaml + 03-storageclass + PV/PVC subvolumePath"]
    end

    subgraph S2["步驟 B：模擬 K8s 全毀 (保護舊快照 + 捕捉斷線)"]
        D1["lxc config device remove 卸載 6 顆裸碟 + lxc stop 舊 k8s-1..3"]
        D2["rookceph-lab-juju 捕捉 mount error / No route to host 后 umount -l"]
    end

    subgraph S3["步驟 C/D：新建 k8s-dr 並捕捉無 PV 錯誤"]
        R1["新建 k8s-dr-1..3 (雙網卡) + Juju k8s-dr 1.35 + 掛回 6 顆裸碟"]
        R2["先建 app-cephfs-pvc-dr / app-cephfs-demo-dr 捕捉 Pending 錯誤"]
    end

    subgraph S4["反面教材：誤用新 FSID 防呆實測"]
        N1["未還原 Secret 直接套用 01-cluster.yaml -> 新隨機 FSID"]
        N2["osd-prepare 主動 skipping ceph_bluestore (不洗資料) -> 清理重來"]
    end

    subgraph S5["步驟 E/F：標準 DR 接管與資料救回"]
        K1["注入原 rook-ceph-mon Secret (FSID 21ff1d6f-...) + 01-cluster.yaml"]
        K2["因 /var/lib/rook 全毀：ceph-objectstore-tool + ceph-monstore-tool 重建 MON"]
        K3["ceph fs new --force + cephfs-data-scan 恢復 myfs + 歸位 subvolumePath"]
        K4["staticVolume: true 靜態 PV 綁定 -> App Running 救回 3 份檔案 + snap-stage5"]
    end

    S1 --> S2 --> S3 --> S4 --> S5
```

### 拓撲架構圖（階段 7）

![階段 7 架構圖](assets/stage7_arch.svg)

### 學習目標

完成本階段後，你將能夠：
- 明確區分 Kubernetes / Rook 控制平面資產（`fsid`、`rook-ceph-mon` Secret、YAML 定義）與 Ceph OSD 資料平面裸碟的邊界，並於 `rookceph-lab-juju` 建立標準外部備份。
- 在 LXD 上安全卸載區塊磁碟區（`lxc config device remove`）並透過「關機停用舊 `k8s-1..3` ＋ 新建 `k8s-dr-1..3` 接管」的無損實驗設計，同時保留 `snap-stage1`～`snap-stage4` 與執行真實 DR 演練。
- 實測驗證「還原流程做錯（忘記還原 `rook-ceph-mon` Secret 而產生新 FSID）」時，Rook 與 `ceph-volume` 如何拒絕覆寫既有 `ceph_bluestore` 裸碟，確保資料安全。
- 掌握所有 MON `/var/lib/rook/mon-*` 遺失時的完整 Ceph DR 手術：`ceph-objectstore-tool --op update-mon-db`、`ceph-monstore-tool rebuild`、單節點 `monmap` 引導、擴回 3 MON，以及 `ceph fs new --force` ＋ `cephfs-data-scan` 救回 CephFS 檔案樹。
- 了解為何復原後靜態 `PV` 必須設定 Ceph-CSI 官方 `staticVolume: "true"` 與 `rootPath`（避免舊動態 `volumeHandle` 觸發 `rados: ret=-61 error in getxattr`），並讓原本 `Pending` 的應用程式自動轉為 `Running` 讀回完整資料。

---

## 1. 核心觀念：為什麼 K8s 全毀還能救回 Ceph 資料？

> **白話一句話**：**控制平面（K8s 系統碟）與資料平面（6 顆獨立 OSD 裸碟）分離**，就像是「餐廳的點餐電腦與點菜本（K8s Etcd）燒掉了，但地下室的 6 座獨立冷凍庫（6 顆 `6GB` BlueStore OSD 裸碟）完全沒事」。只要換上新電腦（`k8s-dr-1..3`）、拿回原本的門鎖密碼與編號清冊，冷凍庫裡的食材（`myfs` 與階段 3/4 的 3 份測試檔）一克都不會少。

> **白話一句話**：**`fsid` 與 `rook-ceph-mon` Secret** 就像是「新餐廳警衛要讓舊冷凍庫認主的身分證與母鑰匙」。每一顆 Ceph OSD 裸碟裡都刻著舊叢集的 `fsid`（`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）。如果忘記先注入這組身分證，新 Rook 會隨機抽出一組新 `fsid`——所幸 Rook 內建防呆機制會直接跳過不認得的 `ceph_bluestore` 裸碟，不會將其格式化。

---

## 2. 步驟 A：災難前外部備份（於 `rookceph-lab-juju` 保存關鍵資產）

> **前半段流程總覽（第 2～6 節）**：從外部備份、模擬舊機全毀與斷線捕捉，到新建 `k8s-dr-1..3` 捕捉 `Pending`，以及刻意不還原 Secret 驗證 Rook 防呆機制：
>
> ![階段 7 流程圖（上）：全節點毀損模擬、App 失敗與未還原 Secret 反面教材](assets/stage7_flow_disaster_negtest.svg)

所有災難復原的前提都是「控制平面毀滅前，已將關鍵識別憑證與清冊備份到 K8s 叢集以外的機器」。在關機模擬災難之前，於位於 K8s 叢集之外的 `rookceph-lab-juju` 建立 `~/rookceph-dr-backup/` 並鎖定 `700` 權限：

```bash
# 在 rookceph-lab-juju 建立外部備份目錄並匯出原叢集 UID 與 FSID
export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
mkdir -p ~/rookceph-dr-backup
chmod 700 ~/rookceph-dr-backup

kubectl get ns kube-system -o jsonpath='{.metadata.uid}{"\n"}' > ~/rookceph-dr-backup/old-kube-system-uid.txt
kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.ceph.fsid}{"\n"}' > ~/rookceph-dr-backup/fsid.txt
cat ~/rookceph-dr-backup/fsid.txt
```

接著匯出 **`rook-ceph-mon` Secret**（清除舊叢集 `uid`、`resourceVersion`、`creationTimestamp`、`managedFields`、`ownerReferences` 欄位以免異地重建遭拒），同時備份 `rook-ceph-admin-keyring`、`rook-csi-cephfs-node`、`rook-ceph-mon-endpoints` 與專案核心宣告檔：

```bash
# 匯出乾淨的 rook-ceph-mon Secret JSON
kubectl -n rook-ceph get secret rook-ceph-mon -o json | python3 -c '
import json, sys
obj = json.load(sys.stdin)
for k in ("uid", "resourceVersion", "creationTimestamp", "managedFields", "ownerReferences"):
    obj["metadata"].pop(k, None)
json.dump(obj, sys.stdout, indent=2)
' > ~/rookceph-dr-backup/rook-ceph-mon.json

# 備份金鑰、Endpoints、Operator 映像版本與專案 YAML
kubectl -n rook-ceph get secret rook-ceph-admin-keyring -o yaml > ~/rookceph-dr-backup/rook-ceph-admin-keyring.yaml
kubectl -n rook-ceph get secret rook-csi-cephfs-node -o yaml > ~/rookceph-dr-backup/rook-csi-cephfs-node.yaml
kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o yaml > ~/rookceph-dr-backup/rook-ceph-mon-endpoints.yaml
kubectl -n rook-ceph get deploy rook-ceph-operator -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}' > ~/rookceph-dr-backup/operator-image.txt
cp ~/rookceph-lab-manifests/01-cluster.yaml \
   ~/rookceph-lab-manifests/02-filesystem.yaml \
   ~/rookceph-lab-manifests/03-storageclass-cephfs.yaml \
   ~/rookceph-lab-manifests/05-app-pvc-pod.yaml \
   ~/rookceph-dr-backup/
```

最後備份階段 3 應用程式的 `app-cephfs-pvc` 與對應 `PV`（包含 `subvolumeName`、`subvolumePath` 與 `volumeHandle`）：

```bash
# 備份階段 3 app-cephfs-pvc 與 PV 的完整定義
PV_NAME=$(kubectl -n default get pvc app-cephfs-pvc -o jsonpath='{.spec.volumeName}')
kubectl -n default get pvc app-cephfs-pvc -o yaml > ~/rookceph-dr-backup/app-cephfs-pvc.yaml
kubectl get pv "${PV_NAME}" -o yaml > ~/rookceph-dr-backup/app-cephfs-pv.yaml
grep -E 'volumeHandle:|subvolumeName:|subvolumePath:|fsName:' ~/rookceph-dr-backup/app-cephfs-pv.yaml
```

---

## 3. 步驟 B：模擬 K8s 全毀並捕捉「Juju VM 找不到 CephFS」錯誤

現在切換回 **LXD 宿主機（`demo-ubuntu`）**。依 `AGENTS.md` 第 8 節前綴隔離規範與本次不破壞舊檢查點的設計：
- 我們對 `rookceph-lab-k8s-1..3` 執行 `lxc stop --force` 關機並以 `lxc config device remove` 卸載 6 顆 `rookceph-lab-osd-*` 裸碟（**絕不刪除 `rookceph-lab-k8s-1..3`**，以完整保存 `snap-stage1`～`snap-stage4` 快照；若於純一次性環境徹底模擬硬體銷毀，則對應為 `lxc delete --force`）。

```bash
# 1. 在 LXD 宿主機停止 3 台舊 K8s VM 並卸載 6 顆 OSD 裸碟（保留 volume 本體與舊 VM 快照）
for vm in rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  lxc stop --force "${vm}"
  lxc config device remove "${vm}" osd-a
  lxc config device remove "${vm}" osd-b
done

# 2. 驗證舊 3 台 VM 為 STOPPED（仍保有 4 個快照），且 6 顆 OSD volume 全數存活（USED BY = 0）
lxc list rookceph-lab- -c ns4tS
lxc storage volume list btrfs-pool | grep rookceph-lab-osd
```

舊 K8s 叢集離線後，回到 **`rookceph-lab-juju`** 實測「K8s 叢集與 MON 全毀時，外部用戶端遭遇的真實斷線錯誤」：
- 已掛載中的 `/mnt/app-pv` 若執行 `ls -la` 可能短暫命中本地 Kernel dentry 快取，但無法連線至已關閉的舊 MON（`nc` 回報 `No route to host`）。
- 若使用 `sudo umount -l /mnt/app-pv` 清理舊掛載後嘗試以舊 MON IP（`10.28.93.135/168/114`）重新 `mount -t ceph`，核心會於逾時後回報 `mount error: no mds (Metadata Server) is up`！

```bash
# 在 rookceph-lab-juju 實測舊掛載清理與重新連線舊 MON IP 的失敗錯誤
timeout 5 ls -la /mnt/app-pv; echo "EXIT_CODE=$?"
sudo umount -l /mnt/app-pv
mountpoint -q /mnt/app-pv && echo "MOUNTED" || echo "UNMOUNTED"

# 驗證舊 MON 端點不可達並捕捉重新掛載失敗訊息
nc -zv -w 3 10.28.93.135 6789 || true
FSID=$(cat ~/rookceph-dr-backup/fsid.txt)
SUBVOL_PATH=$(grep 'subvolumePath:' ~/rookceph-dr-backup/app-cephfs-pv.yaml | awk '{print $2}')
CSI_USER=$(grep 'userID:' ~/rookceph-dr-backup/rook-csi-cephfs-node.yaml | awk '{print $2}' | base64 -d)
timeout 15 sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=${SUBVOL_PATH}" /mnt/app-pv \
  -o "mon_addr=10.28.93.135:6789/10.28.93.168:6789/10.28.93.114:6789,secretfile=/etc/ceph/csi-node.secret"; echo "MOUNT_EXIT=$?"
```

---

## 4. 步驟 C：建置全新 `k8s-dr` 叢集並掛回 6 顆存活裸碟

### 4.1 於 LXD 宿主機建立 `rookceph-lab-k8s-dr-1..3` 雙網卡 VM

使用獨立的 Cloud-Init（包含宿主機與 `rookceph-lab-juju` `ubuntu` 公鑰）建立 3 台全新 `30GiB`、`3GiB RAM`、`2 vCPU` 的 `Ubuntu 24.04` 虛擬機，同樣掛載 `lxdbr0`（`eth0` / `enp5s0`）與 `rookceph-lab-cn`（`eth1` / `enp6s0`），並寫入 `/etc/netplan/60-ceph-data.yaml` 取得 `10.99.0.x` IP。

```bash
# 準備包含 rookceph-lab-juju 公鑰的 cloud-init 設定並啟動 3 台全新 k8s-dr VM
JUJU_PUB=$(lxc exec rookceph-lab-juju -- su - ubuntu -c 'cat ~/.ssh/id_ed25519.pub')
cp /tmp/rookceph-lab-cloudinit.yaml /tmp/rookceph-dr-cloudinit.yaml
grep -qxF "      - ${JUJU_PUB}" /tmp/rookceph-dr-cloudinit.yaml || \
  sed -i "/ssh_authorized_keys:/a\\      - ${JUJU_PUB}" /tmp/rookceph-dr-cloudinit.yaml

for i in 1 2 3; do
  lxc launch ubuntu:24.04 "rookceph-lab-k8s-dr-${i}" --vm \
    -s btrfs-pool \
    --network lxdbr0 \
    -c limits.cpu=2 \
    -c limits.memory=3GiB \
    -c user.user-data="$(cat /tmp/rookceph-dr-cloudinit.yaml)" \
    -d root,size=30GiB
  lxc network attach rookceph-lab-cn "rookceph-lab-k8s-dr-${i}" eth1
done

# 等待 LXD Agent 與 cloud-init 完成後套用 enp6s0 隔離網卡 DHCP
for i in 1 2 3; do
  vm="rookceph-lab-k8s-dr-${i}"
  until lxc exec "${vm}" -- true 2>/dev/null; do sleep 3; done
  lxc exec "${vm}" -- cloud-init status --wait
  lxc exec "${vm}" -- bash -c 'cat <<EOF > /etc/netplan/60-ceph-data.yaml
network:
  version: 2
  ethernets:
    enp6s0:
      dhcp4: true
      dhcp4-overrides:
        use-routes: false
        use-dns: false
EOF
chmod 600 /etc/netplan/60-ceph-data.yaml
netplan apply
networkctl reconfigure enp5s0 enp6s0 || true
sleep 2
ip -br addr'
done
```

### 4.2 於 `rookceph-lab-juju` 建立 `k8s-dr` 模型部署 Canonical K8s 1.35

在 **`rookceph-lab-juju`** 驗證 SSH 連通新節點後（注意：`for` 迴圈內執行 `ssh` 務必加上 `-n` 避免吃掉 heredoc 腳本），建立獨立的 Juju Model `k8s-dr` 納管 `k8s-dr-1..3` 並部署 `k8s` (`1.35/stable`)，最後將新叢集憑證存為 `~/.kube/rookceph-dr.yaml`，並比對 `kube-system` Namespace `UID` 以證明這是一座全新獨立的 K8s 叢集。

```bash
# 在 rookceph-lab-juju 納管 k8s-dr-1..3 並部署全新 Canonical K8s 1.35 叢集
for ip in 10.28.93.21 10.28.93.129 10.28.93.149; do
  ssh -n -o StrictHostKeyChecking=accept-new ubuntu@"${ip}" "hostname && sudo -n whoami"
done

juju add-model k8s-dr
juju add-machine ssh:ubuntu@10.28.93.21
juju add-machine ssh:ubuntu@10.28.93.129
juju add-machine ssh:ubuntu@10.28.93.149
juju deploy k8s --channel=1.35/stable --base=ubuntu@24.04 --to 0
juju add-unit k8s --to 1
juju add-unit k8s --to 2

juju wait-for application k8s -m k8s-dr --query='forEach(units, unit => unit.workload-status == "active" && unit.agent-status == "idle")' --timeout=15m
juju run -m k8s-dr k8s/leader get-kubeconfig | yq .kubeconfig > ~/.kube/rookceph-dr.yaml
chmod 600 ~/.kube/rookceph-dr.yaml

export KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml
kubectl get nodes -o wide
echo -n "NEW kube-system UID: " && kubectl get ns kube-system -o jsonpath='{.metadata.uid}{"\n"}'
echo -n "OLD kube-system UID: " && cat ~/rookceph-dr-backup/old-kube-system-uid.txt
```

### 4.3 將 6 顆存活 OSD 裸碟掛回 `rookceph-lab-k8s-dr-1..3`

回到 **LXD 宿主機**，將完好留存於 `btrfs-pool` 的 6 顆 `6GB` 裸碟依序掛回 3 台新 DR 節點，並僅以唯讀 `lsblk` 確認每台節點皆保留 `ceph_bluestore` 簽章。

```bash
# 將存活的 6 顆 OSD 裸碟掛回 rookceph-lab-k8s-dr-1..3
for node in 1 2 3; do
  lxc storage volume attach btrfs-pool "rookceph-lab-osd-${node}a" "rookceph-lab-k8s-dr-${node}"
  lxc storage volume attach btrfs-pool "rookceph-lab-osd-${node}b" "rookceph-lab-k8s-dr-${node}"
done

# 唯讀檢查磁碟簽章（嚴禁執行 mkfs / wipefs / sgdisk --zap-all）
for node in 1 2 3; do
  echo "=== rookceph-lab-k8s-dr-${node} ==="
  lxc exec "rookceph-lab-k8s-dr-${node}" -- lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT
done
```

> [!CAUTION]
> **嚴禁初始化或格式化磁碟**：
> 掛回 6 顆裸碟後，只能用 `lsblk` 或 `blkid` 唯讀檢查，**絕對不可執行 `mkfs`、`wipefs` 或 `sgdisk --zap-all`**，否則將永久摧毀 OSD 資料！

---

## 5. 步驟 D：先建新 App 捕捉「找不到 PV」真實錯誤

在 Rook-Ceph 與靜態 `PV` 尚未恢復前，我們先在新叢集 `k8s-dr` 建立 `app-cephfs-pvc-dr`（預先指定綁定 `volumeName: pv-cephfs-dr`）與 `app-cephfs-demo-dr` Deployment，故意觀察應用端因找不到底層儲存而卡在 `Pending` 的真實錯誤事件。

```bash
# 在 rookceph-lab-juju 產出 DR 版應用清單並於 Ceph/PV 尚未恢復前套用
export KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml
python3 - <<'PY'
import yaml, os

src = os.path.expanduser("~/rookceph-dr-backup/05-app-pvc-pod.yaml")
dst = os.path.expanduser("~/rookceph-dr-backup/05-app-pvc-pod-dr.yaml")
docs = list(yaml.safe_load_all(open(src)))
for d in docs:
    if d["kind"] == "PersistentVolumeClaim":
        d["metadata"]["name"] = "app-cephfs-pvc-dr"
        d["spec"]["volumeName"] = "pv-cephfs-dr"
    elif d["kind"] == "Deployment":
        d["metadata"]["name"] = "app-cephfs-demo-dr"
        d["metadata"]["labels"]["app"] = "app-cephfs-demo-dr"
        d["spec"]["selector"]["matchLabels"]["app"] = "app-cephfs-demo-dr"
        d["spec"]["template"]["metadata"]["labels"]["app"] = "app-cephfs-demo-dr"
        for v in d["spec"]["template"]["spec"]["volumes"]:
            if v["name"] == "cephfs-data":
                v["persistentVolumeClaim"]["claimName"] = "app-cephfs-pvc-dr"
    elif d["kind"] == "Service":
        d["metadata"]["name"] = "app-cephfs-demo-dr"
        d["metadata"]["labels"]["app"] = "app-cephfs-demo-dr"
        d["spec"]["selector"]["app"] = "app-cephfs-demo-dr"

with open(dst, "w") as f:
    yaml.safe_dump_all(docs, f, sort_keys=False)
PY

kubectl apply -f ~/rookceph-dr-backup/05-app-pvc-pod-dr.yaml
sleep 12
kubectl -n default get pods,pvc,pv
kubectl -n default describe pod -l app=app-cephfs-demo-dr
```

此時可在 Pod Events 實測捕捉到經典的 `FailedScheduling` 錯誤訊息：
`0/3 nodes are available: pod has unbound immediate PersistentVolumeClaims. not found`。

---

## 6. 反面教材實測：忘記還原 Secret 直接部署 Rook 也不會毀損檔案

在執行正確還原前，我們先刻意做一次「還原流程錯誤」演練：**不還原備份的 `rook-ceph-mon` Secret 與 `ConfigMap`**，直接部署 Rook Operator 並套用 `01-cluster.yaml`，讓它產生一組全新的隨機 `FSID` 去面對掛在 `k8s-dr-1..3` 上的 6 顆舊 OSD 裸碟。

```bash
# [反面教材示範] 未注入原 rook-ceph-mon Secret 直接部署 Rook + 01-cluster.yaml
export KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml
cd ~/rookceph-lab-manifests/rook/deploy/examples
kubectl create -f crds.yaml
kubectl create -f common.yaml
kubectl create -f csi-operator.yaml
kubectl create -f operator.yaml
kubectl -n rook-ceph wait --for=condition=Ready pod -l app=rook-ceph-operator --timeout=180s
kubectl apply -f ~/rookceph-dr-backup/01-cluster.yaml

# 觀察產生了不同的 FSID，且 osd-prepare 主動跳過既有 ceph_bluestore 磁碟
kubectl -n rook-ceph get secret rook-ceph-mon -o jsonpath='{.data.fsid}' | base64 -d && echo ""
kubectl -n rook-ceph get pods,cephcluster
for p in $(kubectl -n rook-ceph get pods -o name | grep rook-ceph-osd-prepare); do
  echo "--- ${p} ---"
  kubectl -n rook-ceph logs "${p}" --all-containers=true | grep -iE 'skipping|different ceph cluster|ceph_fsid'
done
```

### 實測驗證結論與清理重置要領

實機結果證明 Rook 的安全保護機制極度可靠：
1. 新建叢集抽出了全新的隨機 FSID（`e6c8f6bb-ed46-4c0a-bb87-d97ec7e836b1`），與裸碟上的舊 FSID（`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`）不符。
2. 3 台節點的 `rook-ceph-osd-prepare` 偵測到 `/dev/sdb` 與 `/dev/sdc` 已有 `ceph_bluestore` 簽章，主動記錄 `skipping device "sdb" because it contains a filesystem "ceph_bluestore"` 與 `skipping osd.X: ... belonging to a different ceph cluster "21ff1d6f-..."`，產生 `0` 顆新 OSD，**完全沒有覆寫或傷及既有資料碟**！

演練捕捉完錯誤後，需徹底清除這次錯誤部署再重來（注意兩項實戰踩坑細節）：
- 刪除 `csi-operator.yaml` 時，`clientprofiles.csi.ceph.io` 可能殘留 finalizer 卡住刪除，須補上 patch 解除 finalizer。
- **在宿主機使用 `lxc exec <vm> -- rm -rf /var/lib/rook/*` 時，務必包在 `sh -c '...'` 內**，否則 `*` 不會被遠端 Shell 展開，會遺留上次錯誤測試的 `/var/lib/rook/mon-*` 目錄導致後續新 `mon-a` 讀到錯誤的 FSID 資料庫！

```bash
# 清理錯誤的 rook-ceph 部署（於 rookceph-lab-juju 執行）
export KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml
kubectl -n rook-ceph delete cephcluster rook-ceph --timeout=60s || true
for r in cephclusters.ceph.rook.io secrets configmaps clientprofiles.csi.ceph.io; do
  for item in $(kubectl -n rook-ceph get "${r}" -o name 2>/dev/null); do
    kubectl -n rook-ceph patch "${item}" --type=merge -p '{"metadata":{"finalizers":null}}' || true
  done
done
cd ~/rookceph-lab-manifests/rook/deploy/examples
kubectl delete -f operator.yaml --ignore-not-found
kubectl delete -f csi-operator.yaml --ignore-not-found --timeout=30s || true
kubectl delete -f common.yaml --ignore-not-found --timeout=30s || true
kubectl delete ns rook-ceph --ignore-not-found --timeout=60s || true

# 回到 LXD 宿主機徹底清空 3 台新 VM 的 /var/lib/rook（必須透過 sh -c 展開，並唯讀確認 6 顆裸碟完好）
for n in 1 2 3; do
  lxc exec "rookceph-lab-k8s-dr-${n}" -- sh -c 'rm -rf /var/lib/rook && mkdir -p /var/lib/rook'
  lxc exec "rookceph-lab-k8s-dr-${n}" -- lsblk -o NAME,SIZE,TYPE,FSTYPE /dev/sdb /dev/sdc
done
```

---

## 7. 步驟 E：正確還原 Rook-Ceph 並救回全部資料

> **後半段流程總覽（第 7～8 節）**：清理完反面測試後，依標準 DR 流程注入原 Secret（`21ff1d6f-...`）、跨 3 節點重建 MON `store.db`、`ceph fs new --force` ＋ `cephfs-data-scan` 修復目錄樹，最後以 `staticVolume: "true"` 靜態 PV 喚醒等待中的 App 並建立 `snap-stage5`：
>
> ![階段 7 流程圖（下）：底層 MON / CephFS 重建與靜態 PV 救回資料](assets/stage7_flow_deep_recovery.svg)

### 步驟 7.1：先注入原 `rook-ceph-mon` Secret，再套用 `01-cluster.yaml`

在乾淨狀態下依正確順序部署 Rook Operator、**先注入備份的原 `rook-ceph-mon.json`**（原 `FSID`: `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`），再套用 `01-cluster.yaml` 與 `toolbox.yaml`。

```bash
# 於 rookceph-lab-juju 部署 Operator -> 注入原 rook-ceph-mon Secret -> 套用 01-cluster.yaml
export KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml
cd ~/rookceph-lab-manifests/rook/deploy/examples
kubectl apply -f crds.yaml
kubectl apply -f common.yaml
kubectl apply -f csi-operator.yaml
kubectl apply -f operator.yaml
kubectl -n rook-ceph wait --for=condition=Ready pod -l app=rook-ceph-operator --timeout=180s

kubectl apply -f ~/rookceph-dr-backup/rook-ceph-mon.json
kubectl apply -f ~/rookceph-dr-backup/01-cluster.yaml
kubectl apply -f ~/rookceph-lab-manifests/rook/deploy/examples/toolbox.yaml
kubectl -n rook-ceph rollout status deploy/rook-ceph-tools --timeout=120s
```

### 步驟 7.2：診斷 `/var/lib/rook` 全毀導致的 MON Epoch 落差，並重建 MON `store.db`

當 3 台舊 K8s VM 連同 `/var/lib/rook/mon-*` 徹底遺失、只有 6 顆 OSD 裸碟存活時，Rook 雖然會依據 `FSID` 啟動 `rook-ceph-osd-0` ～ `5`，但新建的 MON `store.db` 從空白狀態（实測 `epoch 14`、`0 pools`）起跳，而 6 顆舊 OSD 持有更高的歷史地圖（`osd.0 38 start_boot`），因此會看到：
- `ceph status` 顯示 `6 osds: 0 up, 6 in`、`0 pools, 0 pgs` 與 `6 slow ops`（MON `ops` 停在 `osd_boot(... v38)`）。

此時依 Ceph 官方底層災難復原流程，從 6 顆離線 OSD 收集歷史 OSDMap 重建 `store.db`：

```bash
# 1. 在停止 daemon 前先備份當前的 monmap 與全體 CephX auth keyring（並合併 mon-a 本機 [mon.] keyring）
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph mon getmap -o /tmp/monmap.bin
TOOLS_POD=$(kubectl -n rook-ceph get pod -l app=rook-ceph-tools -o jsonpath='{.items[0].metadata.name}')
kubectl -n rook-ceph cp "rook-ceph/${TOOLS_POD}:/tmp/monmap.bin" ~/rookceph-dr-backup/dr-monmap.bin
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph auth export > ~/rookceph-dr-backup/dr-auth.keyring

# 2. 暫時停用 Operator 與 MON/MGR/OSD daemon，釋放所有 BlueStore 與 RocksDB 鎖定
kubectl -n rook-ceph scale deploy/rook-ceph-operator --replicas=0
kubectl -n rook-ceph scale deploy -l rook_cluster=rook-ceph --replicas=0
kubectl -n rook-ceph wait --for=delete pod -l app=rook-ceph-osd --timeout=90s
kubectl -n rook-ceph wait --for=delete pod -l app=rook-ceph-mon --timeout=90s
```

接著在 `k8s-dr-1` → `k8s-dr-2` → `k8s-dr-3` 上分別掛載暫時特權工具 Pod（`quay.io/ceph/ceph:v20.2.4`，掛載 `/var/lib/rook` 與 `/dev`），將同一份 `/var/lib/rook/mon-recovery` RocksDB 透過 `tar` 依序在 3 台節點間傳遞，對 6 顆 OSD 執行 `ceph-volume raw activate --no-systemd` ＋ `ceph-objectstore-tool --op update-mon-db`（注意需先 `cp /var/lib/rook/rook-ceph/rook-ceph.config /etc/ceph/ceph.conf` 供 `ceph-volume` 讀取）：

```bash
# [在每台 k8s-dr-N 節點的特權容器內執行的核心動作]
mkdir -p /etc/ceph /var/lib/ceph/osd /var/lib/rook/mon-recovery
cp /var/lib/rook/rook-ceph/rook-ceph.config /etc/ceph/ceph.conf
for dev in /dev/sdb /dev/sdc; do
  osd_id=$(ceph-volume raw list "$dev" --format json | python3 -c 'import json,sys; d=json.load(sys.stdin); k=list(d.keys())[0]; print(d[k]["osd_id"])')
  ceph-volume raw activate --device "$dev" --no-systemd
  ceph-objectstore-tool --data-path "/var/lib/ceph/osd/ceph-${osd_id}" \
    --no-mon-config --op update-mon-db --mon-store-path /var/lib/rook/mon-recovery
done
```

3 台節點（6 顆 OSD）依序累計完成後，於 `mon-a` 所在的 `k8s-dr-3` 執行 `ceph-monstore-tool rebuild`，並用 `monmaptool` 將剛才存下的 `dr-monmap.bin` 移除 `b`、`c` 成為單節點 `monmap`（`mon.a` @ `10.28.93.149`），注回 `/var/lib/rook/mon-a/data/store.db` 後先行以單 MON 引導起死回生，最後再將 `mon.count` 調回 `3` 恢復高可用：

```bash
# 3. 彙整 [mon.] 與 dr-auth.keyring 後重建 store.db 並注入單節點 monmap（於 k8s-dr-3 特權容器內）
ceph-monstore-tool /var/lib/rook/mon-recovery rebuild -- --keyring /var/lib/rook/dr-combined.keyring
cp /var/lib/rook/dr-monmap.bin /tmp/single-monmap
monmaptool --rm b /tmp/single-monmap
monmaptool --rm c /tmp/single-monmap
rm -rf /var/lib/rook/mon-a/data/store.db
cp -a /var/lib/rook/mon-recovery/store.db /var/lib/rook/mon-a/data/store.db
ceph-mon --inject-monmap /tmp/single-monmap --mon-data /var/lib/rook/mon-a/data
chown -R 167:167 /var/lib/rook/mon-a/data
```

```bash
# 4. 清除舊 mon-b/c 狀態並啟動單節點 mon-a -> 喚起 mgr-a 與 osd-0..5 -> 恢復 mon.count=3
# （於宿主機清除 k8s-dr-1/2 的 /var/lib/rook/mon-{b,c} 後，在 rookceph-lab-juju 執行）
kubectl -n rook-ceph delete deploy rook-ceph-mon-b rook-ceph-mon-c --ignore-not-found
kubectl -n rook-ceph patch configmap rook-ceph-mon-endpoints --type=merge -p '{"data":{"data":"a=10.28.93.149:6789"}}'
kubectl -n rook-ceph patch cephcluster rook-ceph --type=merge -p '{"spec":{"mon":{"count":1}}}'
kubectl -n rook-ceph scale deploy/rook-ceph-mon-a --replicas=1
kubectl -n rook-ceph rollout status deploy/rook-ceph-mon-a --timeout=60s

# 關鍵細節：Operator 在啟動 OSD 前會檢查 ceph osd versions，若 OSD 處於 0 replicas 會卡在 "unknown"，因此須主動調回 replicas=1
kubectl -n rook-ceph scale deploy/rook-ceph-operator deploy/rook-ceph-mgr-a \
  deploy/rook-ceph-osd-0 deploy/rook-ceph-osd-1 deploy/rook-ceph-osd-2 \
  deploy/rook-ceph-osd-3 deploy/rook-ceph-osd-4 deploy/rook-ceph-osd-5 --replicas=1

# 確認 6 顆 OSD 全數 up/in（3 pools, 65 active+clean）後，恢復 3 MON 高可用
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
kubectl -n rook-ceph patch cephcluster rook-ceph --type=merge -p '{"spec":{"mon":{"count":3}}}'
kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephcluster/rook-ceph --timeout=240s
```

### 步驟 7.3：恢復 `myfs` 檔案系統並透過 `cephfs-data-scan` 救回檔案目錄樹

由於 `ceph-monstore-tool rebuild` 只重建 OSDMap/PGMap（不含 FSMap），直接套用 `02-filesystem.yaml` 時，Ceph 會因為 `myfs-metadata` 與 `myfs-replicated` 儲存池已非空而拒絕（`Error EINVAL` / `exit status 22`）。我們必須加上 `--force` 讓既有儲存池重新掛上 `myfs`，再透過 `cephfs-data-scan` 掃描資料池把遺失 dentry 連結的檔案掃回 `/lost+found`，並複製回原本的 `subvolumePath`：

```bash
# 1. 套用 02-filesystem.yaml，並對既有非空儲存池執行 ceph fs new --force 重新掛接 myfs
kubectl apply -f ~/rookceph-dr-backup/02-filesystem.yaml
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph fs new myfs myfs-metadata myfs-replicated --force
kubectl -n rook-ceph annotate cephfilesystem myfs dr-reconcile="$(date +%s)" --overwrite
kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephfilesystem/myfs --timeout=120s

# 2. 執行官方 CephFS DR 掃描，將資料池既有檔案與中繼資料還原至目錄樹（/lost+found）
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph fs fail myfs
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-journal-tool --rank=myfs:0 event recover_dentries summary
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-data-scan scan_extents myfs-replicated
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-data-scan scan_inodes myfs-replicated
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-data-scan scan_links --filesystem myfs
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph fs set myfs joinable true
```

```bash
# 3. 從 rookceph-lab-juju 暫時掛載 myfs 根目錄，將 /lost+found 救回的 3 份檔案歸位至原 subvolumePath
FSID=$(cat ~/rookceph-dr-backup/fsid.txt)
MON_ADDRS=$(kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath='{.data.data}' | sed 's/[a-zA-Z0-9_-]*=//g; s/,/\//g')
CSI_USER=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userID}' | base64 -d)
CSI_KEY=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userKey}' | base64 -d)
SUBVOL_PATH=$(grep 'subvolumePath:' ~/rookceph-dr-backup/app-cephfs-pv.yaml | awk '{print $2}')

printf '%s' "${CSI_KEY}" | sudo tee /etc/ceph/csi-node-dr.secret >/dev/null
sudo chmod 600 /etc/ceph/csi-node-dr.secret
sudo mkdir -p /mnt/dr-check
sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=/" /mnt/dr-check -o "mon_addr=${MON_ADDRS},secretfile=/etc/ceph/csi-node-dr.secret"

sudo mkdir -p "/mnt/dr-check${SUBVOL_PATH}"
sudo cp -p /mnt/dr-check/lost+found/10000000005 "/mnt/dr-check${SUBVOL_PATH}/hello-rookceph.txt"
sudo cp -p /mnt/dr-check/lost+found/10000000006 "/mnt/dr-check${SUBVOL_PATH}/app-time.txt"
sudo cp -p /mnt/dr-check/lost+found/10000000202 "/mnt/dr-check${SUBVOL_PATH}/from-juju-vm.txt"
sudo chmod 644 "/mnt/dr-check${SUBVOL_PATH}"/*.txt
sudo ls -la "/mnt/dr-check${SUBVOL_PATH}"
sudo umount /mnt/dr-check && sudo rmdir /mnt/dr-check
```

### 步驟 7.4：以 `staticVolume: "true"` 靜態 `PV` 接回 App 與 Juju VM 雙重驗證

> [!IMPORTANT]
> **實戰關鍵避坑（靜態 PV 必須設定 `staticVolume: "true"` 與 `rootPath`）**：
> 若直接沿用備份的動態 `volumeHandle` 而不加設定，Ceph-CSI `ControllerPublishVolume` 會向 `myfs-metadata` 查詢原動態 Subvolume OMAP/xattr 而失敗（`rados: ret=-61, No data available: "error in getxattr"`），使 Pod 卡在 `ContainerCreating`。依 Rook 官方靜態 PV 規範，必須於 `volumeAttributes` 加入 `staticVolume: "true"`、`rootPath: <原 subvolumePath>`，改用靜態 `volumeHandle` 並移除 `controllerPublishSecretRef`。

```bash
# 1. 套用 StorageClass 並建立符合 Ceph-CSI 靜態掛載規範的 pv-cephfs-dr
kubectl apply -f ~/rookceph-dr-backup/03-storageclass-cephfs.yaml
python3 - <<'PY'
import yaml, os
backup_dir = os.path.expanduser("~/rookceph-dr-backup")
with open(os.path.join(backup_dir, "app-cephfs-pv.yaml")) as f:
    pv = yaml.safe_load(f)

subvol_path = pv["spec"]["csi"]["volumeAttributes"]["subvolumePath"]
pv["metadata"] = {"name": "pv-cephfs-dr"}
pv.pop("status", None)
pv["spec"].pop("claimRef", None)
pv["spec"]["persistentVolumeReclaimPolicy"] = "Retain"
pv["spec"]["csi"].pop("controllerExpandSecretRef", None)
pv["spec"]["csi"].pop("controllerPublishSecretRef", None)
pv["spec"]["csi"]["volumeHandle"] = "pv-cephfs-dr-static"
pv["spec"]["csi"]["volumeAttributes"] = {
    "clusterID": "rook-ceph",
    "fsName": "myfs",
    "staticVolume": "true",
    "rootPath": subvol_path,
}

with open(os.path.join(backup_dir, "pv-cephfs-dr.yaml"), "w") as out:
    yaml.safe_dump(pv, out, sort_keys=False)
PY

kubectl apply -f ~/rookceph-dr-backup/pv-cephfs-dr.yaml
kubectl -n default wait --for=condition=Available deploy/app-cephfs-demo-dr --timeout=120s

# 2. 驗證 app-cephfs-pvc-dr 自動轉 Bound、app-cephfs-demo-dr 轉 Running 並讀回全部 3 份檔案
kubectl -n default get pvc,pv,pods
kubectl -n default exec deploy/app-cephfs-demo-dr -- ls -la /data
kubectl -n default exec deploy/app-cephfs-demo-dr -- cat /data/hello-rookceph.txt
kubectl -n default exec deploy/app-cephfs-demo-dr -- cat /data/app-time.txt
kubectl -n default exec deploy/app-cephfs-demo-dr -- cat /data/from-juju-vm.txt

# 3. 於 rookceph-lab-juju 使用新 k8s-dr 的 MON IP 重新掛載 /mnt/app-pv 交叉驗證
printf '%s' "${CSI_KEY}" | sudo tee /etc/ceph/csi-node.secret >/dev/null
sudo chmod 600 /etc/ceph/csi-node.secret
sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=${SUBVOL_PATH}" /mnt/app-pv \
  -o "mon_addr=${MON_ADDRS},secretfile=/etc/ceph/csi-node.secret"
ls -la /mnt/app-pv && cat /mnt/app-pv/hello-rookceph.txt /mnt/app-pv/app-time.txt /mnt/app-pv/from-juju-vm.txt
```

### 步驟 7.5：Cluster ID（`FSID`）前後比對驗收表（證實 K8s 換新、底層 Ceph 與資料完全沿用）

完成 DR 接管與雙重掛載驗證後，將階段 7 還原後的識別碼與 [階段 2](02_rook_ceph_deployment.md)／[階段 3](03_app_dynamic_pv_and_snapshot.md)／[階段 4](04_juju_vm_cephfs_mount.md) 原叢集基準，以及步驟 6 反面教材結果進行逐字比對：

| 比對項目與所屬階段 | Kubernetes `kube-system` UID | Ceph Cluster ID（`FSID`） | 實測現象與驗收結論 |
| :--- | :--- | :--- | :--- |
| **階段 2／3／4 原叢集基準**（`k8s-1..3`） | `d2b1f7fd-6830-48fb-8680-81b8b620451f`（舊 K8s 叢集） | `21ff1d6f-709f-466e-82d4-3e4460ebb5b8` | 創始叢集身分證（存入 `~/rookceph-dr-backup/fsid.txt` 與 `rook-ceph-mon.json`） |
| **階段 7 反面教材**（`k8s-dr-1..3` 未還原 Secret） | `f3540444-a0f1-492c-819d-119d52ddbefa`（全新 K8s 叢集） | 新隨機產生：`e6c8f6bb-ed46-4c0a-bb87-d97ec7e836b1`（6 顆裸碟仍刻著 `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`） | `osd-prepare` 偵測 `different ceph cluster "21ff1d6f-709f-466e-82d4-3e4460ebb5b8"`，主動跳過 `ceph_bluestore` 不格式化 |
| **階段 7 標準 DR 還原後**（`k8s-dr-1..3` 注入原 Secret） | `f3540444-a0f1-492c-819d-119d52ddbefa`（全新 K8s 叢集） | `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`（DR Dashboard `Cluster ID` / `ceph status` / `mount.ceph`） | **逐字 100% 吻合階段 2／3／4 原 Cluster ID**：證實 **K8s 叢集確實已經換新，但底層 Ceph Cluster ID 與全部資料完全沿用原本的** |

---

## 8. 步驟 F：建立 `snap-stage5` 與實測復原時間指標（`time-dr-lab` / `time-recovery`）

### 8.1 安全卸載並建立 `snap-stage5` 檢查點

比照階段 4 規範，建立快照前先在 `rookceph-lab-juju` 安全卸載 `/mnt/app-pv`，接著在 **LXD 宿主機**為目前活動中的 4 台 VM（`rookceph-lab-juju` 與 `rookceph-lab-k8s-dr-1..3`）及 6 顆 `rookceph-lab-osd-*` Volume 建立 `snap-stage5`（完成後可再重新掛載 `/mnt/app-pv` 供現場覆核）。

```bash
# 1. 先於 rookceph-lab-juju 安全卸載 /mnt/app-pv
lxc exec rookceph-lab-juju -- su - ubuntu -c "sudo umount /mnt/app-pv"

# 2. 為活動中的 4 台 VM 與 6 顆 OSD volume 建立 snap-stage5
for vm in rookceph-lab-juju rookceph-lab-k8s-dr-1 rookceph-lab-k8s-dr-2 rookceph-lab-k8s-dr-3; do
  lxc snapshot "${vm}" snap-stage5
done
for node in 1 2 3; do
  for slot in a b; do
    lxc storage volume snapshot btrfs-pool "rookceph-lab-osd-${node}${slot}" snap-stage5
  done
done

# 3. 使用專案自動化腳本執行全階段 21 項紅綠燈覆核
./scripts/rookceph_lab.sh status
./scripts/rookceph_lab.sh verify all
```

### 8.2 實測復原時間指標紀錄（`time-dr-lab` vs `time-recovery`）

以下時間指標皆依據本次實機執行之真實 UTC 時間戳記（Juju Task、Kubernetes `creationTimestamp`/`startedAt` 與指令起訖時間）計算：

| 指標名稱 | 計算起訖定義 | 實測時間 | 說明 |
| :--- | :--- | :---: | :--- |
| **`time-dr-lab`** | Juju 加入 DR 節點（`09:32:41Z` `juju add-model k8s-dr` + `add-machine`） → `app-cephfs-demo-dr` 轉為 `Running` 並讀回全部 3 份資料（`10:45:02Z`） | **72 分 21 秒**（`4,341` 秒） | 包含中間刻意先建 App 捕捉 `Pending`（13 秒）、未還原 Secret 誤用新 FSID 反面教材與清理重置（約 19 分）及實機排錯歷程 |
| **`time-recovery`** | 扣除故意試錯與反面教材清理，僅加總標準復原各階段實測耗時 | **23 分 52 秒**（`1,432` 秒） | 若扣除重建 K8s 叢集的 12 分 12 秒，純儲存層＋App 復原僅需 **11 分 40 秒** |

**`time-recovery` 實測分段加總明細**：
1. **Juju 納管 DR 節點並部署 Canonical K8s 1.35 就緒**（`09:32:41Z` → `09:44:53Z`）：`12 分 12 秒`（`732s`）
2. **將 6 顆存活 OSD 裸碟掛回 `k8s-dr-1..3`**：`5 秒`（`5s`）
3. **部署 Rook Operator + 還原 `rook-ceph-mon` Secret + 套用 `01-cluster.yaml`**（`10:06:17Z` → `10:08:24Z`）：`2 分 7 秒`（`127s`）
4. **因 `/var/lib/rook/mon-*` 全毀而重建 MON `store.db` 並喚起 6 顆 OSD `up/in`**（`update-mon-db` `66s + 40s` + `rebuild` `5s` + 單節點 `mon-a` `61s` + 6 OSD 啟動 `194s`）：`6 分 6 秒`（`366s`）
5. **恢復 `myfs`（`02-filesystem.yaml` + `ceph fs new --force` `142s` + `cephfs-data-scan` `20s` + 檔案歸位 `5s`）**：`2 分 47 秒`（`167s`）
6. **套用 `03-storageclass-cephfs.yaml` + `pv-cephfs-dr`（`staticVolume: "true"`）並讓 `app-cephfs-demo-dr` 轉為 `Running` 讀出資料**：`35 秒`（`35s`）
- **總計 `time-recovery`**：`732 + 5 + 127 + 366 + 167 + 35 = 1,432 秒`（**23 分 52 秒**）。

---

## 階段 7 驗收清單（Checklist）

- [x] 已於 K8s 叢集外部的 `rookceph-lab-juju` 建立 `~/rookceph-dr-backup/`，完整備份 `old-kube-system-uid.txt`、`fsid.txt`、`rook-ceph-mon.json`、`rook-ceph-admin-keyring.yaml`、`rook-csi-cephfs-node.yaml`、`rook-ceph-mon-endpoints.yaml`、`01-cluster.yaml`、`02-filesystem.yaml`、`03-storageclass-cephfs.yaml` 與 `app-cephfs-pv.yaml`/`pvc.yaml`。
- [x] 已安全卸載（`lxc config device remove`）3 台舊 K8s VM 上的 6 顆 `6GB` 裸碟並將 `rookceph-lab-k8s-1..3` 關機封存（保留 `snap-stage1`～`snap-stage4`），且於 `rookceph-lab-juju` 實測捕捉 `No route to host` 與 `mount error: no mds (Metadata Server) is up` 斷線錯誤後乾淨卸載 `/mnt/app-pv`。
- [x] 已建立 3 台全新雙網卡 VM（`rookceph-lab-k8s-dr-1..3`），於 Juju `k8s-dr` 模型部署 Canonical K8s `1.35/stable`（新 `kube-system` UID 與舊叢集不同），並將存活的 6 顆 `6GB` `ceph_bluestore` 裸碟掛回對應節點。
- [x] 已在 Ceph 與 PV 未恢復前先行建立 `app-cephfs-pvc-dr` 與 `app-cephfs-demo-dr`，實機捕捉 `Pending` 與 `unbound immediate PersistentVolumeClaims. not found` 錯誤事件。
- [x] 已實測「未還原 `rook-ceph-mon` Secret 誤用新 FSID」的反面教材，確認 `osd-prepare` 主動跳過既有 `ceph_bluestore` 裸碟不覆寫資料，隨後徹底清理並重新開始。
- [x] 已透過原 `rook-ceph-mon` Secret + `ceph-objectstore-tool` / `ceph-monstore-tool rebuild` + `ceph fs new --force` + `cephfs-data-scan` 接管 6 顆 OSD（`HEALTH_OK`、`6 osds: 6 up, 6 in`、`3 MON`），並已完成 **Cluster ID（`FSID`）前後比對驗收表**（新 K8s `kube-system` UID `f3540444-...` ≠ 舊 `d2b1f7fd-...`，但還原後 `Cluster ID` 與階段 2/3/4 同為 `21ff1d6f-709f-466e-82d4-3e4460ebb5b8`），且透過 `staticVolume: "true"` 靜態 `pv-cephfs-dr` 讓 `app-cephfs-demo-dr` 轉為 `Running` 完整救回 3 份階段 3/4 資料（Pod 與 Juju VM 雙重驗證通過）。
- [x] 已為活動中的 4 台 VM（`rookceph-lab-juju` + `rookceph-lab-k8s-dr-1..3`）與 6 顆 OSD 儲存卷建立 `snap-stage5` 檢查點，並完成 `time-dr-lab` / `time-recovery` 紀錄與 `./scripts/rookceph_lab.sh verify all` 全數通過（`PASS=21 FAIL=0`）。
- [x] 已於 `rookceph-lab-juju` 重設 `rook-app-pf.service` 與 `rook-dashboard-pf.service` 指向 `k8s-dr` 叢集（`--kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml`，加上 `Restart=always`），並於 `demo-ubuntu` 透過 `curl` 實測 Web App（`200 OK` 且顯示 3 份救回檔案）與 DR Dashboard（`200 OK` 及登入驗證通過），可供 MacBook Air 透過 SSH Tunnel 檢視。

---

## 宿主機人工驗證指令（於 demo-ubuntu 執行）

以下指令可直接於 LXD 宿主機（`vincent@demo-ubuntu`）複製執行，覆核階段 7 災難復原後的舊/新 VM 共存與快照、6 顆存活裸碟掛載、外部備份、Ceph 叢集健康度、靜態 PV 資料救回結果與 `rookceph_lab.sh` 總檢查：

```bash
# 1. 檢查實驗室 VM 狀態（舊 k8s-1..3 STOPPED 保有 4 個快照；juju 與 k8s-dr-1..3 RUNNING）與 6 顆 OSD 裸碟掛載
lxc list rookceph-lab- -c ns4tS
lxc storage volume list btrfs-pool | grep rookceph-lab-osd
for node in 1 2 3; do
  echo "=== rookceph-lab-k8s-dr-${node} disk devices ==="
  lxc config device show "rookceph-lab-k8s-dr-${node}"
done

# 2. 檢查 rookceph-lab-juju 上的災難復原外部備份、新舊 kube-system UID 與原始 FSID
lxc exec rookceph-lab-juju -- su - ubuntu -c "ls -la ~/rookceph-dr-backup && echo 'Old UID:' && cat ~/rookceph-dr-backup/old-kube-system-uid.txt && echo 'Original FSID:' && cat ~/rookceph-dr-backup/fsid.txt"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl get ns kube-system -o jsonpath='New UID: {.metadata.uid}{\"\n\"}'"

# 3. 檢查 Juju k8s-dr、Canonical K8s 節點與 Rook-Ceph 叢集接管狀態（比對 FSID 是否與備份一致）
lxc exec rookceph-lab-juju -- su - ubuntu -c "juju status -m k8s-dr"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl get nodes -o wide"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl -n rook-ceph get cephcluster,cephfilesystem"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd tree"

# 4. 檢查靜態 PV/PVC 重新綁定、app-cephfs-demo-dr Pod 讀回資料與 Juju VM /mnt/app-pv 掛載
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl -n default get pvc,pv,pods"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl -n default exec deploy/app-cephfs-demo-dr -- bash -c 'ls -la /data && cat /data/hello-rookceph.txt /data/app-time.txt /data/from-juju-vm.txt'"
lxc exec rookceph-lab-juju -- su - ubuntu -c "df -Th /mnt/app-pv && ls -la /mnt/app-pv && cat /mnt/app-pv/hello-rookceph.txt /mnt/app-pv/app-time.txt /mnt/app-pv/from-juju-vm.txt"

# 5. 檢查 snap-stage5（活動 VM 與 6 顆 OSD 卷）與舊機 snap-stage1..4 皆完好保存
for vm in rookceph-lab-juju rookceph-lab-k8s-dr-1 rookceph-lab-k8s-dr-2 rookceph-lab-k8s-dr-3; do
  echo "=== VM ${vm} ==="
  lxc info "${vm}" | grep "snap-stage5"
done
for vm in rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== Old VM ${vm} ==="
  lxc info "${vm}" | grep -E "Status:|snap-stage"
done
for node in 1 2 3; do
  for slot in a b; do
    echo "=== OSD rookceph-lab-osd-${node}${slot} ==="
    lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage5"
  done
done

# 6. 重設／檢查 k8s-dr 叢集的背景轉發服務（rook-app-pf 與 rook-dashboard-pf），並驗證 HTTP/HTTPS 回應與 Dashboard 密碼
lxc exec rookceph-lab-juju -- systemctl status rook-app-pf.service rook-dashboard-pf.service --no-pager
curl -sI http://10.28.93.233:8080
curl -s http://10.28.93.233:8080 | grep -E "app-time.txt|hello-rookceph.txt|from-juju-vm.txt"
curl -skI https://10.28.93.233:8443
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o jsonpath='{.data.password}' | base64 --decode && echo"
```

### 從 MacBook Air 瀏覽器檢視恢復後的 Web App（`http://localhost:8080`）與 DR Dashboard（`https://localhost:8443`）

階段 7 重建出全新的 `k8s-dr` 叢集後，原本在階段 2／3 啟動的 `rook-app-pf.service` 與 `rook-dashboard-pf.service` 仍指向舊的 `~/.kube/rookceph-lab.yaml`（且舊 Service 名稱為 `svc/app-cephfs-demo`）。若要從本機 MacBook Air 瀏覽器直接檢視恢復後的 Web App 與 DR Ceph Dashboard，請先將兩項常駐轉發服務切換至 `k8s-dr` 並建立本機 SSH 通道：

1. **於 `demo-ubuntu` 確認 `app-cephfs-demo-dr` Service 存在，並重設 `rookceph-lab-juju` 上的兩項常駐轉發服務**（注意必須指定 `--kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml` 並加上 `-p Restart=always -p RestartSec=3` 確保斷線自動重連）：

   ```bash
   # 確認 app-cephfs-demo-dr 與 rook-ceph-mgr-dashboard Service 皆已存在於 k8s-dr
   lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl -n default get svc app-cephfs-demo-dr"
   lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl -n rook-ceph get svc rook-ceph-mgr-dashboard"

   # 停止並清理舊階段殘留的 transient systemd 服務
   lxc exec rookceph-lab-juju -- systemctl stop rook-app-pf.service rook-dashboard-pf.service 2>/dev/null || true
   lxc exec rookceph-lab-juju -- systemctl reset-failed rook-app-pf.service rook-dashboard-pf.service 2>/dev/null || true

   # 重建指向 k8s-dr 叢集的背景 port-forward 服務（Restart=always）
   lxc exec rookceph-lab-juju -- systemd-run --unit=rook-app-pf --uid=ubuntu --gid=ubuntu -E HOME=/home/ubuntu \
     -p Restart=always -p RestartSec=3 \
     /snap/bin/kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n default port-forward --address 0.0.0.0 svc/app-cephfs-demo-dr 8080:8080

   lxc exec rookceph-lab-juju -- systemd-run --unit=rook-dashboard-pf --uid=ubuntu --gid=ubuntu -E HOME=/home/ubuntu \
     -p Restart=always -p RestartSec=3 \
     /snap/bin/kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443
   ```

2. **查出 DR 叢集 Ceph Dashboard 的實際登入密碼**：

   由於新 `k8s-dr` 叢集上的 Rook Operator 在重啟 `mgr` 時會同步套用新建的 `rook-ceph-dashboard-password` Secret（實測已驗證舊階段 2 密碼會回傳 `400 Invalid credentials`，而 `k8s-dr` Secret 內的新密碼可通過 `/api/auth` `201` 登入），請務必從 `rookceph-dr.yaml` 取出最新密碼：

   ```bash
   lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o jsonpath='{.data.password}' | base64 --decode && echo"
   ```

3. **於 MacBook Air 本機終端機建立 SSH Tunnel 連往 `demo-ubuntu`（`100.69.198.82`）**：

   可一條指令同時轉發 `8080`（Web App）與 `8443`（DR Dashboard）至本機：

   ```bash
   ssh -N -L 8080:10.28.93.233:8080 -L 8443:10.28.93.233:8443 vincent@100.69.198.82
   ```

4. **於 MacBook Air 瀏覽器檢視恢復後的兩項服務**：

   | 目標服務 | 瀏覽器網址 | 登入／驗證重點 |
   | :--- | :--- | :--- |
   | **恢復後的 Web App** | `http://localhost:8080` | 頁面下方檔案清單應完整顯示階段 3／4 留存的 `app-time.txt`、`from-juju-vm.txt` 與 `hello-rookceph.txt` |
   | **DR Ceph Dashboard** | `https://localhost:8443` | 接受自簽憑證警告後，以帳號 `admin` 與步驟 2 取得的 `k8s-dr` 密碼登入，確認 `HEALTH_OK`、6 顆 OSD `up/in` 與 `myfs` 狀態 |

   以下為實際於 MacBook Air 瀏覽器驗證恢復後服務之實機截圖：

   - **恢復後的 Web App（`http://localhost:8080`）**：重建後的 Pod `app-cephfs-demo-dr-86848d8594-jzf9z` 透過靜態 PV 掛載原 CephFS，頁面下方完整顯示災難前留存的 3 份檔案（`app-time.txt`、`from-juju-vm.txt`、`hello-rookceph.txt`）：

     ![階段 7 DR 恢復後的 Web App 檔案清單](assets/stage7_dr_webapp.png)

   - **DR Ceph Dashboard `Overview`（`https://localhost:8443`）**：`Details` 顯示已接管原本的 `Cluster ID: 21ff1d6f-709f-466e-82d4-3e4460ebb5b8`（與階段 2／3／4 原 Cluster ID 逐字相同，詳見上方「步驟 7.5：Cluster ID（`FSID`）前後比對驗收表」；`Ceph version: 20.2.4 tentacle`），`Status` 為綠燈 `Cluster`，`Capacity` 為 `0.46% of 36 GiB`（`Used: 169.3 MiB`），`Inventory` 顯示 `3 Hosts / 3 Monitors / 2 Managers / 6 OSDs` 全數綠燈正常：

     ![階段 7 DR Ceph Dashboard Overview 叢集健康總覽](assets/stage7_dr_dashboard_overview.png)

   - **DR Ceph Dashboard `File / File Systems`**：`myfs` 已啟用並恢復 `active`（Rank `0`，`myfs-a`）＋ `standby-replay`（Rank `0-s`，`myfs-b`）雙 MDS 高可用配置，且顯示 `Clients: 3`：

     ![階段 7 DR Ceph Dashboard File Systems (myfs) 狀態](assets/stage7_dr_dashboard_myfs.png)

---

## 實機驗證日誌（階段 7／實機檢查點 snap-stage5）

以下為 `2026-12-16` 於測試機（`demo-ubuntu` ＋ `rookceph-lab-juju` ＋ `rookceph-lab-k8s-dr-1..3`）實際執行之未經修改終端輸出日誌（已依隔離規範僅保留 `rookceph-lab-*` 與 `btrfs-pool` 項目，並排除宿主機其他無關實例）。

### 1. 步驟 A／B：外部備份、卸載裸碟停用舊機與捕捉 Juju VM 斷線錯誤

```text
ubuntu@rookceph-lab-juju:~$ ls -la ~/rookceph-dr-backup
total 68
drwx------  2 ubuntu ubuntu  4096 Dec 16 09:22 .
drwxr-x--- 10 ubuntu ubuntu  4096 Dec 16 07:40 ..
-rw-r--r--  1 ubuntu ubuntu  2588 Dec 16 09:22 01-cluster.yaml
-rw-r--r--  1 ubuntu ubuntu  1184 Dec 16 09:22 02-filesystem.yaml
-rw-r--r--  1 ubuntu ubuntu  1632 Dec 16 09:22 03-storageclass-cephfs.yaml
-rw-r--r--  1 ubuntu ubuntu 13363 Dec 16 09:22 05-app-pvc-pod.yaml
-rw-rw-r--  1 ubuntu ubuntu  1851 Dec 16 09:22 app-cephfs-pv.yaml
-rw-rw-r--  1 ubuntu ubuntu  1110 Dec 16 09:22 app-cephfs-pvc.yaml
-rw-rw-r--  1 ubuntu ubuntu    37 Dec 16 09:22 fsid.txt
-rw-rw-r--  1 ubuntu ubuntu    37 Dec 16 09:22 old-kube-system-uid.txt
-rw-rw-r--  1 ubuntu ubuntu    28 Dec 16 09:22 operator-image.txt
-rw-rw-r--  1 ubuntu ubuntu   672 Dec 16 09:22 rook-ceph-admin-keyring.yaml
-rw-rw-r--  1 ubuntu ubuntu  1313 Dec 16 09:22 rook-ceph-mon-endpoints.yaml
-rw-rw-r--  1 ubuntu ubuntu   549 Dec 16 09:22 rook-ceph-mon.json
-rw-rw-r--  1 ubuntu ubuntu   527 Dec 16 09:22 rook-csi-cephfs-node.yaml

ubuntu@rookceph-lab-juju:~$ cat ~/rookceph-dr-backup/old-kube-system-uid.txt && cat ~/rookceph-dr-backup/fsid.txt && cat ~/rookceph-dr-backup/operator-image.txt
d2b1f7fd-6830-48fb-8680-81b8b620451f
21ff1d6f-709f-466e-82d4-3e4460ebb5b8
docker.io/rook/ceph:v1.21.1
```

```text
vincent@demo-ubuntu:~$ for vm in rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do lxc stop --force "${vm}"; lxc config device remove "${vm}" osd-a; lxc config device remove "${vm}" osd-b; done
Device osd-a removed from rookceph-lab-k8s-1
Device osd-b removed from rookceph-lab-k8s-1
Device osd-a removed from rookceph-lab-k8s-2
Device osd-b removed from rookceph-lab-k8s-2
Device osd-a removed from rookceph-lab-k8s-3
Device osd-b removed from rookceph-lab-k8s-3

ubuntu@rookceph-lab-juju:~$ sudo umount -l /mnt/app-pv && mountpoint -q /mnt/app-pv && echo "Mounted" || echo "Unmounted cleanly"
Unmounted cleanly

ubuntu@rookceph-lab-juju:~$ nc -zv -w 3 10.28.93.135 6789
nc: connect to 10.28.93.135 port 6789 (tcp) failed: No route to host

ubuntu@rookceph-lab-juju:~$ timeout 15 sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=${SUBVOL_PATH}" /mnt/app-pv -o "mon_addr=10.28.93.135:6789/10.28.93.168:6789/10.28.93.114:6789,secretfile=/etc/ceph/csi-node.secret"; echo "MOUNT_EXIT=$?"
MOUNT_EXIT=124
mount error: no mds (Metadata Server) is up. The cluster might be laggy, or you may not be authorized
```

### 2. 步驟 C／D：建置 `k8s-dr` 新叢集、掛回裸碟與捕捉找不到 PV 的 `Pending` 錯誤

```text
vincent@demo-ubuntu:~$ lxc list rookceph-lab- -c ns4tS
+-----------------------+---------+--------------------------+-----------------+-----------+
|         NAME          |  STATE  |           IPV4           |      TYPE       | SNAPSHOTS |
+-----------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-juju     | RUNNING | 10.28.93.233 (enp5s0)    | VIRTUAL-MACHINE | 4         |
+-----------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-k8s-1    | STOPPED |                          | VIRTUAL-MACHINE | 4         |
+-----------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-k8s-2    | STOPPED |                          | VIRTUAL-MACHINE | 4         |
+-----------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-k8s-3    | STOPPED |                          | VIRTUAL-MACHINE | 4         |
+-----------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-k8s-dr-1 | RUNNING | 10.99.0.168 (enp6s0)     | VIRTUAL-MACHINE | 0         |
|                       |         | 10.28.93.21 (enp5s0)     |                 |           |
|                       |         | 10.1.1.182 (cilium_host) |                 |           |
+-----------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-k8s-dr-2 | RUNNING | 10.99.0.191 (enp6s0)     | VIRTUAL-MACHINE | 0         |
|                       |         | 10.28.93.129 (enp5s0)    |                 |           |
|                       |         | 10.1.2.176 (cilium_host) |                 |           |
+-----------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-k8s-dr-3 | RUNNING | 10.99.0.33 (enp6s0)      | VIRTUAL-MACHINE | 0         |
|                       |         | 10.28.93.149 (enp5s0)    |                 |           |
|                       |         | 10.1.0.246 (cilium_host) |                 |           |
+-----------------------+---------+--------------------------+-----------------+-----------+
```

```text
ubuntu@rookceph-lab-juju:~$ export KUBECONFIG=/home/ubuntu/.kube/rookceph-dr.yaml
ubuntu@rookceph-lab-juju:~$ kubectl get nodes -o wide
NAME                    STATUS   ROLES                  AGE     VERSION   INTERNAL-IP    EXTERNAL-IP   OS-IMAGE             KERNEL-VERSION      CONTAINER-RUNTIME
rookceph-lab-k8s-dr-1   Ready    control-plane,worker   6m31s   v1.35.0   10.28.93.21    <none>        Ubuntu 24.04.5 LTS   6.8.0-155-generic   containerd://2.1.5
rookceph-lab-k8s-dr-2   Ready    control-plane,worker   5m17s   v1.35.0   10.28.93.129   <none>        Ubuntu 24.04.5 LTS   6.8.0-155-generic   containerd://2.1.5
rookceph-lab-k8s-dr-3   Ready    control-plane,worker   4m59s   v1.35.0   10.28.93.149   <none>        Ubuntu 24.04.5 LTS   6.8.0-155-generic   containerd://2.1.5

ubuntu@rookceph-lab-juju:~$ echo -n "NEW kube-system UID: " && kubectl get ns kube-system -o jsonpath='{.metadata.uid}' && echo "" && echo -n "OLD kube-system UID: " && cat ~/rookceph-dr-backup/old-kube-system-uid.txt
NEW kube-system UID: f3540444-a0f1-492c-819d-119d52ddbefa
OLD kube-system UID: d2b1f7fd-6830-48fb-8680-81b8b620451f

ubuntu@rookceph-lab-juju:~$ kubectl apply -f ~/rookceph-dr-backup/05-app-pvc-pod-dr.yaml && sleep 12
persistentvolumeclaim/app-cephfs-pvc-dr created
configmap/app-cephfs-web-script created
deployment.apps/app-cephfs-demo-dr created
service/app-cephfs-demo-dr created

ubuntu@rookceph-lab-juju:~$ kubectl -n default get pods,pvc,pv
NAME                                      READY   STATUS    RESTARTS   AGE
pod/app-cephfs-demo-dr-86848d8594-rfv9g   0/1     Pending   0          12s

NAME                                      STATUS    VOLUME         CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
persistentvolumeclaim/app-cephfs-pvc-dr   Pending   pv-cephfs-dr   0                         rook-cephfs    <unset>                 12s

ubuntu@rookceph-lab-juju:~$ kubectl -n default describe pod -l app=app-cephfs-demo-dr | tail -n 5
Events:
  Type     Reason            Age   From               Message
  ----     ------            ----  ----               -------
  Warning  FailedScheduling  12s   default-scheduler  0/3 nodes are available: pod has unbound immediate PersistentVolumeClaims. not found
```

### 3. 反面教材實測：未還原 `rook-ceph-mon` Secret 誤用新 FSID 的保護日誌與清理後確認

```text
ubuntu@rookceph-lab-juju:~$ echo -n "NEW RANDOM FSID: " && kubectl -n rook-ceph get secret rook-ceph-mon -o jsonpath='{.data.fsid}' | base64 -d && echo ""
NEW RANDOM FSID: e6c8f6bb-ed46-4c0a-bb87-d97ec7e836b1

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get pods,cephcluster
NAME                                                            READY   STATUS      RESTARTS        AGE
pod/rook-ceph-mgr-a-694f89b887-rx797                            2/2     Running     0               40s
pod/rook-ceph-mgr-b-6b9b7d9d6d-sghdx                            2/2     Running     0               40s
pod/rook-ceph-mon-a-7bbf744659-mv6r5                            1/1     Running     0               82s
pod/rook-ceph-mon-b-f9b9b7985-7r62z                             1/1     Running     0               78s
pod/rook-ceph-mon-c-94bbf9f4d-4vwm7                             1/1     Running     0               67s
pod/rook-ceph-operator-596c78f547-t2bbf                         1/1     Running     0               5m13s
pod/rook-ceph-osd-prepare-rookceph-lab-k8s-dr-1-6jx6d           0/1     Completed   0               15s
pod/rook-ceph-osd-prepare-rookceph-lab-k8s-dr-2-9gdpk           0/1     Completed   0               15s
pod/rook-ceph-osd-prepare-rookceph-lab-k8s-dr-3-hn69x           0/1     Completed   0               15s
...
NAME                                 DATADIRHOSTPATH   MONCOUNT   AGE     PHASE   MESSAGE                        HEALTH      EXTERNAL   FSID
cephcluster.ceph.rook.io/rook-ceph   /var/lib/rook     3          3m45s   Ready   Cluster created successfully   HEALTH_OK              e6c8f6bb-ed46-4c0a-bb87-d97ec7e836b1

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph logs pod/rook-ceph-osd-prepare-rookceph-lab-k8s-dr-3-hn69x --all-containers=true | grep -E 'skipping|different ceph cluster|ceph_fsid'
2026-12-16 09:52:13.184881 I | cephosd: skipping device "sdb" because it contains a filesystem "ceph_bluestore"
2026-12-16 09:52:13.184918 I | cephosd: skipping device "sdc" because it contains a filesystem "ceph_bluestore"
        "ceph_fsid": "21ff1d6f-709f-466e-82d4-3e4460ebb5b8",
        "ceph_fsid": "21ff1d6f-709f-466e-82d4-3e4460ebb5b8",
2026-12-16 09:52:15.562151 I | cephosd: skipping osd.3: "24193f4d-9177-4143-bfe1-088f12f10f50" belonging to a different ceph cluster "21ff1d6f-709f-466e-82d4-3e4460ebb5b8"
2026-12-16 09:52:15.562157 I | cephosd: skipping osd.5: "efc7857f-aeaa-4384-9f66-14936043339b" belonging to a different ceph cluster "21ff1d6f-709f-466e-82d4-3e4460ebb5b8"
2026-12-16 09:52:15.562366 W | cephosd: skipping OSD configuration as no devices matched the storage settings for this node "rookceph-lab-k8s-dr-3"

vincent@demo-ubuntu:~$ for n in 1 2 3; do lxc exec "rookceph-lab-k8s-dr-${n}" -- lsblk -o NAME,SIZE,TYPE,FSTYPE /dev/sdb /dev/sdc; done
NAME SIZE TYPE FSTYPE
sdb    6G disk ceph_bluestore
sdc    6G disk ceph_bluestore
NAME SIZE TYPE FSTYPE
sdb    6G disk ceph_bluestore
sdc    6G disk ceph_bluestore
NAME SIZE TYPE FSTYPE
sdb    6G disk ceph_bluestore
sdc    6G disk ceph_bluestore
```

### 4. 步驟 E／F：`ceph-monstore-tool` 重建 MON、`cephfs-data-scan` 恢復、靜態 PV 救回與 `snap-stage5`

```text
# 還原原 rook-ceph-mon Secret 後，因 /var/lib/rook/mon-* 全毀導致新建 MON 停在 epoch 14（OSD 處於 epoch 38）：
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd dump | head -n 5
epoch 14
fsid 21ff1d6f-709f-466e-82d4-3e4460ebb5b8
...
# 跨 3 節點對 6 顆離線 OSD 依序執行 ceph-objectstore-tool --op update-mon-db：
osd.1   : 0 osdmaps trimmed, 38 osdmaps added.
osd.4   : 0 osdmaps trimmed, 0 osdmaps added.
osd.0   : 0 osdmaps trimmed, 0 osdmaps added.
osd.2   : 0 osdmaps trimmed, 0 osdmaps added.
osd.3   : 0 osdmaps trimmed, 0 osdmaps added.
osd.5   : 0 osdmaps trimmed, 0 osdmaps added.

# 經 ceph-monstore-tool rebuild、注入單節點 monmap 啟動 mon-a、調回 mgr/osd 並擴回 3 MON 後：
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph fs new myfs myfs-metadata myfs-replicated --force
new fs with metadata pool 2 and data pool 3

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph fs fail myfs
myfs marked not joinable; MDS cannot join the cluster. All MDS ranks marked failed.
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-journal-tool --rank=myfs:0 event recover_dentries summary
Events by type:
Errors: 0
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-data-scan scan_extents myfs-replicated
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-data-scan scan_inodes myfs-replicated
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- cephfs-data-scan scan_links --filesystem myfs
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph fs set myfs joinable true
myfs marked joinable; MDS may join as newly active.
```

```text
ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
  cluster:
    id:     21ff1d6f-709f-466e-82d4-3e4460ebb5b8
    health: HEALTH_OK
            (muted: AUTH_INSECURE_CLIENT_KEY_TYPE AUTH_INSECURE_KEYS_ALLOWED AUTH_INSECURE_KEYS_CREATABLE AUTH_INSECURE_ROTATING_SERVICE_KEY_TYPE)
 
  services:
    mon: 3 daemons, quorum a,d,e (age 17m) [leader: a]
    mgr: a(active, since 19m), standbys: b
    mds: 1/1 daemons up, 1 hot standby
    osd: 6 osds: 6 up (since 20m), 6 in (since 3h)
 
  data:
    volumes: 1/1 healthy
    pools:   3 pools, 65 pgs
    objects: 47 objects, 668 KiB
    usage:   169 MiB used, 36 GiB / 36 GiB avail
    pgs:     65 active+clean
 
  io:
    client:   1.3 KiB/s rd, 255 B/s wr, 2 op/s rd, 0 op/s wr

ubuntu@rookceph-lab-juju:~$ kubectl -n default get pvc,pv,pods
NAME                                      STATUS   VOLUME         CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
persistentvolumeclaim/app-cephfs-pvc-dr   Bound    pv-cephfs-dr   1Gi        RWX            rook-cephfs    <unset>                 31s

NAME                            CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS   CLAIM                       STORAGECLASS   VOLUMEATTRIBUTESCLASS   REASON   AGE
persistentvolume/pv-cephfs-dr   1Gi        RWX            Retain           Bound    default/app-cephfs-pvc-dr   rook-cephfs    <unset>                          31s

NAME                                      READY   STATUS    RESTARTS   AGE
pod/app-cephfs-demo-dr-86848d8594-jzf9z   1/1     Running   0          30s

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo-dr -- ls -la /data
total 6
drwxr-xr-x    2 root     root             3 Dec 16 10:34 .
drwxr-xr-x    1 root     root          4096 Dec 16 10:44 ..
-rw-r--r--    1 root     root            23 Dec 16 08:12 app-time.txt
-rw-r--r--    1 root     root            56 Dec 16 09:07 from-juju-vm.txt
-rw-r--r--    1 root     root            50 Dec 16 08:04 hello-rookceph.txt

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo-dr -- cat /data/hello-rookceph.txt /data/app-time.txt /data/from-juju-vm.txt
Hello Rook CephFS! timestamp=2026-12-16T08:04:18Z
Hello From Macbook Air
Verified from rookceph-lab-juju at 2026-12-16T09:07:46Z

ubuntu@rookceph-lab-juju:~$ df -Th /mnt/app-pv && cat /mnt/app-pv/hello-rookceph.txt /mnt/app-pv/app-time.txt /mnt/app-pv/from-juju-vm.txt
Filesystem                                                                                                                                               Type  Size  Used Avail Use% Mounted on
csi-cephfs-node@21ff1d6f-709f-466e-82d4-3e4460ebb5b8.myfs=/volumes/csi/csi-vol-624e4a00-9f3f-4fd1-b72c-68de61542944/71620c96-b94b-4d17-a463-87ed5a58cc65 ceph   12G     0   12G   0% /mnt/app-pv
Hello Rook CephFS! timestamp=2026-12-16T08:04:18Z
Hello From Macbook Air
Verified from rookceph-lab-juju at 2026-12-16T09:07:46Z
```

```text
vincent@demo-ubuntu:~$ ./scripts/rookceph_lab.sh verify all
...
=== 紅綠燈驗證總結報告 (環境已保留，未自動刪除) ===
[PASS] [Stage 1] LXD Storage Pool 存在 (btrfs-pool)
[PASS] [Stage 1] LXD Ceph Data 隔離網路存在 (rookceph-lab-cn)
[PASS] [Stage 1] 實驗室 VM 已建立（含 4 台基礎或含 k8s-dr 共存） (共 7 台: rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3 rookceph-lab-k8s-dr-1 rookceph-lab-k8s-dr-2 rookceph-lab-k8s-dr-3)
[PASS] [Stage 1] 4 台 VM 皆處於 RUNNING 狀態
[PASS] [Stage 1] btrfs-pool OSD 專屬磁碟 Volume 已建立 (共 6 顆)
[PASS] [Stage 1] VM 節點間 IPv4 互通檢查 (10.28.93.233 10.28.93.21 10.28.93.129 10.28.93.149)
[PASS] [Stage 2] 偵測 Kubernetes Control Plane (rookceph-lab-juju (/home/ubuntu/.kube/rookceph-dr.yaml))
[PASS] [Stage 2] Kubernetes 3 節點皆為 Ready (3/3)
[PASS] [Stage 2] kube-system 核心 Pod 狀態正常
[PASS] [Stage 3] rook-ceph Namespace 存在
[PASS] [Stage 3] rook-ceph-operator Deployment 就緒 (availableReplicas=1)
[PASS] [Stage 3] CephCluster rook-ceph 健康狀態 (phase=Ready, health=HEALTH_OK)
[PASS] [Stage 3] Ceph OSD Pod 數量滿足 3 副本需求 (Running OSDs=6)
[PASS] [Stage 3] Ceph Dashboard Service 已建立
[PASS] [Stage 4] CephFilesystem myfs 狀態就緒 (phase=Ready)
[PASS] [Stage 4] StorageClass rook-cephfs 已設定 (rook-ceph.cephfs.csi.ceph.com)
[PASS] [Stage 4] PVC app-cephfs-pvc-dr 已綁定 (Bound)
[PASS] [Stage 4] 範例 Pod 已掛載 CephFS 並讀取測試檔 (Hello Rook CephFS! timestamp=2026-12-16T08:04:18Z)
[PASS] [Stage 5] 靜態 PV pv-cephfs-dr 與 PVC app-cephfs-pvc-dr 已綁定 (Bound)
[PASS] [Stage 5] app-cephfs-demo-dr 救回全部階段 3/4 資料 (Hello From Macbook Air | Verified from rookceph-lab-juju at 2026-12-16T09:07:46Z)
[PASS] [Stage 5] 4 台活動 VM（juju + k8s-dr-1..3）具備 snap-stage5

總計：PASS=21  FAIL=0
```

### 5. `k8s-dr` 轉發服務重設、DR Dashboard 密碼與 `curl` 實機驗證

```text
ubuntu@rookceph-lab-juju:~$ kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n default get svc app-cephfs-demo-dr
NAME                 TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)    AGE
app-cephfs-demo-dr   ClusterIP   10.152.183.47   <none>        8080/TCP   68m

ubuntu@rookceph-lab-juju:~$ kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n rook-ceph get svc rook-ceph-mgr-dashboard
NAME                      TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)    AGE
rook-ceph-mgr-dashboard   ClusterIP   10.152.183.32   <none>        8443/TCP   47m

ubuntu@rookceph-lab-juju:~$ kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n rook-ceph get secret rook-ceph-dashboard-password -o jsonpath='{.data.password}' | base64 --decode && echo
]%bJP]aK|!YcQ+4vR>4I

vincent@demo-ubuntu:~$ lxc exec rookceph-lab-juju -- systemctl status rook-app-pf.service rook-dashboard-pf.service --no-pager
● rook-app-pf.service - /snap/bin/kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n default port-forward --address 0.0.0.0 svc/app-cephfs-demo-dr 8080:8080
     Loaded: loaded (/run/systemd/transient/rook-app-pf.service; transient)
  Transient: yes
     Active: active (running) since Wed 2026-12-16 10:54:19 UTC; 51s ago
   Main PID: 55270 (kubectl)
      Tasks: 7 (limit: 2177)
     Memory: 12.6M (peak: 13.0M)
        CPU: 123ms
     CGroup: /system.slice/rook-app-pf.service
             └─55270 /snap/kubectl/3882/kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n default port-forward --address 0.0.0.0 svc/app-cephfs-demo-dr 8080:8080

Dec 16 10:54:19 rookceph-lab-juju systemd[1]: Started rook-app-pf.service - /snap/bin/kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n default port-forward --address 0.0.0.0 svc/app-cephfs-demo-dr 8080:8080.
Dec 16 10:54:20 rookceph-lab-juju kubectl[55270]: Forwarding from 0.0.0.0:8080 -> 8080
Dec 16 10:54:38 rookceph-lab-juju kubectl[55270]: Handling connection for 8080
Dec 16 10:54:38 rookceph-lab-juju kubectl[55270]: Handling connection for 8080

● rook-dashboard-pf.service - /snap/bin/kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443
     Loaded: loaded (/run/systemd/transient/rook-dashboard-pf.service; transient)
  Transient: yes
     Active: active (running) since Wed 2026-12-16 10:54:19 UTC; 51s ago
   Main PID: 55288 (kubectl)
      Tasks: 7 (limit: 2177)
     Memory: 12.6M (peak: 13.2M)
        CPU: 143ms
     CGroup: /system.slice/rook-dashboard-pf.service
             └─55288 /snap/kubectl/3882/kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443

Dec 16 10:54:19 rookceph-lab-juju systemd[1]: Started rook-dashboard-pf.service - /snap/bin/kubectl --kubeconfig=/home/ubuntu/.kube/rookceph-dr.yaml -n rook-ceph port-forward --address 0.0.0.0 svc/rook-ceph-mgr-dashboard 8443:8443.
Dec 16 10:54:20 rookceph-lab-juju kubectl[55288]: Forwarding from 0.0.0.0:8443 -> 8443
Dec 16 10:54:38 rookceph-lab-juju kubectl[55288]: Handling connection for 8443
Dec 16 10:54:38 rookceph-lab-juju kubectl[55288]: Handling connection for 8443
Dec 16 10:54:38 rookceph-lab-juju kubectl[55288]: Handling connection for 8443
Dec 16 10:54:55 rookceph-lab-juju kubectl[55288]: Handling connection for 8443
Dec 16 10:54:55 rookceph-lab-juju kubectl[55288]: Handling connection for 8443
Dec 16 10:54:55 rookceph-lab-juju kubectl[55288]: E1216 10:54:55.682100   55288 portforward.go:404] "Unhandled Error" err="error copying from local connection to remote stream: writeto tcp4 10.28.93.233:8443->10.28.93.1:53072: read tcp4 10.28.93.233:8443->10.28.93.1:53072: read: connection reset by peer"

vincent@demo-ubuntu:~$ curl -sI http://10.28.93.233:8080
HTTP/1.0 200 OK
Server: BaseHTTP/0.6 Python/3.12.16
Date: Wed, 16 Dec 2026 10:55:10 GMT
Content-Type: text/html; charset=utf-8

vincent@demo-ubuntu:~$ curl -s http://10.28.93.233:8080 | grep -E "app-time.txt|hello-rookceph.txt|from-juju-vm.txt"
        <input id="filename" name="filename" type="text" placeholder="例如：app-time.txt" required />
                    <span class="file-name">app-time.txt</span>
                    <span class="file-name">from-juju-vm.txt</span>
                    <span class="file-name">hello-rookceph.txt</span>

vincent@demo-ubuntu:~$ curl -skI https://10.28.93.233:8443
HTTP/1.1 200 OK
Content-Type: text/html;charset=utf-8
Server: Ceph-Dashboard
Date: Wed, 16 Dec 2026 10:55:43 GMT
Content-Security-Policy: frame-ancestors 'self';
X-Content-Type-Options: nosniff
Strict-Transport-Security: max-age=63072000; includeSubDomains; preload
Content-Language: en-US
Vary: Accept-Language, Accept-Encoding
Cache-Control: no-cache
Last-Modified: Tue, 18 Aug 2026 01:43:39 GMT
Accept-Ranges: bytes
Content-Length: 23822
Set-Cookie: session_id=0d8ade80a6c9213bd8a5b336e021c8926c57977b; expires=Wed, 16 Dec 2026 11:55:43 GMT; Max-Age=3600; Path=/
```
