# 04｜從 Kubernetes 叢集外部掛載 CephFS PV（Juju 主控台實戰）

> **適用環境**：LXD 宿主機 ＋ `rookceph-lab-juju` 主控台 VM（位於 K8s 叢集之外）＋ 3 台 Kubernetes 節點 VM（延續階段 3 `snap-stage3`）  
> **使用軟體來源**：`kubectl`、`ceph-common`（Ubuntu `Main` 套件庫，實測版本 `19.2.3-0ubuntu0.24.04.3`，提供 `/usr/sbin/mount.ceph` 核心掛載工具）  
> **配套宣告檔**：[`manifests/01-cluster.yaml`](manifests/01-cluster.yaml)、[`manifests/05-app-pvc-pod.yaml`](manifests/05-app-pvc-pod.yaml)、[`manifests/06-snapshot-and-restore.yaml`](manifests/06-snapshot-and-restore.yaml)  
> **配套腳本**：[`scripts/rookceph_lab.sh`](scripts/rookceph_lab.sh)  
> **實作狀態聲明**：本指南已完成於測試機（`demo-ubuntu` ＋ `rookceph-lab-juju`）之**實機端到端驗證**，並建立 `snap-stage4` 檢查點（詳見文末「實機驗證日誌（Stage 4）」）。實測過程中已補充 **Ceph v20.2.4 ＋ Linux Kernel 6.8 金鑰相容性修正（改用 `rook-csi-cephfs-node` 之 `keyType: aes` 憑證）** 與 **新版 `mount.ceph` 零延遲語法**。

Kubernetes 裡的 `PV` 本質上只是指向底層儲存的「指標」。本階段要帶你跳脫 Kubernetes 叢集之外，直接登入作為獨立主控台的 `rookceph-lab-juju` VM，從 K8s 提取 `PV` 的真實 CephFS `subvolumePath`、叢集 `FSID`、Monitor 端點 IP 與相容於核心客戶端的 CephX 憑證（`rook-csi-cephfs-node`），再透過 Linux 原生核心客戶端 `mount -t ceph` 把階段 3 應用程式與瀏覽器寫入的資料夾直接掛載到 `/mnt/app-pv` 並雙向讀寫驗證，最後安全卸載建立 `snap-stage4` 檢查點（並可選擇重新掛載供人工覆核）。

---

## 架構總覽與學習目標

在動手前，先看懂 K8s 叢集外部的 `rookceph-lab-juju` VM 如何繞過 Pod 抽象層，直連 Rook-Ceph 底層叢集並掛載對應的 CephFS 子磁碟區：

```mermaid
flowchart LR
    Juju["rookceph-lab-juju (K8s 叢集外部主控台 / ceph-common)"]
    K8sAPI["Kubernetes API (讀取 PV / ConfigMap / Secret)"]
    CephMON["Ceph Monitors (rook-ceph-mon-endpoints)"]
    CephMDS["Ceph MDS (myfs Active Metadata Server)"]
    CephOSD["Ceph OSDs (6 顆 6GB 獨立裸碟)"]
    Subvol["CephFS Subvolume (/volumes/csi/csi-vol-.../<uuid>)"]

    Juju -- "1. 查詢 subvolumePath、Mon IP、Secret" --> K8sAPI
    Juju -- "2. mount -t ceph (csi-cephfs-node.1, secretfile)" --> CephMON
    Juju -- "3. 存取中繼資料與目錄樹" --> CephMDS
    Juju -- "4. 直接讀寫資料物件 (hello-rookceph.txt)" --> CephOSD
    CephMDS --- Subvol
    CephOSD --- Subvol
```

### 拓撲架構圖（階段 4）

![階段 4 架構圖](assets/stage4_arch.svg)

### 跨界掛載與雙向驗證流程圖（階段 4）

![階段 4 跨界掛載時序流程圖](assets/stage4_flow_mount.svg)

### 學習目標

完成本階段後，你將能夠：
- 從 Kubernetes `PV` 物件解析 CephFS CSI 的 `volumeAttributes.subvolumePath`，並學會透過 `rook-ceph-tools`（Toolbox）以 `ceph fs subvolume getpath` 交叉驗證真實路徑。
- 從 `rook-ceph-mon-endpoints` ConfigMap 與 `rook-csi-cephfs-node` Secret 提取正確格式的 Monitor IP、叢集 `FSID` 與相容於 Ubuntu 24.04 Linux Kernel `6.8`（`keyType: aes`）的純 Base64 金鑰，並了解為何 Ceph v20 預設的 `client.admin` 金鑰（AES-256）會被核心拒絕。
- 理解核心客戶端（Kernel CephFS Client）從 K8s 外部連入時對 MON、MDS 與 OSD 網路可達性的要求（`network.provider: host` 與節點網路打通原理）。
- 在 `rookceph-lab-juju` 安裝 `ceph-common`，透過 `mount -t ceph` 掛載目標 PV 的子路徑並直接驗證階段 3 寫入的測試資料。
- 安全卸載測試掛載點並建立 `snap-stage4` LXD 檢查點。

---

## 1. 核心觀念：Subvolume 路徑與叢集外掛載的三要素

