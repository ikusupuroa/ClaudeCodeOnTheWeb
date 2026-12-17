# 07｜組合 A：OpenBao PKI／ACME 自動憑證輪替 ＋ Nginx TLS 1.3 混合抗量子傳輸防護

> **適用環境**：Ubuntu Desktop（宿主機）＋ LXD（2 台 `ubuntu:26.04` 隔離容器：`pqc-bao-2604` 與 `pqc-web-2604`）  
> **使用軟體來源**：`openbao` Snap `2/stable`（Canonical 發布，上游與 Snap 皆標示 `MPL-2.0`；對照 `vault` Snap `BUSL-1.1`）、`certbot` / `python3-certbot-nginx` / `ansible`（`Universe`）、`nginx` / `openssl`（`Main`）  
> **關聯總指南**：[`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md)｜關聯指南：[`03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md`](03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md)、[`06_PKCS11_HSM_PRIVATE_KEY_PROTECTION.md`](06_PKCS11_HSM_PRIVATE_KEY_PROTECTION.md)

這份實戰指南會帶你在兩座乾淨的 **Ubuntu 26.04 LTS（Resolute Raccoon）** 容器之間，建置企業PQC導入策略中的**組合 A（自動化憑證輪替 ＋ 混合抗量子傳輸防護）**：由 **`pqc-bao-2604`** 運行 Canonical 發布的 **`openbao` Snap（`2/stable`）**，建立雙層企業私有 PKI 並開啟支援 **EAB（External Account Binding，外部帳號綁定）** 的 **ACME（Automatic Certificate Management Environment，RFC 8555）** 服務；再由 **`pqc-web-2604`** 透過 **`certbot` 4.0** 自動領取 24 小時短效期 ECDSA P-256 憑證，結合 **Nginx `1.28.3`** 的 TLS 1.3 **`X25519MLKEM768`** 混合金鑰交換，完成「零人工干預換證、不中斷抗量子防側錄」的端到端閉環驗證，並進一步說明透過 **`ansible`** 擴展至多節點機群與對接指南 `06` HSM 的架構邊界。

---

## 架構總覽與學習目標

本篇在宿主機的 LXD `lxdbr0` 虛擬橋接網路上分別部署 **`pqc-bao-2604`（私有 PKI 與 ACME 簽發中心）** 與 **`pqc-web-2604`（Web 應用邊界與 ACME 用戶端）**，透過內網名稱解析互通 `:8200`（ACME HTTPS API）與 `:80`（`http-01` 網域驗證），並在最後銜接 `ansible` 多節點派送架構：

```mermaid
flowchart LR
    Host["Ubuntu Desktop 宿主機 (lxc CLI / Ansible 控制端)"]
    Bridge["lxdbr0 虛擬橋接網路 (/etc/hosts 互通)"]

    subgraph BAO["pqc-bao-2604 (Ubuntu 26.04 — 私有 PKI / ACME 中心)"]
        OPENBAO["openbao Snap 2/stable (HTTPS :8200)"]
        PKI["Root CA (pki) → Intermediate CA (pki_int)<br/>內建鎖定私鑰 + ACME EAB"]
        OPENBAO --- PKI
    end

    subgraph WEB["pqc-web-2604 (Ubuntu 26.04 — Web 邊界節點)"]
        CBOT["Certbot 4.0 + python3-certbot-nginx (Universe)<br/>REQUESTS_CA_BUNDLE + systemd timer"]
        NGX["Nginx 1.28.3 (Main)<br/>TCP 80 (http-01) / TCP 443 (TLS 1.3 X25519MLKEM768)"]
        HOOK["deploy hook: nginx -t && reload"]
        CBOT -- "續約成功觸發" --> HOOK
        HOOK -- "熱重載零中斷" --> NGX
    end

    FLEET["多節點 Web 機群 (web2 ~ webN)<br/>Ansible 批次派送 CA 信任 / Drop-in / Hook"]

    Host --> Bridge
    Bridge --> BAO
    Bridge --> WEB
    CBOT -- "HTTPS :8200 ACME 申請 / 續約 (EAB)" --> OPENBAO
    OPENBAO -- "HTTP :80 http-01 挑戰驗證" --> NGX
    Host -. "ansible (Universe) 批次擴展" .-> FLEET
```

### 學習目標

完成本指南後，你將能夠：
- 在 LXD 建置 `pqc-bao-2604` 與 `pqc-web-2604` 雙容器隔離沙盒，建立 `clean-base` 快照並設定 `/etc/hosts` 雙向解析，打通 ACME HTTPS 與 `http-01` 驗證路徑。
- 於 `pqc-bao-2604` 安裝 Canonical 發布的 `openbao` Snap（`--channel=2/stable`），完成 TLS Listener、初始化／解封（Unseal）、Root CA（`pki`）與 Intermediate CA（`pki_int`）建置。
- 正確調校 OpenBao PKI 的 `allowed-response-headers`（`Last-Modified`、`Location`、`Replay-Nonce`、`Link`）、`config/cluster`、`config/urls`、`no_store=false` 角色與 `eab_policy="new-account-required"`，並核發受控 EAB 金鑰。
- 在 `pqc-web-2604` 匯入 OpenBao Root CA 至系統信任庫並注入 `REQUESTS_CA_BUNDLE`，使用 `certbot certonly --nginx` 申請 ECDSA P-256 短效憑證，同時保留 Nginx `1.28.3` 的 TLS 1.3 `X25519MLKEM768` 混合抗量子設定。
- 建立 `systemd` Drop-in（`ca-bundle.conf`）與 Certbot `deploy` hook（`reload-nginx.sh`），實測 `certbot renew --force-renewal` 確認憑證序號更新且 `X25519MLKEM768` 加密連線全程不中斷。
- 掌握 `ansible` 多節點批次派送範本、`openbao` vs `vault` Snap 授權與維護來源差異，以及 OpenBao CA 與指南 `06` PKCS#11 HSM 的企業安全邊界。

---

## 核心觀念先備：組合 A 解決什麼痛點？四個關鍵技術設計

在動手部署前，先用白話釐清組合 A 背後的架構決策與最常踩雷的四個環節：

> **白話一句話（為什麼組合 A 要用「短效期 ECDSA 憑證自動輪替 + TLS 1.3 `X25519MLKEM768`」？）**：  
> 傳統企業最怕兩件事：第一是 **HNDL（Harvest Now, Decrypt Later，先竊取後解密）** 攻擊，第二是業界即將邁向 **47 天超短效期憑證**（加上未來雙軌憑證數量倍增），靠工程師人工換證一定會漏掉而斷線。組合 A 的分工非常務實：**用 TLS 1.3 `X25519MLKEM768` 在傳輸通道把 HNDL 鎖死，同時維持現有瀏覽器與 OS 全數相容的 ECDSA P-256 憑證，並交給 ACME 協定全自動每 24 小時（或數週）無感輪替**——既不必等所有老舊系統支援純 `ML-DSA` 憑證，也徹底消除人工換證的停機風險。

> **白話一句話（`openbao` Snap vs `vault` Snap 的授權差異在哪裡？）**：  
> `openbao` 是 Linux Foundation 接手維護的社群分支，上游與 Canonical 官方 `openbao` Snap（`2/stable` `v2.7.2` 實測 `snap info openbao`）皆明確標示純開源 **MPL-2.0** 授權；相較之下，HashiCorp `vault` 自 1.15 版起上游改採 **BUSL-1.1（Business Source License 1.1）** 原始碼可用授權，限制將其包裝為對外競爭性商業託管服務。對追求零授權爭議與長期開源治理的團隊而言，優先評估 Canonical 發布的 `openbao` Snap `2/stable` 是更安全的起點。

> **白話一句話（OpenBao 內部鎖定 CA 私鑰，與指南 `06` 的 HSM 有什麼關聯？）**：  
> 本指南建立 Root CA 與 Intermediate CA 時刻意選用 `root/generate/internal` 與 `intermediate/generate/internal` 路徑——意思是 **CA 私鑰只存在 OpenBao 加密儲存區內部，API 永遠不會把明文私鑰吐出來**。它與指南 `06`（PKCS#11 HSM）屬於「上下游互補」關係：指南 `06` 示範的是「Web 端或核心服務透過 PKCS#11 把私鑰鎖進硬體保險箱」；而在企業高規格架構裡，OpenBao 的主加密金鑰（Auto-Unseal）也能透過 `seal "pkcs11"` 鎖進實體 HSM，形成「HSM 保護 OpenBao 根保險箱 → OpenBao 透過 ACME 自動派發短效憑證給數百台 Nginx」的雙層防線。

> **白話一句話（為什麼 ACME 一定要開 `allowed_response_headers` 和 `REQUESTS_CA_BUNDLE`？）**：  
> 1. **`allowed_response_headers` 是 ACME 的通關回條**：OpenBao 預設會基於安全過濾自訂 HTTP 回應標頭；但 ACME 協定（RFC 8555）每一步都仰賴 `Replay-Nonce`（防重放一次性號碼）、`Location`（訂單網址）、`Link`（目錄關聯）與 `Last-Modified` 四個標頭。少放行任何一個，Certbot 就會卡在第一步直接報錯。  
> 2. **`REQUESTS_CA_BUNDLE` 解決 Python `requests` 套件的「不認系統憑證」地雷**：Ubuntu 系統把受信任憑證放在 `/etc/ssl/certs/ca-certificates.crt`，但 Certbot 底層使用的 Python `requests`／`certifi` 函式庫預設只看自己打包的公共 CA 清單，**不認得公司自建的私有 Root CA**。必須明確設定環境變數 `REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt`（並寫入 `systemd` Drop-in），否則手動測試或半夜排程自動續約時都會因為 TLS 驗證失敗而中斷。

---

## 第 1 章：建立 `pqc-bao-2604` 與 `pqc-web-2604` 雙容器沙盒與內網互通

本章全部指令皆在 **Ubuntu Desktop 宿主機** 執行。若先前尚未初始化 LXD，請先參考 [`01_LXD_SANDBOX_AND_PQC_READINESS.md`](01_LXD_SANDBOX_AND_PQC_READINESS.md) 完成 `lxd init --minimal`。

開始建置前，先確認目前作用中的 LXD Project（一般為 `default`），確保容器與快照都建立在正確的隔離空間。

```bash
# 確認當前所在的 LXD Project
lxc project list
```

接著從 Canonical 官方 `ubuntu:26.04` 映像檔啟動兩座容器：負責 PKI／ACME 的 `pqc-bao-2604`，以及負責 Nginx＋Certbot 的 `pqc-web-2604`。

```bash
# 建立 Ubuntu 26.04 雙容器沙盒（OpenBao PKI 端與 Nginx Web 端）
lxc launch ubuntu:26.04 pqc-bao-2604
lxc launch ubuntu:26.04 pqc-web-2604
```

等待兩座容器的 `cloud-init` 完成網路與初始設定，避免太早執行 `snap` 或 `apt-get` 時發生鎖定衝突。

```bash
# 等待雙容器 cloud-init 完全就緒
lxc exec pqc-bao-2604 -- cloud-init status --wait
lxc exec pqc-web-2604 -- cloud-init status --wait
```

在安裝任何套件前，先為兩座容器拍下名為 `clean-base` 的乾淨基準快照，以便實驗失敗或需要重測時一秒還原。

```bash
# 建立乾淨基準快照 clean-base
lxc snapshot pqc-bao-2604 clean-base
lxc snapshot pqc-web-2604 clean-base
```

使用 `lxc list pqc-` 前綴過濾確認雙容器皆為 `RUNNING` 且各有 `1` 份快照，並擷取兩者的 IPv4 位址存入宿主機環境變數，供接下來的 `/etc/hosts` 互連設定使用。

```bash
# 以 pqc- 前綴過濾檢視狀態，並擷取雙容器 IPv4
lxc list pqc-
BAO_IP=$(lxc list pqc-bao-2604 -c 4 --format csv | awk '{print $1}')
WEB_IP=$(lxc list pqc-web-2604 -c 4 --format csv | awk '{print $1}')
echo "pqc-bao-2604 IPv4 = $BAO_IP"
echo "pqc-web-2604 IPv4 = $WEB_IP"
```

ACME `http-01` 挑戰驗證是雙向通訊：`pqc-web-2604` 必須透過 HTTPS 連線 `bao.pqc.internal:8200` 申請憑證，而 `pqc-bao-2604` 收到訂單後也必須反過來連線 `http://web1.pqc.internal/.well-known/acme-challenge/...` 核對驗證碼。因此我們將兩個測試網域同步寫入雙容器的 `/etc/hosts`。

```bash
# 於雙容器寫入 /etc/hosts 靜態解析，確保雙向網路與名稱解析互通
for c in pqc-bao-2604 pqc-web-2604; do
  lxc exec "$c" -- bash -c "
    sed -i '/bao\.pqc\.internal\|web1\.pqc\.internal/d' /etc/hosts
    printf '%s bao.pqc.internal\n%s web1.pqc.internal\n' '$BAO_IP' '$WEB_IP' >> /etc/hosts
  "
done
```

驗證兩座容器都能正確解析對方的網域並透過 ICMP 互通，確認基礎網路沙盒就緒。

```bash
# 驗證雙容器名稱解析與連通性
lxc exec pqc-web-2604 -- getent hosts bao.pqc.internal web1.pqc.internal
lxc exec pqc-bao-2604 -- ping -c 2 web1.pqc.internal
lxc exec pqc-web-2604 -- ping -c 2 bao.pqc.internal
```

---

## 第 2 章：部署 OpenBao Snap 私有 PKI 與 ACME 服務（`pqc-bao-2604`）

本章所有作業都在 **`pqc-bao-2604`** 內完成，目標是從零安裝 Canonical 發布的 `openbao` Snap，啟用 HTTPS `:8200`、建立雙層內部 CA，並開放受 EAB 保護的 ACME 簽發服務。

### 2.1 安裝 `openbao` Snap（`2/stable`）與基礎輔助工具

先在 `pqc-bao-2604` 更新套件索引並安裝 `jq`、`curl`、`openssl`（供解析 OpenBao JSON 回應與憑證檢查），同時明確指定 `--channel=2/stable` 安裝 `openbao` Snap。

```bash
# 在 pqc-bao-2604 安裝 openbao Snap (2/stable) 與輔助工具
lxc exec pqc-bao-2604 -- bash -c "
  apt-get update &&
  DEBIAN_FRONTEND=noninteractive apt-get install -y jq curl openssl &&
  snap install openbao --channel=2/stable
"
```

安裝完成後，立即查驗 `openbao` Snap 的發行者（Publisher）、頻道版本、授權宣告、CLI 別名與服務狀態，確認軟體來源與執行命令名稱。

> [!NOTE]
> **Snap 嚴格沙盒（Strict Confinement）三大實務守則**：
> 1. **持久資料路徑**：`openbao` Snap 可讀寫的持久資料必須放在 `/var/snap/openbao/common/` 下（內建服務 `openbao.server` 預設讀取 `/var/snap/openbao/common/openbao-config.hcl`）。
> 2. **禁止直接 `>` 重導向 `bao` CLI 輸出至檔案**：`snap-confine` AppArmor 會攔截繼承的寫入檔案描述符（`file_inherit`），導致 `bao ... > file` **靜默寫出 0 位元組空檔且 Exit Code 仍為 0**；凡需存檔的 `bao` 輸出，一律先透過匿名管線交給非沙盒工具寫入（例如 `bao ... | cat > file` 或 `| jq ... > file`）。
> 3. **避免使用 `@/tmp/...` 讀取外部暫存檔**：Strict Snap 擁有獨立的私有 `/tmp`，`bao` 看不到宿主或容器外層建立的 `/tmp/` 檔案；請改用 `"$(cat /tmp/...)"` 傳入內容或置於 `/var/snap/openbao/common/` 下。

```bash
# 查驗 openbao Snap 來源、授權、服務清單與執行檔別名
lxc exec pqc-bao-2604 -- bash -c "
  snap info openbao | grep -E 'name:|publisher:|license:|tracking:|installed:|services:|commands:' -A 1
  snap services openbao || true
  ls -la /snap/bin/ /var/snap/openbao/common/
  bao version || openbao.bao version
"
```

### 2.2 建立 HTTPS Listener 設定檔並啟動／初始化／解封 OpenBao

ACME 協定（與 Certbot 預設行為）強制要求透過 **HTTPS** 連線 ACME 目錄。由於 OpenBao 尚未初始化前還沒有辦法自己簽發憑證，我們先在 `/var/snap/openbao/common/tls/` 產生一張專供啟動期的自簽 TLS 憑證，稍後建立完 `pki_int` 後再無縫抽換為 OpenBao 自己簽發的伺服器憑證。

```bash
# 建立 OpenBao Raft 資料目錄與 TLS 憑證目錄，並產生啟動期臨時自簽憑證
lxc exec pqc-bao-2604 -- bash -c "
  mkdir -p /var/snap/openbao/common/data /var/snap/openbao/common/tls
  BAO_IP=\$(hostname -I | awk '{print \$1}')
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -nodes -days 30 \
    -keyout /var/snap/openbao/common/tls/bao.key \
    -out /var/snap/openbao/common/tls/bao.crt \
    -subj '/CN=bao.pqc.internal' \
    -addext \"subjectAltName=DNS:bao.pqc.internal,IP:\${BAO_IP},IP:127.0.0.1\"
  chmod 0640 /var/snap/openbao/common/tls/bao.key
"
```

接著將 OpenBao 伺服器設定寫入 `/var/snap/openbao/common/openbao.hcl`，啟用本地 Raft 整合儲存、設定 `api_addr` 與 `cluster_addr` 為 `bao.pqc.internal`，並於 `0.0.0.0:8200` 啟用 TLS。

```bash
# 寫入 OpenBao HCL 設定檔（Raft 儲存 + :8200 TLS Listener）
lxc exec pqc-bao-2604 -- bash -c "cat <<'EOF' > /var/snap/openbao/common/openbao.hcl
ui           = true
cluster_addr = \"https://bao.pqc.internal:8201\"
api_addr     = \"https://bao.pqc.internal:8200\"

storage \"raft\" {
  path    = \"/var/snap/openbao/common/data\"
  node_id = \"bao-node-1\"
}

listener \"tcp\" {
  address       = \"0.0.0.0:8200\"
  tls_cert_file = \"/var/snap/openbao/common/tls/bao.crt\"
  tls_key_file  = \"/var/snap/openbao/common/tls/bao.key\"
}
EOF
"
```

啟動 OpenBao 守護行程。為了同時相容「Snap 內建 daemon（若 `snap services openbao` 已定義）」與「僅含執行檔須由 `systemd` 託管」兩種封裝情形，以下指令先檢查是否已有 Snap 服務；若無內建服務，則建立標準 `/etc/systemd/system/openbao.service` 呼叫 `/snap/bin/` 內的 `bao` 二進位檔來啟動，並等待 `:8200` 開始回應。

> [!NOTE]
> **為何要檢查兩種啟動路徑**：Canonical `openbao-omnicraft` 倉儲的 Snap 封裝演進過程中，不同頻道修訂版可能使用預設配置路徑或將服務留給編排層定義；此判斷腳本可確保在任何 `2/stable` 修訂版上皆能穩定啟動並於實機驗證階段記錄實際路徑。

```bash
# 啟動 OpenBao 服務（優先使用 Snap 內建服務，若無則建立 systemd 單元）並確認監聽 :8200
lxc exec pqc-bao-2604 -- bash -c '
  BAO_BIN=$(command -v bao || command -v openbao.bao || echo /snap/bin/bao)
  if snap services openbao 2>/dev/null | grep -q "^openbao\."; then
    ln -sf /var/snap/openbao/common/openbao.hcl /var/snap/openbao/common/openbao-config.hcl 2>/dev/null || true
    snap start --enable openbao || snap restart openbao
  else
    cat <<EOF > /etc/systemd/system/openbao.service
[Unit]
Description=OpenBao Secrets & PKI Server (Snap)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=${BAO_BIN} server -config=/var/snap/openbao/common/openbao.hcl
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now openbao.service
  fi
  sleep 2
  ss -tlnp | grep 8200
'
```

現在進行 OpenBao 首次初始化（為簡化實驗室單機演練，此處設定 `-key-shares=1 -key-threshold=1`；生產環境請至少採 `5/3` 分片或改用 HSM／KMS Auto-Unseal），將輸出安全暫存於 `/root/bao-init.json`（僅限實驗用途，正式環境請離線分發保存），隨即執行 Unseal（解封）與 Root Token 登入。

```bash
# 初始化 OpenBao、執行 Unseal（解封）並登入 Root Token
lxc exec pqc-bao-2604 -- bash -c '
  export BAO_ADDR="https://bao.pqc.internal:8200"
  export BAO_CACERT="/var/snap/openbao/common/tls/bao.crt"

  bao operator init -key-shares=1 -key-threshold=1 -format=json | cat > /root/bao-init.json
  chmod 0600 /root/bao-init.json

  UNSEAL_KEY=$(jq -r ".unseal_keys_b64[0]" /root/bao-init.json)
  ROOT_TOKEN=$(jq -r ".root_token" /root/bao-init.json)

  bao operator unseal "$UNSEAL_KEY"
  bao login "$ROOT_TOKEN"
  bao status
'
```

### 2.3 建立雙層企業 PKI：Root CA（`pki`）與 Intermediate CA（`pki_int`）

遵循企業安全最佳實務，不直接拿 Root CA 對外發放網站憑證，而是建立 **Root CA（`pki`）→ Intermediate CA（`pki_int`）** 雙層架構；一旦中繼 CA 需要輪替或撤銷，無需更換已派送至所有主機的根憑證。

首先啟用 `pki` 引擎作為 Root CA，將最大租期調校為 10 年（`87600h`），並使用 **`root/generate/internal`** 在 OpenBao 內部直接產生不可匯出的 ECDSA P-256 根金鑰與自簽根憑證。

```bash
# 啟用 pki 作為 Root CA，內部產生不可匯出 ECDSA P-256 根金鑰並匯出公開根憑證
lxc exec pqc-bao-2604 -- bash -c '
  export BAO_ADDR="https://bao.pqc.internal:8200"
  export BAO_CACERT="/var/snap/openbao/common/tls/bao.crt"

  bao secrets enable pki
  bao secrets tune -max-lease-ttl=87600h pki

  bao write -field=certificate pki/root/generate/internal \
    common_name="Ubuntu PQC Lab Root CA" \
    issuer_name="root-2026" \
    ttl=87600h \
    key_type="ec" \
    key_bits=256 | cat > /var/snap/openbao/common/tls/openbao-root-ca.crt

  bao write pki/config/urls \
    issuing_certificates="https://bao.pqc.internal:8200/v1/pki/ca" \
    crl_distribution_points="https://bao.pqc.internal:8200/v1/pki/crl"

  openssl x509 -in /var/snap/openbao/common/tls/openbao-root-ca.crt -noout -subject -issuer -dates
'
```

接著在路徑 `pki_int` 啟用第二組 PKI 引擎作為 Intermediate CA（最長 5 年 `43800h`），並**立即為 `pki_int` 開放 ACME 協定必備的四個 HTTP 回應標頭**：`Last-Modified`、`Location`、`Replay-Nonce` 與 `Link`。

```bash
# 啟用 pki_int 並透過 bao secrets tune 放行 ACME 必備回應標頭
lxc exec pqc-bao-2604 -- bash -c '
  export BAO_ADDR="https://bao.pqc.internal:8200"
  export BAO_CACERT="/var/snap/openbao/common/tls/bao.crt"

  bao secrets enable -path=pki_int pki
  bao secrets tune -max-lease-ttl=43800h pki_int

  bao secrets tune \
    -allowed-response-headers=Last-Modified \
    -allowed-response-headers=Location \
    -allowed-response-headers=Replay-Nonce \
    -allowed-response-headers=Link \
    pki_int
'
```

在 `pki_int` 內部產生中繼 CA 私鑰與 CSR（同樣使用 `internal` 路徑確保私鑰不外洩），送交 `pki` Root CA 簽署後，再將簽好的中繼憑證鏈寫回 `pki_int`。

```bash
# 產生 Intermediate CA CSR、由 Root CA 簽署並匯入 pki_int
lxc exec pqc-bao-2604 -- bash -c '
  export BAO_ADDR="https://bao.pqc.internal:8200"
  export BAO_CACERT="/var/snap/openbao/common/tls/bao.crt"

  bao write -format=json pki_int/intermediate/generate/internal \
    common_name="Ubuntu PQC Lab Intermediate CA" \
    issuer_name="pqc-int-2026" \
    key_type="ec" \
    key_bits=256 \
    | jq -r ".data.csr" > /tmp/pki_int.csr

  bao write -format=json pki/root/sign-intermediate \
    issuer_ref="root-2026" \
    csr="$(cat /tmp/pki_int.csr)" \
    format=pem_bundle \
    ttl="43800h" \
    | jq -r ".data.certificate" > /tmp/pki_int.cert.pem

  bao write pki_int/intermediate/set-signed certificate="$(cat /tmp/pki_int.cert.pem)"
'
```

### 2.4 設定 `config/cluster`、`config/urls`、Role `web-acme` 與啟用 ACME + EAB

ACME 引擎在回應 Directory、Order 與 Challenge 網址時，需要知道叢集對外網址；同時 AIA（Authority Information Access）與 CRL 範本也依賴 `config/cluster` 的 `path` 與 `aia_path` 設定。我們先設定 `pki_int/config/cluster` 與 `pki_int/config/urls`（啟用 URL 範本化 `enable_templating=true`）。

```bash
# 設定 pki_int 的叢集位址與 AIA/CRL URL 範本
lxc exec pqc-bao-2604 -- bash -c '
  export BAO_ADDR="https://bao.pqc.internal:8200"
  export BAO_CACERT="/var/snap/openbao/common/tls/bao.crt"

  bao write pki_int/config/cluster \
    path="https://bao.pqc.internal:8200/v1/pki_int" \
    aia_path="https://bao.pqc.internal:8200/v1/pki_int"

  bao write pki_int/config/urls \
    issuing_certificates="{{cluster_aia_path}}/issuer/{{issuer_id}}/der" \
    crl_distribution_points="{{cluster_aia_path}}/issuer/{{issuer_id}}/crl/der" \
    ocsp_servers="{{cluster_path}}/ocsp" \
    enable_templating=true
'
```

建立專供 Web 伺服器申請使用的 Role `web-acme`。特別注意兩個關鍵參數：
1. **`no_store=false`**：OpenBao ACME 服務強制要求角色必須保留已簽發憑證紀錄，否則 ACME 簽發請求會被拒絕。
2. **`ttl=24h`**：刻意設定為 24 小時超短效期（低於 Certbot 預設距到期 30 天即觸發續約的門檻，或者搭配 `--force-renewal`），方便我們在實驗中完整驗證高頻自動輪替。

```bash
# 建立 ACME 專用 Role：web-acme（no_store=false、ttl=24h、ECDSA P-256）
lxc exec pqc-bao-2604 -- bash -c '
  export BAO_ADDR="https://bao.pqc.internal:8200"
  export BAO_CACERT="/var/snap/openbao/common/tls/bao.crt"

  bao write pki_int/roles/web-acme \
    allowed_domains="pqc.internal" \
    allow_subdomains=true \
    allow_ip_sans=true \
    key_type="ec" \
    key_bits=256 \
    ttl="24h" \
    max_ttl="720h" \
    no_store=false
'
```

現在趁著 ACME 尚未接手前，順便用剛建立好的 `pki_int` 為 `bao.pqc.internal` 本身簽一張正式的 TLS `:8200` 伺服器憑證（含完整中繼憑證鏈），送出 `SIGHUP` 讓 OpenBao 熱替換掉啟動期臨時自簽憑證。這樣做的好處是：**後續所有用戶端（包括 `pqc-web-2604`）只需信任同一張 `openbao-root-ca.crt`**，就能同時驗證 OpenBao `:8200` 與所有經 ACME 領取的網站憑證！

```bash
# 以 pki_int 簽發 bao.pqc.internal 正式 TLS 憑證並透過 SIGHUP 熱重載 OpenBao Listener
lxc exec pqc-bao-2604 -- bash -c '
  export BAO_ADDR="https://bao.pqc.internal:8200"
  export BAO_CACERT="/var/snap/openbao/common/tls/bao.crt"
  BAO_IP=$(hostname -I | awk "{print \$1}")

  bao write -format=json pki_int/issue/web-acme \
    common_name="bao.pqc.internal" \
    alt_names="bao.pqc.internal" \
    ip_sans="${BAO_IP},127.0.0.1" \
    ttl="720h" | cat > /tmp/bao-tls.json

  jq -r ".data.certificate + \"\n\" + .data.issuing_ca" /tmp/bao-tls.json \
    > /var/snap/openbao/common/tls/bao.crt
  jq -r ".data.private_key" /tmp/bao-tls.json \
    > /var/snap/openbao/common/tls/bao.key
  chmod 0640 /var/snap/openbao/common/tls/bao.key

  systemctl reload snap.openbao.server.service 2>/dev/null || systemctl reload openbao.service
  sleep 1

  # 改用 OpenBao Root CA 驗證 :8200 連線成功
  BAO_CACERT="/var/snap/openbao/common/tls/openbao-root-ca.crt" bao status
'
```

接下來正式啟用 `pki_int` 的 ACME 功能，將 `eab_policy` 設為 **`new-account-required`**（要求所有**新註冊**的 ACME 帳號必須提供管理員核發的 EAB 金鑰，防止內網任意機器私自註冊領證；但已註冊成功的帳號日後執行 `certbot renew` 自動續約時無須重新核發 EAB），並為 `web-acme` 目錄核發一組 EAB 憑證（`id` 與 `key`）存於 `/root/web1-eab.json` 備用。

```bash
# 啟用 pki_int/config/acme（eab_policy=new-account-required）並核發 EAB 金鑰
lxc exec pqc-bao-2604 -- bash -c '
  export BAO_ADDR="https://bao.pqc.internal:8200"
  export BAO_CACERT="/var/snap/openbao/common/tls/openbao-root-ca.crt"

  bao write pki_int/config/acme \
    enabled=true \
    eab_policy="new-account-required" \
    allowed_roles="web-acme" \
    default_directory_policy="role:web-acme"

  bao write -format=json -f pki_int/roles/web-acme/acme/new-eab | cat > /root/web1-eab.json
  chmod 0600 /root/web1-eab.json

  echo "=== EAB KID ==="
  jq -r ".data.id" /root/web1-eab.json
  echo "=== EAB HMAC KEY ==="
  jq -r ".data.key" /root/web1-eab.json

  # 驗證 ACME Directory JSON 可正常回傳
  curl --cacert /var/snap/openbao/common/tls/openbao-root-ca.crt -sSf \
    https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/directory | jq .
'
```

---

## 第 3 章：設定 Certbot 4.0 自動領證與 Nginx TLS 1.3 混合防護（`pqc-web-2604`）

本章在 **`pqc-web-2604`** 操作（並透過宿主機傳遞 OpenBao Root CA 與 EAB 憑據），讓 Nginx 順利完成 `http-01` 自動領證，並接上 TLS 1.3 **`X25519MLKEM768`** 混合抗量子加密。

### 3.1 安裝 `nginx`、`certbot` 與 `python3-certbot-nginx`

在 `pqc-web-2604` 安裝 Ubuntu `Main` 倉庫的 `nginx` 與 `openssl`，以及 `Universe` 倉庫的 `certbot` 和 `python3-certbot-nginx` 外掛，並查驗實際版本與倉庫來源。

```bash
# 在 pqc-web-2604 安裝 nginx、openssl 與 certbot 4.0 套件
lxc exec pqc-web-2604 -- bash -c "
  apt-get update &&
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    nginx openssl curl certbot python3-certbot-nginx
  apt-cache policy nginx openssl certbot python3-certbot-nginx | grep -E '^[a-z0-9-]+:|Installed:|archive.ubuntu.com'
  certbot --version
"
```

### 3.2 匯入 OpenBao Root CA 至系統信任庫並設定 `REQUESTS_CA_BUNDLE`

從 `pqc-bao-2604` 擷取先前產生的 `openbao-root-ca.crt`，經由宿主機送入 `pqc-web-2604` 的 `/usr/local/share/ca-certificates/`，並執行 `update-ca-certificates` 將其編入系統全域憑證包 `/etc/ssl/certs/ca-certificates.crt`。

```bash
# 在宿主機執行：將 OpenBao Root CA 從 pqc-bao-2604 複製至 pqc-web-2604 系統信任庫並更新
lxc file pull pqc-bao-2604/var/snap/openbao/common/tls/openbao-root-ca.crt /tmp/openbao-root-ca.crt
lxc file push /tmp/openbao-root-ca.crt pqc-web-2604/usr/local/share/ca-certificates/openbao-root-ca.crt
rm -f /tmp/openbao-root-ca.crt

lxc exec pqc-web-2604 -- bash -c "
  update-ca-certificates
  REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt \
    curl -sSf https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/directory >/dev/null &&
    echo 'CA trust & ACME Directory TLS OK'
"
```

### 3.3 設定 Nginx HTTP（`http-01`）站台並執行 `certbot certonly --nginx`

在申請 HTTPS 憑證前，先讓 Nginx 在 TCP `80` 埠監聽 `web1.pqc.internal`，作為 Certbot 進行 `http-01` 挑戰的入口。我們刻意採用 **`certbot certonly --nginx`** 而非 `certbot --nginx`——原因在於 `certonly` 只會借用 Nginx 自動完成驗證與寫入憑證到 `/etc/letsencrypt/live/web1.pqc.internal/`，**不會擅自套用 Certbot 內建的舊版 TLS 設定覆蓋我們即將啟用的 `X25519MLKEM768` 混合群組**。

```bash
# 建立 Nginx TCP 80 站台設定供 Certbot http-01 挑戰驗證
lxc exec pqc-web-2604 -- bash -c "cat <<'EOF' > /etc/nginx/sites-available/web1.pqc.internal
server {
    listen 80;
    server_name web1.pqc.internal;

    location / {
        return 200 'Ubuntu 26.04 ACME HTTP-01 Ready\n';
    }
}
EOF
rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/web1.pqc.internal /etc/nginx/sites-enabled/web1.pqc.internal
nginx -t && systemctl restart nginx
"
```

現在從宿主機讀取 `pqc-bao-2604` 產生的 EAB `kid` 與 `hmac-key`，於 `pqc-web-2604` 攜帶 `REQUESTS_CA_BUNDLE` 執行 `certbot certonly --nginx`（指定 `--key-type ecdsa --elliptic-curve secp256r1` 確保簽發 ECDSA P-256 憑證）。

```bash
# 在宿主機執行：擷取 EAB 並於 pqc-web-2604 執行首次 ACME 領證
EAB_KID=$(lxc exec pqc-bao-2604 -- jq -r '.data.id' /root/web1-eab.json)
EAB_KEY=$(lxc exec pqc-bao-2604 -- jq -r '.data.key' /root/web1-eab.json)

lxc exec pqc-web-2604 -- env REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt \
  certbot certonly --nginx \
    --non-interactive \
    --agree-tos \
    --email pqc-admin@pqc.internal \
    --server https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/directory \
    --eab-kid "$EAB_KID" \
    --eab-hmac-key "$EAB_KEY" \
    --key-type ecdsa \
    --elliptic-curve secp256r1 \
    -d web1.pqc.internal
```

領證完成後，檢查 `/etc/letsencrypt/live/web1.pqc.internal/cert.pem` 的主體、簽發者（應為 `Ubuntu PQC Lab Intermediate CA`）、公鑰演算法（256-bit ECDSA）、憑證序號與 24 小時效期。

```bash
# 檢視已簽發憑證內容與初始序號
lxc exec pqc-web-2604 -- openssl x509 \
  -in /etc/letsencrypt/live/web1.pqc.internal/cert.pem \
  -noout -serial -text | grep -E 'serial=|Subject:|Issuer:|Not Before|Not After|Public Key Algorithm:|ASN1 OID:|DNS:'
```

### 3.4 套用 Nginx TLS 1.3 ＋ `X25519MLKEM768` 混合抗量子傳輸設定

將 Nginx 站台升級為雙埠運作：TCP `80` 保留給未來的 ACME `http-01` 自動續約驗證（其餘請求導向 HTTPS）；TCP `443` 掛載 Certbot 管理的 `fullchain.pem` 與 `privkey.pem`，強制使用 `TLSv1.3`，並明確設定：
`ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;`

> [!TIP]
> **為何同時保留 `X25519:prime256v1` 在清單後方？**：`X25519MLKEM768`（NIST Level 3）排第一優先滿足主流抗量子用戶端；`SecP384r1MLKEM1024`（CNSA 2.0 Level 5）提供高敏政軍用戶端選擇；後方的 `X25519:prime256v1` 則確保尚不支援 PQC 的舊版用戶端也能優雅降級（Graceful Fallback）不致斷線。

```bash
# 設定 Nginx 443 TLS 1.3 + X25519MLKEM768 並保留 80 供日後 ACME 續約
lxc exec pqc-web-2604 -- bash -c "cat <<'EOF' > /etc/nginx/sites-available/web1.pqc.internal
server {
    listen 80;
    server_name web1.pqc.internal;

    # Certbot http-01 續約時會自動注入臨時驗證規則，其餘流量轉導 HTTPS
    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl;
    server_name web1.pqc.internal;

    ssl_certificate     /etc/letsencrypt/live/web1.pqc.internal/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/web1.pqc.internal/privkey.pem;

    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;
    ssl_prefer_server_ciphers off;

    location / {
        return 200 'Ubuntu 26.04 Combo A: OpenBao ACME + Nginx TLS 1.3 X25519MLKEM768 OK\n';
    }
}
EOF
nginx -t && systemctl reload nginx
"
```

從另一台容器 `pqc-bao-2604`（作為外部用戶端視角）使用 `openssl s_client` 與 `curl` 驗證跨容器 HTTPS 連線，確認憑證鏈通過 `openbao-root-ca.crt` 驗證且協商群組為 `X25519MLKEM768`。

```bash
# 從 pqc-bao-2604 跨容器實測 web1.pqc.internal 的 TLS 1.3 混合握手與憑證鏈驗證
lxc exec pqc-bao-2604 -- bash -c "
  curl --cacert /var/snap/openbao/common/tls/openbao-root-ca.crt -sSf https://web1.pqc.internal/
  openssl s_client -connect web1.pqc.internal:443 \
    -servername web1.pqc.internal \
    -CAfile /var/snap/openbao/common/tls/openbao-root-ca.crt \
    -brief </dev/null 2>&1 | grep -E 'Verification:|Protocol|Ciphersuite|Negotiated TLS1.3 group|Peer signature type'
"
```

---

## 第 4 章：自動化輪替與持久化驗證（`pqc-web-2604`）

首次領證成功只是起點，企業真正要驗收的是：**凌晨無人值守時，`certbot.timer` 能不能自己找 OpenBao 換證、通過 TLS 驗證、並在不中斷現有連線下讓 Nginx 吃到新憑證？**

### 4.1 建立 `deploy` Hook 與 `systemd` Drop-in（持久化 `REQUESTS_CA_BUNDLE`）

先建立 Certbot 部署掛鉤 `/etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh`：只有當憑證真正被更新（Renewed）時，Certbot 才會呼叫這個腳本，先執行 `nginx -t` 檢查語法再平滑重載（`systemctl reload nginx`）。

```bash
# 建立 Certbot deploy hook，僅於成功換證後驗證並熱重載 Nginx
lxc exec pqc-web-2604 -- bash -c "cat <<'EOF' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
#!/bin/sh
set -eu
nginx -t
systemctl reload nginx
EOF
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
"
```

接著建立 `/etc/systemd/system/certbot.service.d/ca-bundle.conf`（Systemd Drop-in 覆寫檔），將 `REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt` 永久寫入 `certbot.service` 的環境變數，避免背景排程執行時因缺少變數而無法信任私有 OpenBao CA。

```bash
# 建立 systemd Drop-in 永久注入 REQUESTS_CA_BUNDLE 並重載 daemon
lxc exec pqc-web-2604 -- bash -c "
  mkdir -p /etc/systemd/system/certbot.service.d
  cat <<'EOF' > /etc/systemd/system/certbot.service.d/ca-bundle.conf
[Service]
Environment=\"REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt\"
EOF
  systemctl daemon-reload
  systemctl show certbot.service --property=Environment
"
```

檢查系統預設的 `certbot.timer` 排程狀態，確認已啟用且列出下次觸發時間（Ubuntu `certbot` 套件預設每天隨機時間觸發兩次自動檢查）。

```bash
# 檢查 certbot.timer 啟用狀態與排程時間
lxc exec pqc-web-2604 -- bash -c "
  systemctl is-enabled certbot.timer
  systemctl status certbot.timer --no-pager
  systemctl list-timers certbot.timer --no-pager
"
```

### 4.2 實測強制輪替（`certbot renew --force-renewal`）與不中斷驗證

為了立即驗證自動續約閉環（包含先前設定的 `eab_policy="new-account-required"` 允許已註冊帳號無須新 EAB 直接換證、HTTP-01 挑戰以及 `reload-nginx.sh` 掛鉤），我們先記下輪替前憑證序號，接著以 `certbot renew --force-renewal --no-random-sleep-on-renew`（非 TTY 腳本執行時若不加 `--no-random-sleep-on-renew`，Certbot 4.0 會觸發最多 8 分鐘隨機延遲；Ubuntu 內建 `certbot.service` 亦預設帶入此參數）觸發立即換證，最後驗證 `systemctl start certbot.service`、比對新舊憑證序號並再次測試 `X25519MLKEM768` 握手。

```bash
# 記錄輪替前序號 → 執行強制自動輪替 → 比對新序號並驗證 Nginx 熱重載後 PQC 握手不中斷
BEFORE_SERIAL=$(lxc exec pqc-web-2604 -- openssl x509 -in /etc/letsencrypt/live/web1.pqc.internal/cert.pem -noout -serial)
echo "輪替前憑證序號: $BEFORE_SERIAL"

lxc exec pqc-web-2604 -- env REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt \
  certbot renew --force-renewal --no-random-sleep-on-renew

AFTER_SERIAL=$(lxc exec pqc-web-2604 -- openssl x509 -in /etc/letsencrypt/live/web1.pqc.internal/cert.pem -noout -serial)
echo "輪替後憑證序號: $AFTER_SERIAL"

# 額外驗證 certbot.service 本身透過 systemd 啟動也能正常載入環境變數並完成自動續約檢查
lxc exec pqc-web-2604 -- systemctl start certbot.service
lxc exec pqc-web-2604 -- journalctl -u certbot.service -n 15 --no-pager
```

回到 `pqc-bao-2604` 用戶端視角，確認 Nginx 已經載入輪替後的新序號憑證，而且 TLS 1.3 依然穩定交涉 `X25519MLKEM768`。

```bash
# 從 pqc-bao-2604 驗證輪替後的實際線上憑證序號與 X25519MLKEM768 握手
lxc exec pqc-bao-2604 -- bash -c "
  openssl s_client -connect web1.pqc.internal:443 \
    -servername web1.pqc.internal \
    -CAfile /var/snap/openbao/common/tls/openbao-root-ca.crt \
    </dev/null 2>/dev/null | openssl x509 -noout -serial -dates
  openssl s_client -connect web1.pqc.internal:443 \
    -servername web1.pqc.internal \
    -CAfile /var/snap/openbao/common/tls/openbao-root-ca.crt \
    -brief </dev/null 2>&1 | grep -E 'Verification:|Negotiated TLS1.3 group'
"
```

---

## 第 5 章：企業規模化擴展與安全邊界

當 PoC 從 1 台 `pqc-web-2604` 擴展到生產環境的數十或數百台邊界代理與微服務節點時，必須解決「自動化派送」、「軟體授權合規」與「根金鑰保護邊界」三個關鍵問題。

### 5.1 使用 `ansible`（`Universe`）規模化批次派送

在控制機安裝 Ubuntu `Universe` 倉庫的 `ansible` 後，可透過以下標準 Playbook 範本（`deploy_combo_a_acme_pqc.yml`），一次性對整批 Ubuntu 26.04 Web 節點派送 OpenBao Root CA 信任鏈、Certbot 4.0 套件、`systemd` Drop-in（`ca-bundle.conf`）、Nginx 重載掛鉤（`reload-nginx.sh`）以及統一的 TLS 1.3 `X25519MLKEM768` 設定。

> [!TIP]
> **多節點 EAB 安全派送建議**：`ansible-vault` 可用於加密各主機專屬的 EAB 參數；或是在內網透過 `ansible` 動態向 OpenBao API 依主機申請一次性 EAB 憑據，並在首次 `certbot certonly` 完成帳號註冊後即由伺服器端作廢該次性 Token。

```yaml
# 檔名：deploy_combo_a_acme_pqc.yml（使用 Ubuntu Universe 套件 ansible 執行）
---
- name: 批次部署組合 A（OpenBao CA 信任 + Certbot Drop-in/Hook + Nginx PQC TLS 1.3）
  hosts: pqc_web_nodes
  become: true
  vars:
    openbao_root_ca_src: "./files/openbao-root-ca.crt"
    acme_directory_url: "https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/directory"
    pqc_ecdh_curves: "X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1"

  tasks:
    - name: 安裝 Nginx、OpenSSL 與 Certbot 套件
      ansible.builtin.apt:
        name:
          - nginx
          - openssl
          - certbot
          - python3-certbot-nginx
        state: present
        update_cache: true

    - name: 派送 OpenBao Root CA 至系統信任庫
      ansible.builtin.copy:
        src: "{{ openbao_root_ca_src }}"
        dest: /usr/local/share/ca-certificates/openbao-root-ca.crt
        owner: root
        group: root
        mode: "0644"
      notify: Update CA trust

    - name: 建立 certbot.service systemd Drop-in 目錄
      ansible.builtin.file:
        path: /etc/systemd/system/certbot.service.d
        state: directory
        owner: root
        group: root
        mode: "0755"

    - name: 注入 REQUESTS_CA_BUNDLE 環境變數至 certbot.service
      ansible.builtin.copy:
        dest: /etc/systemd/system/certbot.service.d/ca-bundle.conf
        owner: root
        group: root
        mode: "0644"
        content: |
          [Service]
          Environment="REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt"
      notify: Reload systemd

    - name: 派送 Certbot deploy hook（換證成功後自動熱重載 Nginx）
      ansible.builtin.copy:
        dest: /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
        owner: root
        group: root
        mode: "0755"
        content: |
          #!/bin/sh
          set -eu
          nginx -t
          systemctl reload nginx

    - name: 套用全域 Nginx TLS 1.3 與 PQC 混合金鑰交換群組片段
      ansible.builtin.copy:
        dest: /etc/nginx/conf.d/00-pqc-tls.conf
        owner: root
        group: root
        mode: "0644"
        content: |
          ssl_protocols TLSv1.3;
          ssl_ecdh_curve {{ pqc_ecdh_curves }};
          ssl_prefer_server_ciphers off;
      notify: Reload Nginx

    - name: 確保 certbot.timer 已啟用並運作中
      ansible.builtin.systemd:
        name: certbot.timer
        enabled: true
        state: started

  handlers:
    - name: Update CA trust
      ansible.builtin.command: update-ca-certificates
      changed_when: true

    - name: Reload systemd
      ansible.builtin.systemd:
        daemon_reload: true

    - name: Reload Nginx
      ansible.builtin.systemd:
        name: nginx
        state: reloaded
```

### 5.2 `openbao` Snap vs `vault` Snap 授權與商業評估對照

企業選型時，除了技術功能幾乎相容（兩者共用相同的 PKI API 與 ACME 實作邏輯），法務、採購與供應鏈治理團隊應依下表進行評估：

| 評估維度 | `openbao` Snap（`2/stable`） | `vault` Snap（HashiCorp Vault，Canonical `snap-vault`） |
| :--- | :--- | :--- |
| **治理組織** | Linux Foundation 旗下社群專案（OpenBao） | HashiCorp（IBM 旗下商業公司主導） |
| **上游軟體授權** | **MPL-2.0**（OSI 認可之純開源授權） | 1.15+ 起為 **BUSL-1.1**（Source-available，非 OSI 開源） |
| **Snap 發布者與標示** | Canonical 發布；實測 `snap info openbao`（`2/stable` `v2.7.2`）明確標示 `MPL-2.0` | Canonical 維護之 Snap 封裝（受限於上游 `BUSL-1.1` 授權條款） |
| **商業／託管限制** | 無禁止提供對外託管或 SaaS 整合服務之條款 | **BUSL-1.1 禁止用於提供競爭性商業託管／雲端服務** |
| **HSM／PKCS#11 Auto-Unseal** | 原生支援 `seal "pkcs11"`（社群開源版即可配置，不需額外付費解鎖企業版） | PKCS#11 HSM Seal / Seal-Wrap 屬 **Vault Enterprise 商業授權限定功能** |
| **適用建議** | **多數企業自建私有 PKI、MSSP 託管與嚴格開源合規環境首選** | 已採購 HashiCorp Vault Enterprise 商業支援合約且沿用既有生態之組織 |

### 5.3 CA 層對接指南 `06` PKCS#11 HSM 的企業架構邊界

雖然 OpenBao 在本實驗中使用 `root/generate/internal` 將 CA 私鑰保留於加密 Raft 儲存區內（不透過 API 吐出明文），但「軟體解封金鑰」與「硬體級防竄改 HSM」之間仍有明確的資安邊界：

1. **CA 根層（OpenBao Server）對接 HSM 的兩種做法**：
   - **線上 HSM Auto-Unseal（`seal "pkcs11"`）**：在 `openbao.hcl` 加入 `seal "pkcs11" { lib = ... token_label = ... key_label = ... }`，由實體 HSM（或測試階段之 SoftHSM2）保護 OpenBao 的主根金鑰（Root Key），進而加密保護 Raft 中所有的 `pki` / `pki_int` CA 私鑰與憑證庫。
   - **Snap 沙盒隔離界線提醒**：Canonical `openbao` Snap `2/stable`（`v2.7.2`）已於 `/snap/openbao/current/plugins/` 內建 `openbao-plugin-kms-pkcs11`，且啟動腳本 `baod-start` 會主動將 `/var/snap/openbao/common/hsm` 與 `/var/snap/openbao/common` 加入 `LD_LIBRARY_PATH`；但嚴格隔離（Strict Confinement）預設仍無法直接存取宿主機 `/opt/vendor/`、`/usr/lib/` 或未授權裝置節點。若生產環境要對接實體 HSM `.so`，需將相依函式庫放進 `/var/snap/openbao/common/hsm/` 並確認 Snap Plugs（如 `hardware-observe`、`raw-usb`）與 AppArmor 權限，或改採系統原生環境（受管容器映像 / `.deb` 封裝）部署。
   - **離線 Root CA 最佳實務**：金融與高合規環境通常會將 `pki` Root CA 離線保存（甚至存放於專用 HSM 設備內），線上 OpenBao 僅運行 `pki_int` Intermediate CA 提供 ACME 自動簽發服務。
2. **Web 前端層（Nginx）與指南 `06` 的架構取捨**：
   - **一般微服務與 API 閘道（推薦組合 A 無狀態 DR）**：採用短效期（24 小時～數天）ECDSA 憑證搭配 ACME 自動輪替，Leaf 私鑰不跨機同步備份；主機毀損時只需重建節點並重跑一次 ACME 領證即可復原，維運彈性最高。
   - **極高機敏站台（指南 `06` ＋ 組合 A 深度整合）**：若合規要求連 Leaf 站台私鑰也不能寫入 `/etc/letsencrypt/` 硬碟，則於 Web 端依指南 `06` 將 ECDSA 私鑰留在 HSM 內（`URI-in-PEM`），再由外掛腳本或自訂 ACME CSR 流程呼叫該 PKCS#11 金鑰送交 OpenBao 換取短效憑證。

---

## 第 6 章：實驗後環境清除

完成實機步驟測試並保存好終端機輸出後，回到 **Ubuntu Desktop 宿主機** 強制刪除 `pqc-bao-2604` 與 `pqc-web-2604` 兩座容器（連同快照與儲存空間），並執行 `lxc list pqc-` 確認已完全清空。

```bash
# 強制刪除本次實驗用雙容器並確認清單已清空
lxc delete --force pqc-bao-2604 pqc-web-2604
lxc list pqc-
```

---

## 實機驗證日誌

- **測試日期**：`2026-12-13`
- **宿主機環境**：`demo-ubuntu`（`Ubuntu 26.04.1 LTS` / `LXD 6.10.3 LTS`，使用 `default` Project）
- **測試實例**：`pqc-bao-2604`（`ubuntu:26.04`）與 `pqc-web-2604`（`ubuntu:26.04`），已從 `clean-base` 快照重測並於測後刪除清空。

### 1. 測試機環境、LXD 雙容器狀態與內網互通（`lxc list pqc-`）

```text
2026-12-13 16:18:52 UTC
demo-ubuntu
PRETTY_NAME="Ubuntu 26.04.1 LTS"
NAME="Ubuntu"
VERSION_ID="26.04"
VERSION="26.04.1 LTS (Resolute Raccoon)"
Client version: 6.10.3 LTS
Server version: 6.10.3 LTS
+--------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
|     NAME     |  STATE  |        IPV4         |                     IPV6                      |   TYPE    | SNAPSHOTS |
+--------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
| pqc-bao-2604 | RUNNING | 10.28.93.185 (eth0) | fd42:e001:314f:f19d:216:3eff:feb8:30ba (eth0) | CONTAINER | 1         |
+--------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
| pqc-web-2604 | RUNNING | 10.28.93.31 (eth0)  | fd42:e001:314f:f19d:216:3eff:fe45:aaf1 (eth0) | CONTAINER | 1         |
+--------------+---------+---------------------+-----------------------------------------------+-----------+-----------+

pqc-bao-2604 IPv4 = 10.28.93.185
pqc-web-2604 IPv4 = 10.28.93.31
10.28.93.185    bao.pqc.internal
10.28.93.31     web1.pqc.internal
PING web1.pqc.internal (10.28.93.31) 56(84) bytes of data.
64 bytes from web1.pqc.internal (10.28.93.31): icmp_seq=1 ttl=64 time=0.065 ms
64 bytes from web1.pqc.internal (10.28.93.31): icmp_seq=2 ttl=64 time=0.101 ms

--- web1.pqc.internal ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1004ms
rtt min/avg/max/mdev = 0.065/0.083/0.101/0.018 ms
PING bao.pqc.internal (10.28.93.185) 56(84) bytes of data.
64 bytes from bao.pqc.internal (10.28.93.185): icmp_seq=1 ttl=64 time=0.078 ms
64 bytes from bao.pqc.internal (10.28.93.185): icmp_seq=2 ttl=64 time=0.108 ms

--- bao.pqc.internal ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1054ms
rtt min/avg/max/mdev = 0.078/0.093/0.108/0.015 ms
```

### 2. OpenBao Snap（`2/stable` `v2.7.2`）安裝、初始化、雙層 PKI 與 ACME EAB（`pqc-bao-2604`）

```text
openbao (2/stable) v2.7.2 from Canonical** installed
name:      openbao
summary:   Open source secrets management solution
publisher: Canonical**
store-url: https://snapcraft.io/openbao
license:   MPL-2.0
description: |
--
commands:
  - openbao.bao
services:
  openbao.server: simple, disabled, inactive
--
tracking:     2/stable
refresh-date: today at 16:20 UTC
--
installed:          v2.7.2            (39) 72.2MB -
Service         Startup   Current   Notes
openbao.server  disabled  inactive  -
OpenBao v2.7.2 ('9e0a0d3c3504a0a00b45e61355afac5e35c78379'), committed 2026-10-26T20:32:27Z

-----
Started.
LISTEN 0      4096         0.0.0.0:8200      0.0.0.0:*    users:(("bao",pid=1805,fd=7))                         
Key                     Value
---                     -----
Seal Type               shamir
Initialized             true
Sealed                  false
Total Shares            1
Threshold               1
Version                 2.7.2
Commit Date             2026-10-26T20:32:27Z
Storage Type            raft
Cluster Name            vault-cluster-7ecccf5c
Cluster ID              e95f2acf-99a6-5bf3-58e2-89371a122fc7
HA Enabled              true
HA Cluster              n/a
HA Mode                 standby
Raft Committed Index    26
Raft Applied Index      26
Key                     Value
---                     -----
Seal Type               shamir
Initialized             true
Sealed                  false
Total Shares            1
Threshold               1
Version                 2.7.2
Commit Date             2026-10-26T20:32:27Z
Storage Type            raft
Cluster Name            vault-cluster-7ecccf5c
Cluster ID              e95f2acf-99a6-5bf3-58e2-89371a122fc7
HA Enabled              true
HA Cluster              https://bao.pqc.internal:8201
HA Mode                 active
Active Since            2026-12-13T16:20:37.795990733Z
Raft Committed Index    29
Raft Applied Index      29

Success! Enabled the pki secrets engine at: pki/
Success! Tuned the secrets engine at: pki/
subject=CN=Ubuntu PQC Lab Root CA
issuer=CN=Ubuntu PQC Lab Root CA
notBefore=Dec 13 16:20:08 2026 GMT
notAfter=Dec 10 16:20:38 2036 GMT
Success! Enabled the pki secrets engine at: pki_int/
Success! Tuned the secrets engine at: pki_int/
Success! Tuned the secrets engine at: pki_int/
Key                 Value
---                 -----
existing_issuers    <nil>
existing_keys       <nil>
imported_issuers    [64470c08-334a-e286-becb-bececaf033ce d0617591-f149-6f09-92da-00246a402737]
imported_keys       <nil>
mapping             map[64470c08-334a-e286-becb-bececaf033ce:47ff1efd-d08a-a5f2-42ba-d0b4c1238dc1 d0617591-f149-6f09-92da-00246a402737:]
Key                         Value
---                         -----
allow_role_ext_key_usage    false
allowed_issuers             [*]
allowed_roles               [web-acme]
default_directory_policy    role:web-acme
dns_resolver                n/a
eab_policy                  new-account-required
enabled                     true
EAB KID: 24591722-2e56-d80f-3de2-38137608d9be
{
  "keyChange": "https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/key-change",
  "meta": {
    "externalAccountRequired": true
  },
  "newAccount": "https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/new-account",
  "newNonce": "https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/new-nonce",
  "newOrder": "https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/new-order",
  "revokeCert": "https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/revoke-cert"
}
```

### 3. Certbot 4.0 首次領證與 Nginx TLS 1.3 `X25519MLKEM768` 實測（`pqc-web-2604` ↔ `pqc-bao-2604`）

```text
nginx:
  Installed: 1.28.3-2ubuntu1.14
        500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
openssl:
  Installed: 3.5.5-1ubuntu3.8
        500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
certbot:
  Installed: 4.0.0-4
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
python3-certbot-nginx:
  Installed: 4.0.0-3
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
certbot 4.0.0

Updating certificates in /etc/ssl/certs...
1 added, 0 removed; done.
Running hooks in /etc/ca-certificates/update.d...
done.
CA trust & ACME Directory TLS OK
rehash: warning: skipping ca-certificates.crt, it does not contain exactly one certificate or CRL
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
Saving debug log to /var/log/letsencrypt/letsencrypt.log
Account registered.
Requesting a certificate for web1.pqc.internal

Successfully received certificate.
Certificate is saved at: /etc/letsencrypt/live/web1.pqc.internal/fullchain.pem
Key is saved at:         /etc/letsencrypt/live/web1.pqc.internal/privkey.pem
This certificate expires on 2026-12-14.
These files will be updated when the certificate renews.
Certbot has set up a scheduled task to automatically renew this certificate in the background.

serial=40A03E2CC8963B3E01371589B782FF8E0B966107
        Issuer: CN=Ubuntu PQC Lab Intermediate CA
            Not Before: Dec 13 16:21:09 2026 GMT
            Not After : Dec 14 16:21:39 2026 GMT
        Subject: CN=web1.pqc.internal
            Public Key Algorithm: id-ecPublicKey
                ASN1 OID: prime256v1
                DNS:web1.pqc.internal

nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
Ubuntu 26.04 Combo A: OpenBao ACME + Nginx TLS 1.3 X25519MLKEM768 OK
Protocol version: TLSv1.3
Ciphersuite: TLS_AES_256_GCM_SHA384
Verification: OK
Negotiated TLS1.3 group: X25519MLKEM768
```

### 4. 自動輪替閉環（`deploy` Hook + `systemd` Drop-in + `certbot.service`）與環境清除

```text
Environment=REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
enabled
NEXT                        LEFT LAST PASSED UNIT          ACTIVATES
Mon 2026-12-14 08:08:26 UTC  15h -         - certbot.timer certbot.service

1 timers listed.
Pass --all to see loaded but inactive timers, too.
輪替前憑證序號: serial=40A03E2CC8963B3E01371589B782FF8E0B966107

- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
Processing /etc/letsencrypt/renewal/web1.pqc.internal.conf
- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
Saving debug log to /var/log/letsencrypt/letsencrypt.log
Renewing an existing certificate for web1.pqc.internal
Reloading nginx server after certificate renewal
Hook 'deploy-hook' ran with error output:
 nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
 nginx: configuration file /etc/nginx/nginx.conf test is successful

- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
Congratulations, all renewals succeeded: 
  /etc/letsencrypt/live/web1.pqc.internal/fullchain.pem (success)
- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
輪替後憑證序號: serial=7C9EBAB171F675A77AA73DE4C19FB1D27B0DC7AF
Dec 13 16:21:48 pqc-web-2604 systemd[1]: Starting certbot.service - Certbot...
Dec 13 16:21:53 pqc-web-2604 systemd[1]: certbot.service: Deactivated successfully.
Dec 13 16:21:53 pqc-web-2604 systemd[1]: Finished certbot.service - Certbot.
serial=69A7AA2EA575709860B1CD8054D4D93F87BF6000
notBefore=Dec 13 16:21:21 2026 GMT
notAfter=Dec 14 16:21:51 2026 GMT
Verification: OK
Negotiated TLS1.3 group: X25519MLKEM768

# 測後容器清除確認（lxc delete --force pqc-bao-2604 pqc-web-2604 && lxc list pqc-）
+------+-------+------+------+------+-----------+
| NAME | STATE | IPV4 | IPV6 | TYPE | SNAPSHOTS |
+------+-------+------+------+------+-----------+
```
