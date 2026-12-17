# 階段 1：LXD 虛擬機與 Canonical Kubernetes 1.35 叢集建置

> **驗證狀態與環境說明**：
> - 本指南已完成**實機端到端驗證（2026-12-16）**：於 Ubuntu LXD 宿主機（`btrfs-pool` `100.00GiB`）完成雙網路隔離（`lxdbr0` + `rookceph-lab-cn`）、4 台 VM 建置、Juju `3.6.31` Manual Cloud 部署 Canonical Kubernetes `v1.35.0`（`1.35/stable`），並建立 `snap-stage1` 快照。
> - **實機關鍵調整紀錄**：
>   1. 網路介面命名受限於 Linux Kernel `IFNAMSIZ`（上限 15 字元），原規劃名稱縮短為 `rookceph-lab-cn`（15 字元）。
>   2. 宿主機啟用 `ufw` 且載入 `br_netfilter`（`net.bridge.bridge-nf-call-iptables = 1`）時，必須預先放行 `lxdbr0` 與 `rookceph-lab-cn` 的 UFW 進站與轉發規則，否則 VM DHCP／對外連線會遭阻擋。
>   3. 將 `juju`、`kubectl`、`yq` 與 `helm` 集中安裝於主控台 VM `rookceph-lab-juju` 內（透過 `ubuntu` SSH 金鑰管理自身與 `k8s-1..3`），保持 LXD 宿主機環境純淨。
> - 專屬資源前綴：`rookceph-lab-`（依 [`AGENTS.md`](../AGENTS.md) 第 8 節規範，嚴禁異動非此前綴之既有容器、VM 或磁碟）。
> - 本階段完成後，已透過 `lxc snapshot` 建立 `snap-stage1` 乾淨檢查點，供後續階段直接銜接或快速回滾。

---

## 架構總覽與學習目標

本階段將在具備 `btrfs-pool` 儲存池的 LXD 宿主機上，建立專屬的 Ceph Data 橋接網路 `rookceph-lab-cn`（`10.99.0.0/24`）並搭配既有的 `lxdbr0` 公開網路（`10.28.93.0/24`），接著建置 1 台 Juju 主控台虛擬機（`2GiB` RAM）與 3 台雙網卡 Kubernetes 節點虛擬機（各 `3GiB` RAM），最後透過 Juju Manual Cloud（手動雲端管轄模式）將 Canonical Kubernetes `1.35/stable` 部署為高可用（HA）三節點叢集。

```mermaid
flowchart TB
    Host["LXD 宿主機 (Ubuntu + btrfs-pool)"]

    subgraph Nets["LXD 雙網路架構"]
        PubNet["lxdbr0 (Public Network: 10.28.93.0/24)"]
        DataNet["rookceph-lab-cn (Ceph Data: 10.99.0.0/24 / ipv4.nat=false)"]
    end

    subgraph Pool["LXD Storage Pool: btrfs-pool"]
        D0["Root Disk: 15GB"]
        D1["Root Disk: 30GB"]
        D2["Root Disk: 30GB"]
        D3["Root Disk: 30GB"]
    end

    subgraph VMs["LXD 虛擬機群 (前綴: rookceph-lab-)"]
        Juju["rookceph-lab-juju (2GiB RAM / 15GB / eth0)"]
        K1["rookceph-lab-k8s-1 (3GiB RAM / 30GB / eth0+eth1)"]
        K2["rookceph-lab-k8s-2 (3GiB RAM / 30GB / eth0+eth1)"]
        K3["rookceph-lab-k8s-3 (3GiB RAM / 30GB / eth0+eth1)"]
    end

    Host --> Pool & Nets
    D0 --- Juju
    D1 --- K1
    D2 --- K2
    D3 --- K3
    PubNet ---|"eth0 (enp5s0)"| Juju & K1 & K2 & K3
    DataNet ---|"eth1 (enp6s0)"| K1 & K2 & K3
    Juju -->|"Juju SSH / Agent (lxdbr0)"| K1
    Juju -->|"Juju SSH / Agent (lxdbr0)"| K2
    Juju -->|"Juju SSH / Agent (lxdbr0)"| K3
    Juju -.->|"kubectl / helm (kubeconfig)"| K1
```

### 拓撲架構圖（階段 1）

![階段 1 架構圖：LXD 基礎設施與 Canonical K8s 1.35 建置](assets/stage1_arch.svg)

### 建置流程圖（階段 1）

![階段 1 建置流程圖：從 LXD 儲存與雙網卡到 K8s v1.35.0 Ready](assets/stage1_flow_setup.svg)

### 學習目標
1. **確認與使用 `btrfs-pool` 與雙網路隔離**：驗證 LXD Btrfs 儲存池狀態，並獨立建置無 NAT 的 `rookceph-lab-cn`（`10.99.0.1/24`）承載未來 Ceph OSD 複寫流量，與既有 `lxdbr0`（`10.28.93.1/24`）公開網路分離。
2. **區分控制平面與資料節點配置**：理解為何 Canonical Kubernetes 建議部署於 LXD Virtual Machine（虛擬機）而非一般系統容器（System Container），並為 `rookceph-lab-k8s-1..3` 掛載第二張網卡（`eth1` / `enp6s0`）。
3. **透過 Juju 部署 Canonical Kubernetes 1.35**：學會使用 Manual Cloud 模式將既有 VM 納入 Juju 管轄，並以官方 `k8s` Charm（`--channel=1.35/stable`）建立三節點叢集。
4. **設定客戶端工具鏈**：透過 Juju Action 取得標準 `kubeconfig`，設定 `kubectl` 與 `helm` 完成叢集健康驗證。
5. **建立階段檢查點**：為 4 台虛擬機建立 `snap-stage1` 快照，作為階段 2 安裝 Rook-Ceph 前的乾淨基線。