> **白話一句話**：**CephFS `subvolumePath`** 就像是「大型共享倉庫裡的專屬隔間門牌號」。整個 `myfs` 檔案系統是一座巨大的共享倉庫，每當 Kubernetes 動態建立一顆 `PV`，CephFS CSI 就會在 `/volumes/csi/csi-vol-...` 底下開一間有配額限制的隔間，並把完整門牌寫進 `PV` 的 `volumeAttributes.subvolumePath` 欄位裡。

> **白話一句話**：要在 K8s 外部機器掛載 CephFS，你只需要集齊 **三把鑰匙**：(1) **找誰問路**（`Mon IP` 端點清單）、(2) **證明你是誰**（`client.admin` 或專屬帳號的純金鑰）、(3) **開哪一扇門**（該 `PV` 專屬的 `subvolumePath`）。

> [!IMPORTANT]
> **關鍵網路先修觀念（ClusterIP vs. Host Network）**：
> Linux 核心的 `mount -t ceph` 不只會連線到 Monitor（`6789`/`3300`），還必須直接與 Active MDS 及每一顆 OSD（`6800-7300` 埠區間）建立 TCP 連線。
> 若階段 2 套用的 [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml) 未設定 `spec.network.provider: host`，`rook-ceph-mon-endpoints` 會記錄 K8s 內部的 `ClusterIP`（且 MDS/OSD 綁定於 Pod IP），位於 K8s 叢集之外的 `rookceph-lab-juju` 將無法直接連通。本指南第 3 章會先檢查這一點，並示範如何切換為 `hostNetwork` 讓外部 VM 順利掛載。

---

## 2. 取得目標 `PV` 的真實 CephFS `subvolumePath`

首先決定要掛載哪一顆 `PVC` 的資料。請記得在階段 3 第 7 章時，我們曾模擬誤刪 `app-cephfs-pvc` 內的 `/data/hello-rookceph.txt`，並在 **7.1 節** 重啟過 `app-cephfs-demo` 讓 `/data/hello-rookceph.txt` 重建（同時保留使用者從瀏覽器寫入的 `app-time.txt` 等測試檔案）。因此本步驟先檢查 `/data` 現況即可；**僅當 `/data/hello-rookceph.txt` 尚未存在時**，才需要執行 `rollout restart`。

```bash
# 先確認目前 rookceph-lab-juju 環境已設定 KUBECONFIG
export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml

# 檢查目標 PVC 目錄內現有檔案（若階段 3 已依 7.1 節重建，應已含 hello-rookceph.txt 與自訂檔案）
kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data
kubectl -n default exec deploy/app-cephfs-demo -- cat /data/hello-rookceph.txt

# （選用）僅當 /data/hello-rookceph.txt 不存在時才需重啟重建：
# kubectl -n default rollout restart deployment/app-cephfs-demo
# kubectl -n default rollout status deployment/app-cephfs-demo --timeout=120s
```

確認檔案存在後，從目標 `PVC` 反查出它所綁定的 `PV` 名稱（若改測還原後的空間，將 PVC 名稱換成 `app-cephfs-pvc-restored` 即可）。

```bash
# 取得 app-cephfs-pvc 綁定的 PV 名稱
PV_NAME=$(kubectl -n default get pvc app-cephfs-pvc -o jsonpath='{.spec.volumeName}')
echo "Target PV: ${PV_NAME}"
```

接著檢視該 `PV` 的完整 YAML 定義，找到 `spec.csi.volumeAttributes` 底下的 `subvolumeName` 與 `subvolumePath`。

```bash
# 查看 PV 詳細資訊，確認 volumeAttributes.subvolumePath
kubectl get pv "${PV_NAME}" -o yaml
```

為了後續指令操作方便，我們直接以 `jsonpath` 將 `subvolumePath` 與 `subvolumeName` 存成環境變數印出確認。

```bash
# 擷取 subvolumePath 與 subvolumeName
SUBVOL_PATH=$(kubectl get pv "${PV_NAME}" -o jsonpath='{.spec.csi.volumeAttributes.subvolumePath}')
SUBVOL_NAME=$(kubectl get pv "${PV_NAME}" -o jsonpath='{.spec.csi.volumeAttributes.subvolumeName}')
echo "subvolumeName = ${SUBVOL_NAME}"
echo "subvolumePath = ${SUBVOL_PATH}"
```

如果你手邊有部署階段 2 的 `rook-ceph-tools`（Toolbox Pod），也可以從 Ceph 原生工具驗證這條路徑完全吻合（Ceph CSI 預設使用的 subvolume group 名稱為 `csi`）。

```bash
# 選用對照：透過 rook-ceph-tools 查詢底層 CephFS Subvolume 真實路徑
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- \
  ceph fs subvolume getpath myfs "${SUBVOL_NAME}" csi
```

---

## 3. 取出 Ceph Monitor IP 與金鑰憑證，並確認網路可達性

有了 `SUBVOL_PATH` 之後，接下來從 `rook-ceph` Namespace 的 ConfigMap 與 Secret 取出 Monitor IP 與連線金鑰。先檢視 `rook-ceph-mon-endpoints` 記錄的位址清單。

```bash
# 從 rook-ceph-mon-endpoints ConfigMap 讀取 Monitor 端點
kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath='{.data.data}{"\n"}'
```

利用 `sed` 去除 `a=`、`b=`、`c=` 等 Monitor ID 前綴，整理成 `mount -t ceph` 可直接接受的逗號分隔 `<IP>:6789` 格式。

```bash
# 轉換成純 IP:6789 清單，並檢查是否為外部可直連的 K8s Node IP
MON_IPS=$(kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath='{.data.data}' | sed 's/[a-zA-Z0-9_-]*=//g')
echo "MON_IPS = ${MON_IPS}"
```

> [!WARNING]
> **檢查 `MON_IPS` 是否屬於 `rookceph-lab-juju` 可達網段**：
> - 若 `MON_IPS` 顯示的是與 3 台 K8s VM 相同的區域網段 IP（例如 LXD `lxdbr0` 網段），代表已啟用 Host Networking，可直接進行下一步。
> - 若 `MON_IPS` 顯示的是 K8s 內部 `ClusterIP`（常見如 `10.152.183.x` 或 `10.96.x.x`），則集群外部的 `rookceph-lab-juju` **無法直連 MON 與 OSD/MDS Pod IP**。請執行下方指令為 `CephCluster` 啟用 `network.provider: host`，Rook Operator 會自動將 MON、MDS 與 OSD 切換綁定至 K8s VM 節點 IP（Rook 官方 `NetworkSpec` 文件指出由空值切換為 `host` 時會自動執行 MON failover，切換期間請勿中斷操作）。

```bash
# 僅當 MON_IPS 為 K8s 內部 ClusterIP 時執行：啟用 host networking 讓外部 VM 可直連 Ceph
kubectl -n rook-ceph patch cephcluster rook-ceph --type=merge -p '{"spec":{"network":{"provider":"host"}}}'
```

若執行了上一步切換為 `host`，需等待 CephCluster 重新收斂完成（約 1–3 分鐘），再次讀取 `MON_IPS` 確認已變更為 3 台 K8s VM 的節點 IP，並在 `rookceph-lab-juju` 測試 `6789` 埠連通性。

```bash
# 等待 CephCluster 回到 Ready 且重新取得已更新的節點 Monitor IP
kubectl -n rook-ceph wait --for=jsonpath='{.status.phase}'=Ready cephcluster/rook-ceph --timeout=300s
MON_IPS=$(kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath='{.data.data}' | sed 's/[a-zA-Z0-9_-]*=//g')
echo "Updated MON_IPS = ${MON_IPS}"
```

在 `rookceph-lab-juju` 測試第一個 Monitor 的 `6789`（Ceph v1 messenger）與 `3300`（v2 messenger）埠是否暢通，確保防火牆與路由皆已放行。

```bash
# 取出第一組 Mon IP 並於 rookceph-lab-juju 驗證 TCP 6789 埠連通性
FIRST_MON_IP=$(printf '%s' "${MON_IPS}" | cut -d',' -f1 | cut -d':' -f1)
nc -zv "${FIRST_MON_IP}" 6789
```

網路確認無誤後，接著取出叢集 `FSID` 與連線金鑰。

> [!IMPORTANT]
> **實機踩坑提醒（Ceph v20.2.4 ＋ Ubuntu 24.04 Kernel `6.8` 金鑰格式相容性）**：
> 在本實驗室環境（Ceph `v20.2.4` ＋ Ubuntu 24.04 核心 `6.8.0-155-generic`）實測時，若直接取出 `rook-ceph-admin-keyring`（`client.admin`）的金鑰執行 `mount -t ceph`，核心會回報：
> `secret is not valid base64: Invalid argument` / `adding ceph secret key to kernel failed: Invalid argument`。
> 
> **原因剖析**：Ceph v20 預設替一般帳號（包含 `client.admin`）核發 `0x0002`（AES-256、解碼後 `44` bytes / Base64 長度 `60` 字元）的新式金鑰，需要 Linux Kernel `>= 7.0` 才支援；而階段 2 的 [`manifests/01-cluster.yaml`](manifests/01-cluster.yaml) 特地為 CSI 帳號設定了 `spec.security.cephx.csi.keyType: aes`，因此 **`rook-csi-cephfs-node` Secret 內的 `csi-cephfs-node.1` 採用傳統 `0x0001` 格式（解碼後 `28` bytes / Base64 長度 `40` 字元）**，可被 Linux Kernel `6.8` 原生掛載且權限僅限 CephFS（符合最小權限原則）。

```bash
# 取得叢集 FSID（應與階段 2/3 原叢集一致：21ff1d6f-709f-466e-82d4-3e4460ebb5b8）與 rook-csi-cephfs-node 的 CephFS 帳號與純金鑰（40 字元 AES-128 相容金鑰）
FSID=$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.ceph.fsid}')
CSI_USER=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userID}' | base64 -d)
CSI_KEY=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userKey}' | base64 -d)
echo "FSID     = ${FSID}"
echo "CSI_USER = ${CSI_USER} (key_len=${#CSI_KEY})"
```