---

## 核心概念白話說明

> **白話一句話（為什麼一定要用 LXD VM 而不是 Container 跑 K8s 與 Ceph？）**：
> 系統容器（LXD Container）與宿主機共用同一個 Linux Kernel（核心），在部署 Cilium CNI 網路外掛與後續 Ceph 核心模組（如 `rbd`、`ceph` 檔案系統掛載）時，容易受限於容器權限隔離或與宿主機衝突。改用 **LXD Virtual Machine（虛擬機）**，每台節點都擁有獨立的 Kernel 與真實虛擬化區塊裝置，才能穩定運行 K8s 網路元件與掛載獨立裸碟給 Rook-Ceph。

> **白話一句話（什麼是 Juju Manual Cloud 模式？）**：
> 正常情況下 Juju 會自己向雲端或 LXD 要機器，機器名稱與規格由 Juju 隨機決定；而 **Manual Cloud（手動納管模式）** 則是「我們先用 `lxc launch` 親手捏好固定名字、固定磁碟大小的 4 台 VM，再請 Juju 透過 SSH 走進去安裝 Agent 並接管它們」。這樣在階段 2 掛載 6 顆獨立裸碟時，才能精準對應每一台節點名稱。

> **白話一句話（為什麼要切出 `lxdbr0` 與 `rookceph-lab-cn` 雙網路？）**：
> 想像一間倉庫同時有「大門口（`lxdbr0` 公開網路，`10.28.93.0/24`）」讓客人與管理員進出（K8s API、Juju SSH、Pod/CephFS 客戶端讀寫），以及一條「內部專用貨運通道（`rookceph-lab-cn`，`10.99.0.0/24`）」專供倉庫內部把貨物搬成三份備份（OSD 資料複寫與故障修復）。把兩條路分開後，就算內部同步大量資料，也不會塞爆對外大門口，且 `rookceph-lab-cn` 設定為 `ipv4.nat=false`、`ipv6.address=none`，是一條純淨的節點間二層隔離內網。

---

## 1. 檢查 LXD 環境、`btrfs-pool` 儲存池與建立雙網路

在建立任何虛擬機之前，我們必須先確認宿主機上的 LXD 已正確初始化，且名為 `btrfs-pool` 的 Btrfs 儲存池處於可用狀態。

```bash
lxc storage list
```

若要確認 `btrfs-pool` 剩餘空間與驅動類型（`btrfs`），可進一步檢視詳細資訊，確保有足夠容量容納本實驗室所需空間（階段 1 需 `15GB + 3 × 30GB = 105GB` 虛擬配置空間；階段 2 另需 `36GB` 裸碟）。

```bash
lxc storage show btrfs-pool
```

> **提示**：Btrfs 具備 Thin Provisioning（精簡配置／寫入時複製）特性，實際佔用的宿主機實體空間取決於虛擬機內真實寫入的資料量，不會在一開始就將 `105GB` 全部佔滿。

接著確認既有的公開橋接網路 `lxdbr0`（網段應為 `10.28.93.1/24`），它將作為所有 VM 的第一張網卡（`eth0`）與未來 Ceph `public_network`（讓 Juju、K8s 與階段 4 的 `rookceph-lab-juju` 都能直接連線 Ceph Mon 與掛載 CephFS）。

```bash
lxc network show lxdbr0
```

現在獨立建立專屬的 Ceph Data Bridge 網路 `rookceph-lab-cn`（注意：Linux 核心網卡介面名稱 `IFNAMSIZ` 上限為 **15 字元**，`rookceph-lab-cn` 剛好為 15 字元，若使用過長名稱會導致 `lxc network create` 失敗）：指定 `ipv4.address=10.99.0.1/24`、關閉 NAT（`ipv4.nat=false`，此網路僅供節點間 OSD 複寫通訊，不需對外上網）並停用 IPv6（`ipv6.address=none`）。

```bash
lxc network create rookceph-lab-cn --type=bridge \
  ipv4.address=10.99.0.1/24 \
  ipv4.nat=false \
  ipv6.address=none
```

### 1.1 前置條件：`ufw` 防火牆與 `br_netfilter` 橋接流量放行

> **實機踩坑提醒**：當 LXD 宿主機啟用 `ufw` 防火牆，且核心載入 `br_netfilter` 模組（`net.bridge.bridge-nf-call-iptables = 1`）時，橋接網卡上的封包會經過 `iptables` `FORWARD` 鏈過濾。若未在 `ufw` 放行 LXD 橋接介面，VM 將無法透過 `lxdbr0` 或 `rookceph-lab-cn` 取得 DHCP IP 或對外連線。

先確認宿主機的 `br_netfilter` 與核心轉發參數狀態，以及 `ufw` 是否已放行 `lxdbr0` 與 `rookceph-lab-cn`：

```bash
lsmod | grep br_netfilter
sysctl net.bridge.bridge-nf-call-iptables net.ipv4.ip_forward
sudo ufw status verbose
```

若宿主機有開啟 `ufw`，請確認已放行 `lxdbr0` 與 `rookceph-lab-cn` 的介面進站與路由轉發（`allow in on` 與 `route allow in/out on`）：

```bash
sudo ufw allow in on lxdbr0
sudo ufw route allow in on lxdbr0
sudo ufw route allow out on lxdbr0
sudo ufw allow in on rookceph-lab-cn
sudo ufw route allow in on rookceph-lab-cn
sudo ufw route allow out on rookceph-lab-cn
```