> [!NOTE]
> **生產環境最小權限補充**：若不想沿用 `rook-csi-cephfs-node` 憑證，也可透過 `rook-ceph-tools` 執行 `ceph auth get-or-create client.juju-cephfs mon 'allow r' mds 'allow rw' osd 'allow rwx tag cephfs metadata=*, allow rw tag cephfs data=*' --key_type aes` 另行核發獨立帳號並指定 `--key_type aes` 供 Kernel `6.8` 使用。

---

## 4. 在 `rookceph-lab-juju` 安裝 `ceph-common` 並建立 Secret 檔案

接下來的所有操作皆在 **`rookceph-lab-juju` 主控台 VM 內** 執行。先安裝 Ubuntu 官方 `Main` 套件庫提供的 `ceph-common`，取得核心掛載輔助程式 `/usr/sbin/mount.ceph`（`/sbin/mount.ceph` 為符號連結）。

```bash
# 在 rookceph-lab-juju 安裝 ceph-common（提供 /usr/sbin/mount.ceph 工具）
sudo apt-get update
sudo apt-get install -y ceph-common
which mount.ceph
```

安裝完成後建立 `/etc/ceph` 目錄，將上一步取出的 `CSI_KEY` 寫入 `/etc/ceph/csi-node.secret`，並把權限鎖定為 `600`（僅 `root` 可讀寫，且檔案內必須只有 `40` 字元純金鑰字串，不可夾帶 `[client...]`、`key = ` 或換行符號）。

```bash
# 建立 /etc/ceph/csi-node.secret 並設定 600 嚴格權限（請確認 ${CSI_KEY} 長度為 40）
sudo mkdir -p /etc/ceph
printf '%s' "${CSI_KEY}" | sudo tee /etc/ceph/csi-node.secret >/dev/null
sudo chmod 600 /etc/ceph/csi-node.secret
sudo wc -c /etc/ceph/csi-node.secret
sudo stat -c '%a %U:%G %n' /etc/ceph/csi-node.secret
```

---

## 5. 在 `rookceph-lab-juju` 掛載 CephFS 並驗證階段 3 檔案

在 `rookceph-lab-juju` 建立掛載目錄 `/mnt/app-pv`，接著使用 **`mount.ceph`（Ceph `19.2.3`）新版語法** 執行掛載：

- **裝置來源格式**：`<CSI_USER>@<FSID>.myfs=<SUBVOL_PATH>`
  - 實測展開範例：`csi-cephfs-node.1@21ff1d6f-709f-466e-82d4-3e4460ebb5b8.myfs=/volumes/csi/csi-vol-624e4a00-9f3f-4fd1-b72c-68de61542944/71620c96-b94b-4d17-a463-87ed5a58cc65`
  - **關鍵身分標注**：其中的 **`21ff1d6f-709f-466e-82d4-3e4460ebb5b8`** 即為 **[階段 2](02_rook_ceph_deployment.md)／[階段 3](03_app_dynamic_pv_and_snapshot.md) 原叢集之 Cluster ID（`FSID`）**，Linux 核心會憑此 `FSID` 與 `mon_addr` 直接連入原 Ceph 叢集而非透過 K8s `ClusterIP` 轉介。
- **Monitor 位址格式**：將逗號轉換為斜線 `/`（`mon_addr=ip1:6789/ip2:6789/ip3:6789`）

> **白話一句話（為什麼推薦用新版 `<user>@<fsid>.myfs=<path>` 搭配 `mon_addr=...`？）**：
> 實測發現，若使用舊版 `ip1,ip2,ip3:/path` 語法且本機沒有 `/etc/ceph/ceph.conf`，`ceph-common 19.2.3` 的 `mount.ceph` 會先花約 **10 秒** 嘗試查詢 DNS SRV（`_ceph-mon._tcp`）失敗後才退回掛載；改用新版 `<user>@<fsid>.myfs=<path>` 搭配 `mon_addr=ip1/ip2/ip3` 則可在 **0.05 秒內零警告瞬時掛載**。

```bash
# 將 MON_IPS 的逗號轉為斜線，並以新版 mount -t ceph 語法瞬時掛載
MON_ADDRS=$(printf '%s' "${MON_IPS}" | tr ',' '/')
sudo mkdir -p /mnt/app-pv
sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=${SUBVOL_PATH}" /mnt/app-pv \
  -o "mon_addr=${MON_ADDRS},secretfile=/etc/ceph/csi-node.secret"
```

掛載完成後，先用 `df -Th` 檢查掛載型別是否為 `ceph` 且容量配額吻合階段 3 PVC 的 `1.0G` 限制（CephFS CSI 會透過目錄配額 `ceph.quota.max_bytes` 控管大小）。

```bash
# 確認掛載成功與容量顯示
df -Th /mnt/app-pv
```

現在直接在 `rookceph-lab-juju` 查看 `/mnt/app-pv` 目錄內容，讀取階段 3 應用程式寫入的 `hello-rookceph.txt` 與使用者從瀏覽器新增的 `app-time.txt` 等所有檔案，確認資料內容完全一致！

```bash
# 在 K8s 外部的 rookceph-lab-juju VM 直接讀取階段 3 應用程式與瀏覽器寫入的檔案
ls -la /mnt/app-pv
cat /mnt/app-pv/hello-rookceph.txt
cat /mnt/app-pv/app-time.txt
```