驗證 `lxdbr0` 與 `rookceph-lab-cn` 皆已處於 `CREATED` 狀態且網段設定正確。

```bash
lxc network list
lxc network show rookceph-lab-cn
```

---

## 2. 準備 SSH 金鑰與 Cloud-Init 設定檔

為了讓 Juju 能夠透過 SSH 自動登入並納管我們預先建立好的 VM，先在宿主機確認本機是否有 SSH 公鑰（若無則產生一組專用金鑰）。

```bash
ls -la ~/.ssh/id_ed25519.pub || ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519
```

接著讀取 SSH 公鑰內容並建立一份最小化的 Cloud-Init User-Data（使用者資料）設定檔，放在 `/tmp/rookceph-lab-cloudinit.yaml`。這份設定會將我們的公鑰寫入 `ubuntu` 帳號，並確保擁有免密碼 `sudo` 權限（這是 Juju Manual Provisioning 的官方必要條件）。

```bash
PUB_KEY=$(cat ~/.ssh/id_ed25519.pub)
cat <<EOF > /tmp/rookceph-lab-cloudinit.yaml
#cloud-config
users:
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - ${PUB_KEY}
package_update: true
packages:
  - openssh-server
  - open-iscsi
EOF
```

> **為什麼順手裝 `open-iscsi` 與開啟 SSH？**：`openssh-server` 是 Juju 連線的必備條件；而保持基礎套件更新與預裝常用儲存輔助工具可確保後續各節點啟動順利。

---

## 3. 建立 `rookceph-lab-juju` 與 3 台雙網卡 K8s 虛擬機

以下我們依據輕量化實驗室規格建立 4 台 Ubuntu 24.04 LTS（`ubuntu:24.04`）虛擬機，所有磁碟皆顯式指定 `-s btrfs-pool`：
- `rookceph-lab-juju`：`2 vCPU`、`2GiB RAM`、`15GiB` Root Disk，單網卡接 `lxdbr0`（僅負責運行 Juju Controller 與階段 4 客端操作）。
- `rookceph-lab-k8s-1..3`：各 `4 vCPU`、`3GiB RAM`、`30GiB` Root Disk，雙網卡分別接 `lxdbr0`（`eth0` / `enp5s0`）與 `rookceph-lab-cn`（`eth1` / `enp6s0`），負責運行 Canonical K8s 與後續 Rook-Ceph OSD / Mon / Mgr / MDS。

先建立並啟動 Juju 主控台虛擬機 `rookceph-lab-juju`（僅連接預設 `lxdbr0`）。

```bash
lxc launch ubuntu:24.04 rookceph-lab-juju --vm \
  -s btrfs-pool \
  --network lxdbr0 \
  -c limits.cpu=2 \
  -c limits.memory=2GiB \
  -c user.user-data="$(cat /tmp/rookceph-lab-cloudinit.yaml)" \
  -d root,size=15GiB
```

接著使用迴圈建立 3 台 Kubernetes 節點虛擬機（`rookceph-lab-k8s-1` ~ `rookceph-lab-k8s-3`），每台配置 `3GiB RAM` 與 `30GiB` Root Disk，並透過 `lxc network attach` 掛載第二張網卡 `eth1` 至 `rookceph-lab-cn`（亦可改用 `lxc init` 搭配 `--network lxdbr0 --network rookceph-lab-cn` 後再 `lxc start`；此處採用先建立再顯式附加 `eth1` 的方式確保網卡順序固定為 `eth0`=`lxdbr0`、`eth1`=`rookceph-lab-cn`）。

```bash
for i in 1 2 3; do
  lxc launch ubuntu:24.04 "rookceph-lab-k8s-${i}" --vm \
    -s btrfs-pool \
    --network lxdbr0 \
    -c limits.cpu=4 \
    -c limits.memory=3GiB \
    -c user.user-data="$(cat /tmp/rookceph-lab-cloudinit.yaml)" \
    -d root,size=30GiB
  lxc network attach rookceph-lab-cn "rookceph-lab-k8s-${i}" eth1
done
```

> **資源配置提醒**：本配置合計僅使用 `2GiB + 3 × 3GiB = 11GiB` RAM，適合筆記型電腦或單機測試環境；因每台 K8s VM 分配 `3GiB` 記憶體，請避免同時於叢集內啟動過多額外無關服務。若宿主機記憶體充裕，可視需要將 `rookceph-lab-k8s-1..3` 上調至 `4GiB`–`6GiB`。

等待約 30–60 秒讓 VM 開機並由 Cloud-Init 完成初始化後，先等待每台主機的 `cloud-init` 執行完成，確保 SSH 服務與 `ubuntu` 公鑰皆已就緒。

```bash
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== Waiting for ${vm} ==="
  lxc exec "${vm}" -- cloud-init status --wait
done
```

由於 Ubuntu 24.04 LXD VM 映像檔的預設 Netplan（`50-cloud-init.yaml`）僅會自動啟用第一張網卡（`enp5s0`），第二張網卡（`eth1`，在 KVM 虛擬機內對應介面名稱通常為 `enp6s0`）需要顯式啟用 DHCPv4，並加上 `use-routes: false` 與 `use-dns: false`，避免 `rookceph-lab-cn` 的 DHCP 回應覆蓋 `lxdbr0` 的預設路由或 DNS。先確認 3 台 K8s VM 內的網卡名稱：

```bash
for i in 1 2 3; do
  echo "=== rookceph-lab-k8s-${i} links ==="
  lxc exec "rookceph-lab-k8s-${i}" -- ip -br link
done
```