你還可以進一步實測跨界雙向同步：在 `rookceph-lab-juju` 的 `/mnt/app-pv` 新增一筆 `from-juju-vm.txt`，然後從 K8s 內的 `app-cephfs-demo` Pod 讀取驗證兩者指向同一份底層資料。

```bash
# 實測跨界寫入：由外部 Juju VM 寫入檔案並於 K8s Pod 內即時讀取驗證
echo "Verified from rookceph-lab-juju at $(date -u +%Y-%m-%dT%H:%M:%SZ)" | sudo tee /mnt/app-pv/from-juju-vm.txt
kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data
kubectl -n default exec deploy/app-cephfs-demo -- cat /data/from-juju-vm.txt
```

驗證完畢後，為了避免在拍攝 `snap-stage4` 快照時將活躍中的核心 CephFS 掛載狀態一同凍結（導致日後還原快照時掛載點卡死或關機逾時），請**先安全卸載 `/mnt/app-pv` 再建立 `snap-stage4`**；待 `snap-stage4` 建立完成後，若要留給人員現場查驗，再重新執行一次 `mount -t ceph` 掛起即可。

```bash
# 建立快照前先安全卸載 /mnt/app-pv（保留 /etc/ceph/csi-node.secret 供日後查驗）
sudo umount /mnt/app-pv
mountpoint -q /mnt/app-pv && echo "Mounted" || echo "Unmounted cleanly"
```

---

## 6. 建立階段 4 乾淨檢查點（`snap-stage4`）

確認 `/mnt/app-pv` 已安全卸載且 Ceph 維持 `HEALTH_OK` 後，回到 **LXD 宿主機（`vincent@demo-ubuntu`）** 為全部 4 台 `rookceph-lab-*` VM 與 `btrfs-pool` 上的 6 顆 `rookceph-lab-osd-*` 獨立區塊卷同步建立 `snap-stage4` 檢查點，保存本階段配置與資料時間點，準備迎接階段 5 的極限災難復原演練。

```bash
# 在 LXD 宿主機以 ^rookceph-lab- 前綴建立 4 台 VM 與 6 顆 OSD 卷的 snap-stage4 快照
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "Creating snap-stage4 on VM ${vm}..."
  lxc snapshot "${vm}" snap-stage4
done

for node in 1 2 3; do
  for slot in a b; do
    vol="rookceph-lab-osd-${node}${slot}"
    echo "Creating snap-stage4 on OSD volume ${vol}..."
    lxc storage volume snapshot btrfs-pool "${vol}" snap-stage4
  done
done
```

確認 4 台 VM 與 6 顆 OSD 儲存卷皆已具備 `snap-stage4` 快照：

```bash
# 驗證 4 台 VM 與 6 顆 OSD 儲存卷皆具備 snap-stage4 快照
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== VM ${vm} ==="
  lxc info "${vm}" | grep "snap-stage4"
done

for node in 1 2 3; do
  for slot in a b; do
    echo "=== OSD rookceph-lab-osd-${node}${slot} ==="
    lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage4"
  done
done
```

> [!TIP]
> **保留現場掛載供人工查驗（選用）**：`snap-stage4` 已在卸載狀態下安全凍結；若希望階段 4 完成後在 `rookceph-lab-juju` 直接看到 `/mnt/app-pv` 掛載狀態與所有檔案，可於拍完快照後再執行一次 `mount -t ceph` 重新掛起（本實驗室實機已於拍完 `snap-stage4` 後重新掛載 `/mnt/app-pv` 供後續查驗，進入階段 5 銷毀演練前記得依階段 5 指引卸載即可）。

---

## 階段 4 驗收清單（Checklist）

- [x] 已從 `app-cephfs-pvc` 綁定之 `PV`（`pvc-3112fe21-4c14-48db-bc4b-af774857bbc6`）取得真實 CephFS `subvolumePath`，並透過 `rook-ceph-tools` 確認與 `ceph fs subvolume getpath` 完全一致。
- [x] 已從 `rook-ceph-mon-endpoints` 取得 `lxdbr0` 網段 Monitor IP（`10.28.93.135:6789,10.28.93.168:6789,10.28.93.114:6789`），且測試 TCP `6789` 與 `3300` 埠連通性通過。
- [x] 已驗證 Ceph v20 `client.admin`（AES-256 `60` 字元金鑰）於 Linux Kernel `6.8` 之相容性限制，並改由 `rook-csi-cephfs-node`（`csi-cephfs-node.1`，`keyType: aes` `40` 字元金鑰）以 `600` 權限建立 `/etc/ceph/csi-node.secret`。
- [x] 已在 `rookceph-lab-juju` 安裝 `ceph-common`（`19.2.3-0ubuntu0.24.04.3`，具備 `/usr/sbin/mount.ceph`），透過新版 `mount -t ceph` 語法瞬時掛載至 `/mnt/app-pv`，讀回階段 3 檔案（`hello-rookceph.txt`、`app-time.txt`）並驗證跨界寫入同步（`from-juju-vm.txt`）。
- [x] 已先安全卸載 `/mnt/app-pv` 並為 4 台 `rookceph-lab-*` VM 與 6 顆 `rookceph-lab-osd-*` 儲存卷建立 `snap-stage4` 檢查點，隨後重新掛載 `/mnt/app-pv` 供現場人工覆核。