確認第二張網卡名稱為 `enp6s0` 後，為 3 台 K8s VM 寫入 `/etc/netplan/60-ceph-data.yaml` 並套用設定，使其自動取得 `10.99.0.0/24` 網段 IP：

```bash
for i in 1 2 3; do
  lxc exec "rookceph-lab-k8s-${i}" -- bash -c 'cat <<EOF > /etc/netplan/60-ceph-data.yaml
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
netplan apply'
done
```

檢視 4 台 VM 的雙網卡 IPv4 位址與狀態，確認 `rookceph-lab-juju` 具備 1 個 `10.28.93.x` 位址，而 `rookceph-lab-k8s-1..3` 皆同時擁有 `10.28.93.x`（Public）與 `10.99.0.x`（Ceph Data）兩組 IPv4 位址。

```bash
lxc list rookceph-lab-
```

接著從各 K8s VM 內部確認雙網卡介面對應與 `10.99.0.0/24` 隔離性（也可透過 `ip route` 確認預設路由 `default via 10.28.93.1` 仍保留在 `enp5s0` 上；若剛調整完 UFW 規則或執行 `netplan apply` 後 `enp5s0` 暫時未重抓 DHCP，可執行 `networkctl reconfigure enp5s0 enp6s0` 觸發重整）：

```bash
for i in 1 2 3; do
  echo "=== rookceph-lab-k8s-${i} addr & route ==="
  lxc exec "rookceph-lab-k8s-${i}" -- bash -c "networkctl reconfigure enp5s0 enp6s0; sleep 2; ip -br addr; ip route"
done
```

驗證第二張網卡 `enp6s0`（`10.99.0.x`）的**內網互通性**（以 Ceph OSD 常用的 TCP `6800` 埠實測 `k8s-1` ↔ `k8s-2`）與**對外隔離性**（指定 `-I enp6s0` ping `8.8.8.8` 必須 100% 封包遺失，確認無 NAT 外洩）：

```bash
# 於 k8s-1 確認 enp6s0 無法對外上網（預期 100% packet loss）
lxc exec rookceph-lab-k8s-1 -- ping -I enp6s0 -c 2 -W 2 8.8.8.8

# 確認 enp5s0 可正常對外連線
lxc exec rookceph-lab-k8s-1 -- ping -c 2 -W 3 8.8.8.8
```

將 4 台 VM 位於 `lxdbr0` 公開網路（`10.28.93.0/24`）的 IPv4 位址匯出為環境變數，供後續 Juju 納管與 SSH 連線使用（刻意以 `grep -oE '10\.28\.93\.[0-9]+'` 精準篩選公開網段，避免誤抓 `10.99.0.x`）。

```bash
JUJU_IP=$(lxc list rookceph-lab-juju -c 4 --format csv | grep -oE '10\.28\.93\.[0-9]+' | head -n1)
K8S1_IP=$(lxc list rookceph-lab-k8s-1 -c 4 --format csv | grep -oE '10\.28\.93\.[0-9]+' | head -n1)
K8S2_IP=$(lxc list rookceph-lab-k8s-2 -c 4 --format csv | grep -oE '10\.28\.93\.[0-9]+' | head -n1)
K8S3_IP=$(lxc list rookceph-lab-k8s-3 -c 4 --format csv | grep -oE '10\.28\.93\.[0-9]+' | head -n1)

echo "JUJU=${JUJU_IP} | K8S1=${K8S1_IP} | K8S2=${K8S2_IP} | K8S3=${K8S3_IP}"
```

在第一次使用 Juju SSH 前，若將 Juju Client 安裝於 `rookceph-lab-juju` 內執行（推薦做法，可避免污染宿主機），請登入 `rookceph-lab-juju` 的 `ubuntu` 帳號，確認其 `~/.ssh/id_ed25519.pub` 已派發至 4 台 VM 的 `~/.ssh/authorized_keys`，並預先透過 SSH 連線這 4 台 VM（順便寫入 `~/.ssh/known_hosts` 與驗證免密碼 `sudo`）：

```bash
# 於 rookceph-lab-juju 內以 ubuntu 身分執行
for ip in "${JUJU_IP}" "${K8S1_IP}" "${K8S2_IP}" "${K8S3_IP}"; do
  ssh -o StrictHostKeyChecking=accept-new ubuntu@"${ip}" "hostname && sudo -n whoami"
done
```

---

## 4. 安裝 Juju CLI 並初始化 Controller 與機器納管

> **實機調整說明**：實機驗證時，我們直接在主控台 VM `rookceph-lab-juju` 內以 `ubuntu` 身分安裝 `juju`、`kubectl`、`yq` 與 `helm`，再透過 `juju bootstrap "manual/ubuntu@${JUJU_IP}" rookceph-ctrl` 將自身納管為 Juju Controller，保持 LXD 宿主機完全乾淨。以下第 4～6 節指令皆於 `rookceph-lab-juju`（`lxc exec rookceph-lab-juju -- su - ubuntu`）內執行。

在 `rookceph-lab-juju` 安裝 Juju 3.6 Client：

```bash
sudo snap install juju --channel=3.6/stable
```

使用 Manual Cloud 語法，將 `rookceph-lab-juju` 引導為 Juju Controller（命名為 `rookceph-ctrl`）。這會在 `rookceph-lab-juju` 內建立控制器服務與基礎資料庫（註：Snap 版 Juju 執行 SSH 時若出現 `update_known_hosts: ... Permission denied` 警告屬 Snap 沙箱限制，只要先前已測試過 SSH 連線且公鑰正確，不影響 `bootstrap` 與 `add-machine` 成功）。