---

## 宿主機人工驗證指令（於 demo-ubuntu 執行）

以下指令可直接於 LXD 宿主機（`vincent@demo-ubuntu`）複製執行，覆核階段 4 的 `subvolumePath`、`MON_IPS`、`ceph-common` 套件、叢集外 `mount -t ceph` 掛載狀態、跨界檔案內容與 `snap-stage4` 檢查點（目前已保留 `/mnt/app-pv` 掛載於 `rookceph-lab-juju` 供直接檢視）：

```bash
# 1. 檢查目標 PV 的 subvolumePath 與 Ceph Monitor 端點（須為 lxdbr0 節點 IP）
lxc exec rookceph-lab-juju -- su - ubuntu -c '
  export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
  PV_NAME=$(kubectl -n default get pvc app-cephfs-pvc -o jsonpath="{.spec.volumeName}")
  echo "Target PV: ${PV_NAME}"
  kubectl get pv "${PV_NAME}" -o jsonpath="{.spec.csi.volumeAttributes.subvolumePath}{\"\n\"}"
  kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath="{.data.data}{\"\n\"}"
'

# 2. 檢查 rookceph-lab-juju 上的 mount.ceph、/etc/ceph/csi-node.secret 權限與 /mnt/app-pv 掛載狀態
lxc exec rookceph-lab-juju -- which mount.ceph
lxc exec rookceph-lab-juju -- sudo stat -c "%a %U:%G %n" /etc/ceph/csi-node.secret
lxc exec rookceph-lab-juju -- df -Th /mnt/app-pv
lxc exec rookceph-lab-juju -- ls -la /mnt/app-pv
lxc exec rookceph-lab-juju -- bash -c 'for f in /mnt/app-pv/*; do echo "==> $f <=="; cat "$f"; echo ""; done'

# 3. 檢查 4 台實驗室 VM 與 6 顆 OSD 儲存卷是否皆已建立 snap-stage4 快照
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== VM ${vm} ==="
  lxc info "${vm}" | grep "snap-stage4"
done
for node in 1 2 3; do
  for slot in a b; do
    echo "=== OSD rookceph-lab-osd-${node}${slot} ==="
    lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage4"
  done
done
```

---

## 實機驗證日誌（Stage 4）

以下為 `2026-12-16` 於測試機實際執行之未經修改終端輸出日誌（已依隔離規範僅涵蓋 `rookceph-lab-*` 與 `btrfs-pool`）。

### 1. 反查 `PV` `subvolumePath`、交叉驗證與 Monitor 連通性實測

```text
ubuntu@rookceph-lab-juju:~$ export KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml
ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data
total 5
drwxr-xr-x    2 root     root             2 Dec 16 08:12 .
drwxr-xr-x    1 root     root          4096 Dec 16 08:04 ..
-rw-r--r--    1 root     root            23 Dec 16 08:12 app-time.txt
-rw-r--r--    1 root     root            50 Dec 16 08:04 hello-rookceph.txt

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- cat /data/hello-rookceph.txt
Hello Rook CephFS! timestamp=2026-12-16T08:04:18Z

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- cat /data/app-time.txt
Hello From Macbook Air

ubuntu@rookceph-lab-juju:~$ PV_NAME=$(kubectl -n default get pvc app-cephfs-pvc -o jsonpath='{.spec.volumeName}') && echo "Target PV: ${PV_NAME}"
Target PV: pvc-3112fe21-4c14-48db-bc4b-af774857bbc6

ubuntu@rookceph-lab-juju:~$ SUBVOL_NAME=$(kubectl get pv "${PV_NAME}" -o jsonpath='{.spec.csi.volumeAttributes.subvolumeName}') && SUBVOL_PATH=$(kubectl get pv "${PV_NAME}" -o jsonpath='{.spec.csi.volumeAttributes.subvolumePath}') && echo "subvolumeName = ${SUBVOL_NAME}" && echo "subvolumePath = ${SUBVOL_PATH}"
subvolumeName = csi-vol-624e4a00-9f3f-4fd1-b72c-68de61542944
subvolumePath = /volumes/csi/csi-vol-624e4a00-9f3f-4fd1-b72c-68de61542944/71620c96-b94b-4d17-a463-87ed5a58cc65

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph fs subvolume getpath myfs "${SUBVOL_NAME}" csi
/volumes/csi/csi-vol-624e4a00-9f3f-4fd1-b72c-68de61542944/71620c96-b94b-4d17-a463-87ed5a58cc65

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath='{.data.data}'; echo ""
c=10.28.93.135:6789,a=10.28.93.168:6789,b=10.28.93.114:6789

ubuntu@rookceph-lab-juju:~$ MON_IPS=$(kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath='{.data.data}' | sed 's/[a-zA-Z0-9_-]*=//g') && echo "MON_IPS = ${MON_IPS}"
MON_IPS = 10.28.93.135:6789,10.28.93.168:6789,10.28.93.114:6789

ubuntu@rookceph-lab-juju:~$ FIRST_MON_IP=$(printf '%s' "${MON_IPS}" | cut -d',' -f1 | cut -d':' -f1) && nc -zv "${FIRST_MON_IP}" 6789 && nc -zv "${FIRST_MON_IP}" 3300
Connection to 10.28.93.135 6789 port [tcp/*] succeeded!
Connection to 10.28.93.135 3300 port [tcp/*] succeeded!
```