```bash
juju bootstrap "manual/ubuntu@${JUJU_IP}" rookceph-ctrl
```

建立一個專屬的 Juju Model（模型）來承載我們的 Kubernetes 叢集，命名為 `k8s-lab`。

```bash
juju add-model k8s-lab
```

接著將 `rookceph-lab-k8s-1`、`rookceph-lab-k8s-2`、`rookceph-lab-k8s-3` 依序納管至 `k8s-lab` 模型中；Juju 會自動依序賦予它們 Machine ID `0`、`1`、`2`。

```bash
juju add-machine "ssh:ubuntu@${K8S1_IP}"
juju add-machine "ssh:ubuntu@${K8S2_IP}"
juju add-machine "ssh:ubuntu@${K8S3_IP}"
```

查看機器納管狀態，等待 Machine `0`、`1`、`2` 的狀態皆變為 `started`。

```bash
juju machines
```

---

## 5. 透過 Juju 部署 3 節點 Canonical Kubernetes (`1.35/stable`)

依照 Canonical Kubernetes Charm 官方文件規範，使用 `juju deploy k8s --channel=1.35/stable --base="ubuntu@24.04"` 部署控制平面，並透過 `--to 0` 精準指派到 `rookceph-lab-k8s-1`（Machine `0`）。

```bash
juju deploy k8s \
  --channel=1.35/stable \
  --base="ubuntu@24.04" \
  --to 0
```

> **為什麼分開指派 `--to 0`、再擴展 `--to 1` 與 `--to 2`？**：在 Manual Cloud 模型中，顯式指定 Machine ID（`0`、`1`、`2`）能確保 Juju 不會嘗試重新建立新機器，而是穩妥地把 3 個 `k8s` Unit 部署到我們預先準備的 3 台 `30GB` VM 上，形成 3 節點高可用控制平面＋工作負載叢集（Control-Plane + Worker 角色合一）。

接著加入第 2 與第 3 個 `k8s` Unit 至 Machine `1`（`rookceph-lab-k8s-2`）與 Machine `2`（`rookceph-lab-k8s-3`）。

```bash
juju add-unit k8s --to 1
juju add-unit k8s --to 2
```

即時監控 Juju 部署進度，直到 `k8s/0`、`k8s/1`、`k8s/2` 的 Workload 狀態都顯示為 `active`（就緒）、Message 顯示 `Ready`（通常需要 5–10 分鐘，期間會自動安裝 `k8s` Snap、組建 Dqlite/etcd 與 Cilium CNI）。

```bash
juju status --watch 5s
```

---

## 6. 設定 `kubectl` 與 `helm` 並驗證叢集狀態

### 6.1 安裝客戶端工具（`kubectl`、`yq`、`helm`）

依照 Canonical Kubernetes 官方文件建議，在 `rookceph-lab-juju` 安裝 `kubectl`（透過 Snap）與用來擷取 YAML 欄位的 `yq`。

```bash
sudo snap install kubectl --classic
sudo snap install yq
```

Canonical Kubernetes 支援任何標準 Helm CLI（其與 `kubectl` 共用同一份 `kubeconfig`）。依照 Helm 官方指引安裝最新穩定版 Helm CLI：

```bash
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
```

### 6.2 擷取 `kubeconfig` 並驗證 K8s 叢集

透過 Canonical Kubernetes Charm 內建的 `get-kubeconfig` Action，從 Leader Unit 匯出叢集連線憑證並寫入專屬設定檔（避免覆蓋您既有環境的 `~/.kube/config`）。

```bash
mkdir -p ~/.kube
juju run k8s/leader get-kubeconfig | yq .kubeconfig > ~/.kube/rookceph-lab.yaml
chmod 600 ~/.kube/rookceph-lab.yaml
```

將目前終端機階段的 `KUBECONFIG` 環境變數指向剛產生的設定檔（建議在後續階段操作時皆保持匯出此變數）。

```bash
export KUBECONFIG="${HOME}/.kube/rookceph-lab.yaml"
```

檢查 3 個 Kubernetes 節點是否皆為 `Ready` 狀態，並確認節點名稱與 IP 對應正確。

```bash
kubectl get nodes -o wide
```

同時確認所有系統核心元件（包含 `kube-system` 內的 Cilium CNI、CoreDNS 等）與 Helm 版本皆正常運作。

```bash
kubectl get pods -A
helm version
```

---

## 7. 建立階段 1 乾淨檢查點（`snap-stage1`）

當 `kubectl get nodes` 確認 3 台節點皆為 `Ready`、`kubectl get pods -A` 內所有核心 Pod 皆為 `Running` 或 `Completed` 後，我們為 4 台虛擬機建立名為 `snap-stage1` 的 LXD 快照。

> **白話一句話（為什麼每個階段都要做 Snapshot？）**：
> 在 Btrfs 檔案系統上建立 LXD Snapshot 幾乎是瞬間完成且初期幾乎不佔額外空間。一旦階段 2 部署 Rook-Ceph 實驗失敗，只要執行 `lxc restore` 就能在幾秒內回到「剛裝好乾淨 Canonical K8s 1.35」的起點，不必重新跑一次 10 分鐘的 Juju 部署。

先確認叢集已處於穩態後，依序為 4 台 VM 建立 `snap-stage1` 快照（為確保資料一致性，亦可先暫停或直接對線上 VM 建立無狀態磁碟快照；此處採用標準無狀態快照 `lxc snapshot`）。

```bash
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  lxc snapshot "${vm}" snap-stage1
done
```

驗證 4 台虛擬機的 `snap-stage1` 快照皆已成功建立。

```bash
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== ${vm} ==="
  lxc info "${vm}" | grep -A 5 "Snapshots:"
done
```

---

## 階段 1 驗收清單（Checklist）

- [x] `lxc storage list` 確認 `btrfs-pool` 存在且為 `btrfs` 驅動。
- [x] `lxc network list` 確認 `lxdbr0`（`10.28.93.1/24`）與 `rookceph-lab-cn`（`10.99.0.1/24`、`ipv4.nat=false`、`ipv6.address=none`）皆已就緒，且已放行 `ufw` + `br_netfilter` 橋接流量。
- [x] `rookceph-lab-juju`（`2GiB` RAM / `15GiB` Disk / 單網卡 `lxdbr0`）與 `rookceph-lab-k8s-1..3`（各 `3GiB` RAM / `30GiB` Disk / 雙網卡 `eth0`=`lxdbr0` + `eth1`=`rookceph-lab-cn`）皆已啟動、取得對應網段 IPv4，且驗證 `enp6s0` 可通 TCP `6800` 並隔離外部連線。
- [x] `juju status` 顯示 `k8s`（`1.35/stable`）3 個 Unit 皆為 `active` / `idle` / `Ready`。
- [x] `kubectl get nodes -o wide` 顯示 3 個節點皆為 `Ready`（`v1.35.0`），且 `helm version` 與 `kube-system` Pods 正常運行。
- [x] 4 台 VM 皆已建立 `snap-stage1` 快照。

---

## 宿主機人工驗證指令（於 demo-ubuntu 執行）

以下指令可直接於 LXD 宿主機（`vincent@demo-ubuntu`）複製執行，快速人工覆核階段 1 的 VM、網路、儲存池、Juju、Kubernetes 與雙網卡隔離狀態：

```bash
# 1. 檢視實驗室 4 台 VM 狀態、IP 與快照數量
lxc list rookceph-lab- -c ns4tS

# 2. 檢查 lxdbr0 與 rookceph-lab-cn 雙網路狀態
lxc network list | grep -E "NAME|lxdbr0|rookceph-lab-"

# 3. 檢查 btrfs-pool 儲存池容量與掛載實例
lxc storage info btrfs-pool

# 4. 檢查 4 台 VM 是否皆已建立 snap-stage1 快照
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== ${vm} ==="
  lxc info "${vm}" | grep -A 5 "Snapshots:"
done

# 5. 於 rookceph-lab-juju 查詢 Juju 叢集狀態
lxc exec rookceph-lab-juju -- su - ubuntu -c "juju status"

# 6. 透過 KUBECONFIG 查詢 Canonical Kubernetes 節點與系統 Pods
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl get nodes -o wide"
lxc exec rookceph-lab-juju -- su - ubuntu -c "KUBECONFIG=/home/ubuntu/.kube/rookceph-lab.yaml kubectl get pods -A"

# 7. 驗證 3 台 K8s VM 雙網卡 IP 與 enp6s0（rookceph-lab-cn）對外隔離（ping 應失敗）
for node in 1 2 3; do
  echo "=== rookceph-lab-k8s-${node} IP & enp6s0 isolation ==="
  lxc exec "rookceph-lab-k8s-${node}" -- ip -br addr show
  lxc exec "rookceph-lab-k8s-${node}" -- ping -c 2 -W 2 -I enp6s0 8.8.8.8 || echo "enp6s0 isolation OK (no outbound)"
done

# 8. 檢查 4 台 VM 根目錄磁碟使用量
for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
  echo "=== ${vm} df -h / ==="
  lxc exec "${vm}" -- df -h /
done
```

---

## 實機驗證日誌（Stage 1）

以下為 `2026-12-16` 於測試機實際執行之未經修改終端輸出日誌（已依隔離規範僅保留 `rookceph-lab-`、`lxdbr0`、`rookceph-lab-cn` 與 `btrfs-pool` 項目，排除宿主機既有非實驗室 VM 與其他儲存池）。

### 1. LXD 網路與雙網卡隔離實測

```text
vincent@demo-ubuntu:~$ lxc network show rookceph-lab-cn
name: rookceph-lab-cn
description: ""
type: bridge
managed: true
status: Created
config:
  ipv4.address: 10.99.0.1/24
  ipv4.nat: "false"
  ipv6.address: none
used_by:
- /1.0/instances/rookceph-lab-k8s-1
- /1.0/instances/rookceph-lab-k8s-2
- /1.0/instances/rookceph-lab-k8s-3
locations:
- none
project: default
```

```text
vincent@demo-ubuntu:~$ lsmod | grep br_netfilter
br_netfilter           32768  0
bridge                430080  1 br_netfilter

vincent@demo-ubuntu:~$ sysctl net.bridge.bridge-nf-call-iptables net.ipv4.ip_forward
net.bridge.bridge-nf-call-iptables = 1
net.ipv4.ip_forward = 1
```