### 2. 安裝 `ceph-common` 與實機診斷 `client.admin` vs `rook-csi-cephfs-node` 金鑰差異

```text
ubuntu@rookceph-lab-juju:~$ sudo apt-get update && sudo apt-get install -y ceph-common
...
Setting up ceph-common (19.2.3-0ubuntu0.24.04.3) ...
ubuntu@rookceph-lab-juju:~$ which mount.ceph && dpkg -l ceph-common | grep ^ii
/usr/sbin/mount.ceph
ii  ceph-common    19.2.3-0ubuntu0.24.04.3 amd64        common utilities to mount and interact with a ceph storage cluster

# 初次嘗試以 rook-ceph-admin-keyring (60 字元 AES-256 金鑰) 於 Linux Kernel 6.8.0-155-generic 掛載時失敗：
ubuntu@rookceph-lab-juju:~$ sudo mount -t ceph "${MON_IPS}:${SUBVOL_PATH}" /mnt/app-pv -o name=admin,secretfile=/etc/ceph/admin.secret,mds_namespace=myfs
did not load config file, using default settings.
2026-12-16T09:05:21.895+0000 7d201ac84040 -1 Errors while parsing config file!
2026-12-16T09:05:21.895+0000 7d201ac84040 -1 can't open ceph.conf: (2) No such file or directory
unable to get monitor info from DNS SRV with service name: ceph-mon
2026-12-16T09:05:31.915+0000 7d201ac84040 -1 failed for service _ceph-mon._tcp
secret is not valid base64: Invalid argument.
adding ceph secret key to kernel failed: Invalid argument
couldn't append secret option: -22

# 比對金鑰二進位標頭：client.admin 為 0x0002 (44 bytes)，rook-csi-cephfs-node 為 0x0001 (28 bytes / keyType: aes)
ubuntu@rookceph-lab-juju:~$ uname -r
6.8.0-155-generic

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userKey}' | base64 -d | wc -c
40

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph auth get client.csi-cephfs-node.1
[client.csi-cephfs-node.1]
	key = <REDACTED>
	caps mds = "allow rw"
	caps mgr = "allow rw"
	caps mon = "allow r"
	caps osd = "allow rwx tag cephfs metadata=*, allow rw tag cephfs data=*"
```

### 3. 改用 `rook-csi-cephfs-node` ＋新版 `mount.ceph` 瞬時掛載與跨界讀寫實測

```text
ubuntu@rookceph-lab-juju:~$ CSI_USER=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userID}' | base64 -d) && CSI_KEY=$(kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userKey}' | base64 -d) && echo "CSI_USER=${CSI_USER} (key_len=${#CSI_KEY})"
CSI_USER=csi-cephfs-node.1 (key_len=40)

ubuntu@rookceph-lab-juju:~$ printf '%s' "${CSI_KEY}" | sudo tee /etc/ceph/csi-node.secret >/dev/null && sudo chmod 600 /etc/ceph/csi-node.secret && sudo stat -c '%a %U:%G %n' /etc/ceph/csi-node.secret
600 root:root /etc/ceph/csi-node.secret

ubuntu@rookceph-lab-juju:~$ FSID=$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.ceph.fsid}') && MON_ADDRS=$(kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints -o jsonpath='{.data.data}' | sed 's/[a-zA-Z0-9_-]*=//g; s/,/\//g')
ubuntu@rookceph-lab-juju:~$ time sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=${SUBVOL_PATH}" /mnt/app-pv -o "mon_addr=${MON_ADDRS},secretfile=/etc/ceph/csi-node.secret"

real	0m0.044s
user	0m0.012s
sys	0m0.012s

ubuntu@rookceph-lab-juju:~$ df -Th /mnt/app-pv
Filesystem                                                                                                                                                 Type  Size  Used Avail Use% Mounted on
csi-cephfs-node.1@21ff1d6f-709f-466e-82d4-3e4460ebb5b8.myfs=/volumes/csi/csi-vol-624e4a00-9f3f-4fd1-b72c-68de61542944/71620c96-b94b-4d17-a463-87ed5a58cc65 ceph  1.0G     0  1.0G   0% /mnt/app-pv

ubuntu@rookceph-lab-juju:~$ ls -la /mnt/app-pv
total 5
drwxr-xr-x 2 root root    2 Dec 16 08:12 .
drwxr-xr-x 3 root root 4096 Dec 16 09:05 ..
-rw-r--r-- 1 root root   23 Dec 16 08:12 app-time.txt
-rw-r--r-- 1 root root   50 Dec 16 08:04 hello-rookceph.txt

ubuntu@rookceph-lab-juju:~$ cat /mnt/app-pv/hello-rookceph.txt
Hello Rook CephFS! timestamp=2026-12-16T08:04:18Z

ubuntu@rookceph-lab-juju:~$ cat /mnt/app-pv/app-time.txt
Hello From Macbook Air

ubuntu@rookceph-lab-juju:~$ echo "Verified from rookceph-lab-juju at $(date -u +%Y-%m-%dT%H:%M:%SZ)" | sudo tee /mnt/app-pv/from-juju-vm.txt
Verified from rookceph-lab-juju at 2026-12-16T09:07:46Z

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- ls -la /data
total 6
drwxr-xr-x    2 root     root             3 Dec 16 09:07 .
drwxr-xr-x    1 root     root          4096 Dec 16 08:04 ..
-rw-r--r--    1 root     root            23 Dec 16 08:12 app-time.txt
-rw-r--r--    1 root     root            56 Dec 16 09:07 from-juju-vm.txt
-rw-r--r--    1 root     root            50 Dec 16 08:04 hello-rookceph.txt

ubuntu@rookceph-lab-juju:~$ kubectl -n default exec deploy/app-cephfs-demo -- cat /data/from-juju-vm.txt
Verified from rookceph-lab-juju at 2026-12-16T09:07:46Z
```