```text
=== k8s-1 ~ k8s-3 networkctl reconfigure & ip route ===
=== rookceph-lab-k8s-1 ===
lo               UNKNOWN        127.0.0.1/8 ::1/128 
enp5s0           UP             10.28.93.114/24 metric 100 fd42:e001:314f:f19d:216:3eff:fe06:2042/64 fe80::216:3eff:fe06:2042/64 
enp6s0           UP             10.99.0.148/24 metric 100 fe80::216:3eff:fe7f:7bec/64 
default via 10.28.93.1 dev enp5s0 proto dhcp src 10.28.93.114 metric 100 
10.28.93.0/24 dev enp5s0 proto kernel scope link src 10.28.93.114 metric 100 
10.28.93.1 dev enp5s0 proto dhcp scope link src 10.28.93.114 metric 100 
10.99.0.0/24 dev enp6s0 proto kernel scope link src 10.99.0.148 metric 100 

=== rookceph-lab-k8s-2 ===
lo               UNKNOWN        127.0.0.1/8 ::1/128 
enp5s0           UP             10.28.93.168/24 metric 100 fd42:e001:314f:f19d:216:3eff:fe58:49dc/64 fe80::216:3eff:fe58:49dc/64 
enp6s0           UP             10.99.0.13/24 metric 100 fe80::216:3eff:fe6e:e51f/64 
default via 10.28.93.1 dev enp5s0 proto dhcp src 10.28.93.168 metric 100 
10.28.93.0/24 dev enp5s0 proto kernel scope link src 10.28.93.168 metric 100 
10.28.93.1 dev enp5s0 proto dhcp scope link src 10.28.93.168 metric 100 
10.99.0.0/24 dev enp6s0 proto kernel scope link src 10.99.0.13 metric 100 

=== rookceph-lab-k8s-3 ===
lo               UNKNOWN        127.0.0.1/8 ::1/128 
enp5s0           UP             10.28.93.135/24 metric 100 fd42:e001:314f:f19d:216:3eff:fef3:2a37/64 fe80::216:3eff:fef3:2a37/64 
enp6s0           UP             10.99.0.38/24 metric 100 fe80::216:3eff:fe14:d45a/64 
default via 10.28.93.1 dev enp5s0 proto dhcp src 10.28.93.135 metric 100 
10.28.93.0/24 dev enp5s0 proto kernel scope link src 10.28.93.135 metric 100 
10.28.93.1 dev enp5s0 proto dhcp scope link src 10.28.93.135 metric 100 
10.99.0.0/24 dev enp6s0 proto kernel scope link src 10.99.0.38 metric 100 
```

```text
=== Test TCP 6800 k8s-1 <-> k8s-2 on 10.99.0.x ===
k8s-1 -> k8s-2 10.99.0.13:6800 => CEPH_DATA_OK

=== Test enp6s0 isolation (ping -I enp6s0 8.8.8.8 must fail) ===
PING 8.8.8.8 (8.8.8.8) from 10.99.0.148 enp6s0: 56(84) bytes of data.

--- 8.8.8.8 ping statistics ---
2 packets transmitted, 0 received, 100% packet loss, time 1022ms

=== Test enp5s0 outbound (ping -c 2 8.8.8.8 must succeed) ===
PING 8.8.8.8 (8.8.8.8) 56(84) bytes of data.
64 bytes from 8.8.8.8: icmp_seq=1 ttl=114 time=5.19 ms
64 bytes from 8.8.8.8: icmp_seq=2 ttl=114 time=4.80 ms

--- 8.8.8.8 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1001ms
rtt min/avg/max/mdev = 4.802/4.997/5.193/0.195 ms
```

### 2. Juju Manual Cloud 與 Canonical K8s 1.35 部署實測

```text
juju (3.6/stable) 3.6.31 from Canonical** installed
kubectl 1.35.11 from Canonical** installed
yq v4.49.2 from Mike Farah (mikefarah) installed
helm installed into /usr/local/bin/helm
Client Version: v1.35.11
version.BuildInfo{Version:"v3.22.2", GitCommit:"408a02119ceab973b89c93f17bd2b00400dc9ae5", GitTreeState:"clean", GoVersion:"go1.26.11"}
```

```text
ubuntu@rookceph-lab-juju:~$ juju status
Model    Controller     Cloud/Region  Version  SLA          Timestamp
k8s-lab  rookceph-ctrl  manual        3.6.31   unsupported  06:56:33Z

App  Version  Status  Scale  Charm  Channel       Rev  Exposed  Message
k8s  1.35.0   active      3  k8s    1.35/stable  1846  no       Ready

Unit    Workload  Agent  Machine  Public address  Ports     Message
k8s/0*  active    idle   0        10.28.93.114    6443/tcp  Ready
k8s/1   active    idle   1        10.28.93.168    6443/tcp  Ready
k8s/2   active    idle   2        10.28.93.135    6443/tcp  Ready

Machine  State    Address       Inst id              Base          AZ  Message
0        started  10.28.93.114  manual:10.28.93.114  ubuntu@24.04      Manually provisioned machine
1        started  10.28.93.168  manual:10.28.93.168  ubuntu@24.04      Manually provisioned machine
2        started  10.28.93.135  manual:10.28.93.135  ubuntu@24.04      Manually provisioned machine
```