### 4. 安全卸載、建立 `snap-stage4` 檢查點與重新掛載供現場查驗

```text
ubuntu@rookceph-lab-juju:~$ sudo umount /mnt/app-pv && mountpoint -q /mnt/app-pv && echo "Mounted" || echo "Unmounted cleanly"
Unmounted cleanly

ubuntu@rookceph-lab-juju:~$ kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
  cluster:
    id:     21ff1d6f-709f-466e-82d4-3e4460ebb5b8
    health: HEALTH_OK
            (muted: AUTH_INSECURE_CLIENT_KEY_TYPE AUTH_INSECURE_KEYS_ALLOWED AUTH_INSECURE_KEYS_CREATABLE AUTH_INSECURE_ROTATING_SERVICE_KEY_TYPE)
 
  services:
    mon: 3 daemons, quorum a,b,c (age 94m) [leader: a]
    mgr: a(active, since 102m), standbys: b
    mds: 1/1 daemons up, 1 hot standby
    osd: 6 osds: 6 up (since 95m), 6 in (since 96m)
 
  data:
    volumes: 1/1 healthy
    pools:   3 pools, 65 pgs
    objects: 40 objects, 1.1 MiB
    usage:   198 MiB used, 36 GiB / 36 GiB avail
    pgs:     65 active+clean
 
  io:
    client:   853 B/s rd, 1 op/s rd, 0 op/s wr

vincent@demo-ubuntu:~$ for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do echo "=== VM ${vm} ==="; lxc info "${vm}" | grep "snap-stage4"; done
=== VM rookceph-lab-juju ===
| snap-stage4 | 2026/12/16 17:08 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-1 ===
| snap-stage4 | 2026/12/16 17:08 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-2 ===
| snap-stage4 | 2026/12/16 17:08 CST |            | NO       |                  |
=== VM rookceph-lab-k8s-3 ===
| snap-stage4 | 2026/12/16 17:08 CST |            | NO       |                  |

vincent@demo-ubuntu:~$ for node in 1 2 3; do for slot in a b; do echo "=== OSD rookceph-lab-osd-${node}${slot} ==="; lxc storage volume info btrfs-pool "rookceph-lab-osd-${node}${slot}" | grep "snap-stage4"; done; done
=== OSD rookceph-lab-osd-1a ===
| snap-stage4 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-1b ===
| snap-stage4 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-2a ===
| snap-stage4 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-2b ===
| snap-stage4 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-3a ===
| snap-stage4 |             | 0001/01/01 08:06 LMT |
=== OSD rookceph-lab-osd-3b ===
| snap-stage4 |             | 0001/01/01 08:06 LMT |

ubuntu@rookceph-lab-juju:~$ sudo mount -t ceph "${CSI_USER}@${FSID}.myfs=${SUBVOL_PATH}" /mnt/app-pv -o "mon_addr=${MON_ADDRS},secretfile=/etc/ceph/csi-node.secret"
ubuntu@rookceph-lab-juju:~$ ls -la /mnt/app-pv
total 6
drwxr-xr-x 2 root root    3 Dec 16 09:07 .
drwxr-xr-x 3 root root 4096 Dec 16 09:05 ..
-rw-r--r-- 1 root root   23 Dec 16 08:12 app-time.txt
-rw-r--r-- 1 root root   56 Dec 16 09:07 from-juju-vm.txt
-rw-r--r-- 1 root root   50 Dec 16 08:04 hello-rookceph.txt

vincent@demo-ubuntu:~$ curl -sI http://10.28.93.233:8080
HTTP/1.0 200 OK
Server: BaseHTTP/0.6 Python/3.12.16
Date: Wed, 16 Dec 2026 09:08:44 GMT
Content-Type: text/html; charset=utf-8
```

---

完成以上項目後，即可銜接後續進階章節：**[階段 5：僅 Ceph 服務損毀之叢集快速重建（原 3 節點與 /var/lib/rook 存活）](05_ceph_cluster_recovery.md)**、**[階段 6：Commvault 企業級備份 POC 架構設計](06_commvault_poc_architecture.md)**，以及 **[階段 7：全節點 OS 重建之終極災難還原（K8s Node 全毀、僅 6 顆硬碟存活）](07_full_node_rebuild_dr.md)**。