```text
ubuntu@rookceph-lab-juju:~$ kubectl get nodes -o wide
NAME                 STATUS   ROLES                  AGE     VERSION   INTERNAL-IP    EXTERNAL-IP   OS-IMAGE             KERNEL-VERSION      CONTAINER-RUNTIME
rookceph-lab-k8s-1   Ready    control-plane,worker   6m17s   v1.35.0   10.28.93.114   <none>        Ubuntu 24.04.5 LTS   6.8.0-155-generic   containerd://2.1.5
rookceph-lab-k8s-2   Ready    control-plane,worker   5m18s   v1.35.0   10.28.93.168   <none>        Ubuntu 24.04.5 LTS   6.8.0-155-generic   containerd://2.1.5
rookceph-lab-k8s-3   Ready    control-plane,worker   4m59s   v1.35.0   10.28.93.135   <none>        Ubuntu 24.04.5 LTS   6.8.0-155-generic   containerd://2.1.5

ubuntu@rookceph-lab-juju:~$ kubectl get pods -A
NAMESPACE     NAME                                  READY   STATUS    RESTARTS       AGE
kube-system   cilium-78wck                          1/1     Running   0              3m51s
kube-system   cilium-f4f4z                          1/1     Running   0              3m51s
kube-system   cilium-operator-56b568b67b-9zcr8      1/1     Running   2 (2m3s ago)   3m51s
kube-system   cilium-qc5gh                          1/1     Running   0              2m57s
kube-system   ck-storage-rawfile-csi-controller-0   2/2     Running   0              6m11s
kube-system   ck-storage-rawfile-csi-node-b6hm8     4/4     Running   0              3m52s
kube-system   ck-storage-rawfile-csi-node-nm7tk     4/4     Running   0              6m11s
kube-system   ck-storage-rawfile-csi-node-z6l95     4/4     Running   0              3m51s
kube-system   coredns-58b4566b68-h68cm              1/1     Running   0              2m38s
kube-system   coredns-58b4566b68-w9chm              1/1     Running   0              2m38s
kube-system   metrics-server-575579b55b-gktbv       1/1     Running   0              6m11s
```

### 3. 磁碟空間、`btrfs-pool` 與 `snap-stage1` 快照檢查點

```text
--- rookceph-lab-juju df -h / ---
Filesystem      Size  Used Avail Use% Mounted on
/dev/sda1        14G  3.1G   11G  23% /
--- rookceph-lab-k8s-1 df -h / ---
Filesystem      Size  Used Avail Use% Mounted on
/dev/sda1        29G  5.2G   23G  19% /
--- rookceph-lab-k8s-2 df -h / ---
Filesystem      Size  Used Avail Use% Mounted on
/dev/sda1        29G  5.2G   23G  19% /
--- rookceph-lab-k8s-3 df -h / ---
Filesystem      Size  Used Avail Use% Mounted on
/dev/sda1        29G  5.2G   23G  19% /

vincent@demo-ubuntu:~$ lxc storage info btrfs-pool
info:
  description: ""
  driver: btrfs
  name: btrfs-pool
  space used: 31.70GiB
  total space: 100.00GiB
used by:
  instances:
  - rookceph-lab-juju
  - rookceph-lab-k8s-1
  - rookceph-lab-k8s-2
  - rookceph-lab-k8s-3
```

```text
vincent@demo-ubuntu:~$ lxc list rookceph-lab- -c ns4tS
+--------------------+---------+--------------------------+-----------------+-----------+
|        NAME        |  STATE  |           IPV4           |      TYPE       | SNAPSHOTS |
+--------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-juju  | RUNNING | 10.28.93.233 (enp5s0)    | VIRTUAL-MACHINE | 1         |
+--------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-k8s-1 | RUNNING | 10.99.0.148 (enp6s0)     | VIRTUAL-MACHINE | 1         |
|                    |         | 10.28.93.114 (enp5s0)    |                 |           |
|                    |         | 10.1.2.27 (cilium_host)  |                 |           |
+--------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-k8s-2 | RUNNING | 10.99.0.13 (enp6s0)      | VIRTUAL-MACHINE | 1         |
|                    |         | 10.28.93.168 (enp5s0)    |                 |           |
|                    |         | 10.1.1.192 (cilium_host) |                 |           |
+--------------------+---------+--------------------------+-----------------+-----------+
| rookceph-lab-k8s-3 | RUNNING | 10.99.0.38 (enp6s0)      | VIRTUAL-MACHINE | 1         |
|                    |         | 10.28.93.135 (enp5s0)    |                 |           |
|                    |         | 10.1.0.31 (cilium_host)  |                 |           |
+--------------------+---------+--------------------------+-----------------+-----------+

--- rookceph-lab-juju ---
Snapshots:
+-------------+----------------------+------------+----------+------------------+
|    NAME     |       TAKEN AT       | EXPIRES AT | STATEFUL | VOLUME SNAPSHOTS |
+-------------+----------------------+------------+----------+------------------+
| snap-stage1 | 2026/12/16 14:57 CST |            | NO       |                  |
+-------------+----------------------+------------+----------+------------------+
--- rookceph-lab-k8s-1 ---
Snapshots:
+-------------+----------------------+------------+----------+------------------+
|    NAME     |       TAKEN AT       | EXPIRES AT | STATEFUL | VOLUME SNAPSHOTS |
+-------------+----------------------+------------+----------+------------------+
| snap-stage1 | 2026/12/16 14:57 CST |            | NO       |                  |
+-------------+----------------------+------------+----------+------------------+
--- rookceph-lab-k8s-2 ---
Snapshots:
+-------------+----------------------+------------+----------+------------------+
|    NAME     |       TAKEN AT       | EXPIRES AT | STATEFUL | VOLUME SNAPSHOTS |
+-------------+----------------------+------------+----------+------------------+
| snap-stage1 | 2026/12/16 14:57 CST |            | NO       |                  |
+-------------+----------------------+------------+----------+------------------+
--- rookceph-lab-k8s-3 ---
Snapshots:
+-------------+----------------------+------------+----------+------------------+
|    NAME     |       TAKEN AT       | EXPIRES AT | STATEFUL | VOLUME SNAPSHOTS |
+-------------+----------------------+------------+----------+------------------+
| snap-stage1 | 2026/12/16 14:57 CST |            | NO       |                  |
+-------------+----------------------+------------+----------+------------------+
```

---

完成以上項目後，即可前往 **[階段 2：Rook-Ceph 分步部署與核心元件解析](02_rook_ceph_deployment.md)**。
