# 04｜網路 MTU 1400 分段、應用層相容性與 PQC 反代卸載壓測實戰

> **適用環境**：Ubuntu Desktop（宿主機）＋ LXD（3 台隔離容器：`pqc-app-2404` 舊版後端、`pqc-proxy-2604` 26.04 反向代理、`pqc-cli-2604` 測試端）  
> **使用軟體來源**：  
> - **Canonical `Main` 倉庫**：`nginx`、`openssl`、`iproute2`、`tcpdump`、`apache2-utils`（`ab`）、`python3`、`golang-go`、`curl`  
> - **Canonical `Universe` 倉庫（選用對照）**：`wrk`、`nodejs`  
> **關聯總指南**：[`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md)｜前置指南：[`02_CBOM_CRYPTOGRAPHIC_INVENTORY_GUIDE.md`](02_CBOM_CRYPTOGRAPHIC_INVENTORY_GUIDE.md)、[`03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md`](03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md)

在真實企業環境導入 **PQC（Post-Quantum Cryptography，後量子密碼學）** 時，最常見的現場障礙往往不是演算法設定失敗，而是這三個跨層問題：第一，混合金鑰交換讓 TLS 握手封包變大，撞上 VPN 或防火牆的 **MTU 1400–1500 分段牆**；第二，**Go、Java、Node.js 或舊版 Ubuntu 24.04 容器** 不吃作業系統的 `libssl.so.3` 升級，無法靠換 OS 自動免疫；第三，導入前後的 **每秒握手連線數（CPS）** 落差究竟多少，需要量化壓測基準才能規劃硬體資源。

這份實戰指南會帶你在三座 LXD 容器之間，重現「用戶端（小 MTU 側錄與多語言測試）→ Ubuntu 26.04 Nginx PQC 反向代理 → Ubuntu 24.04 舊版後端應用」的完整企業落地架構。

---

## 架構總覽與學習目標

本指南透過 LXD 預設橋接網路 `lxdbr0` 串接三座角色分工明確的容器，並讓內部後端 `pqc-app-2404` 保持完全不升級、不改碼的舊版狀態，由前端 `pqc-proxy-2604` 統一承接 PQC TLS 1.3 握手卸載：

```mermaid
flowchart LR
    Host["Ubuntu Desktop 宿主機 (lxc CLI / LXD)"]
    Bridge["lxdbr0 虛擬橋接網路"]

    subgraph CLI["pqc-cli-2604 (Ubuntu 26.04 測試與壓測端)"]
        MTU["iproute2 (eth0 MTU 1400/1500)<br/>tcpdump 封包分段側錄"]
        Apps["相容性實測:<br/>python3 (Main) / golang-go (Main)<br/>nodejs (Universe, 選用)"]
        Bench["效能基準:<br/>openssl s_time / ab (Main)<br/>wrk (Universe, 選用)"]
    end

    subgraph PROXY["pqc-proxy-2604 (Ubuntu 26.04 反向代理)"]
        NGX["nginx TLS 1.3 (Main)<br/>X25519MLKEM768 / SecP384r1MLKEM1024<br/>寫入 X-TLS-Group 標頭"]
    end

    subgraph APP["pqc-app-2404 (Ubuntu 24.04 舊版後端)"]
        Backend["python3 ThreadingHTTPServer<br/>HTTP :8080 (完全免改碼、無原生 PQC)"]
    end

    Host --> Bridge
    Bridge --> CLI
    Bridge --> PROXY
    Bridge --> APP
    CLI -- "TCP 443: HTTPS / PQC TLS 1.3<br/>(驗證 MTU 分段、SDK 行為與 CPS)" --> NGX
    NGX -- "TCP 8080: 內網 HTTP 反代轉發<br/>(卸載 PQC 加解密負載)" --> Backend
```

### 學習目標

完成本指南後，你將能夠：
- 在 Ubuntu Desktop 使用 LXD 建置 `pqc-app-2404`、`pqc-proxy-2604` 與 `pqc-cli-2604` 三容器實測拓樸，並建立 `clean-base` 基準快照。
- 使用 `iproute2`（`Main`）將網路介面限縮至 `MTU 1400`，並以 `tcpdump`（`Main`）實測並對比古典 `X25519` 與混合 `X25519MLKEM768` 在 `ClientHello` 封包長度與 TCP 分段上的差異。
- 分辨 **動態連結系統 `libssl.so.3`（`python3`、`curl`、`ab`）** 與 **內建獨立加密堆疊（`golang-go`、`nodejs`）** 的實務差異，並以 Ubuntu 26.04 `nginx`（`Main`）反向代理為無法升級的 `pqc-app-2404` 舊系統卸載 PQC TLS 1.3 防護。
- 使用 `openssl s_time -new` 搭配 `OPENSSL_CONF` 與 `ab`（`apache2-utils`，`Main`），精準量測 `X25519`、`X25519MLKEM768`（Level 3）與 `SecP384r1MLKEM1024`（CNSA 2.0 Level 5）的純握手 CPS 與併發 HTTPS 效能落差。

---

## 核心觀念先備：MTU 分段牆、反代卸載與 CPS 壓測失真陷阱

開始建置容器前，先用白話釐清本篇最關鍵的三個技術現象：

> **白話一句話（為什麼 PQC 握手封包變大，容易撞到 MTU 1400/1500 分段牆？）**：  
> 傳統 `X25519` 的公鑰只有 32 bytes，整包 TLS `ClientHello` 不到 300 bytes，一張小貨車（單一乙太網路 MTU 1500 或 VPN MTU 1400 封包）就能一趟載完。換成 **NIST FIPS 203 `ML-KEM-768`** 後，光是公鑰（Encapsulation Key）就高達 **1,184 bytes**（`ML-KEM-1024` 更達 **1,568 bytes**），加上原本的古典金鑰與 TLS 擴充欄位，一包 `ClientHello` 瞬間膨脹到 **1,500–1,900+ bytes**，被迫拆成 **2 個以上的 TCP 分段** 送出。如果路徑上的舊款 WAF、負載平衡器或防火牆 SSL 深度檢測設備假設「`ClientHello` 永遠只會在第一個封包裡」，就會直接認錯或把連線丟棄。

> **白話一句話（為什麼 Go、Java、Node.js 與舊版 24.04 容器需要靠 26.04 Reverse Proxy 卸載？）**：  
> 幫作業系統升級到 Ubuntu 26.04，只會幫「跟系統共用 `libssl.so.3` 門鎖」的程式（例如 Nginx、OpenSSH、`curl`、`python3`）換上抗量子鎖頭；但 **Go 語言（`crypto/tls`）**、**Java（JSSE）**、**Node.js（內嵌 OpenSSL）** 或包在舊版 Docker/24.04 容器裡的應用，都自帶私房鎖頭。與其冒險改寫或重新編譯老舊核心業務系統，最務實的做法就是在前面架一台 **Ubuntu 26.04 Nginx 反向代理**，由反代統一對外執行 `X25519MLKEM768` 抗量子握手，再把解密後的內網流量轉給後端舊應用。

> **白話一句話（為什麼跑 `openssl s_time` 一定要加 `-new`，而 `ab` 要比對有無 `-k`？）**：  
> TLS 效能測試最常被 **Session Resumption（工作階段恢復）** 與 **HTTP Keep-Alive（長連線重複使用）** 灌水。一旦連線重複使用既有金鑰，就完全沒有執行昂貴的 ML-KEM 運算，測出來的數字會好看得不真實。用 `openssl s_time -new` 強制「每一次都重新完整握手」，才看得出不同金鑰交換群組的真實 CPU 成本；再用 `ab` 比較「無 `-k`（每筆請求重新握手）」與「有 `-k`（長連線攤提）」的差距，就能知道實務上開啟 Keep-Alive 能幫伺服器省回多少效能。

---

## 第 1 章：建立三容器實測拓樸（`pqc-app-2404`、`pqc-proxy-2604`、`pqc-cli-2604`）

本章所有操作都在 **Ubuntu Desktop 宿主機** 執行。開始前先確認目前的 LXD Project，確保容器建立在預設的工作專案內。

```bash
# 確認當前作用中的 LXD Project（標記 (current) 者為目前使用中專案）
lxc project list
```

接著一口氣建立三座角色隔離的容器：舊版應用後端 `pqc-app-2404`（Ubuntu 24.04 LTS）、反向代理 `pqc-proxy-2604`（Ubuntu 26.04 LTS）與測試壓測端 `pqc-cli-2604`（Ubuntu 26.04 LTS）。

```bash
# 同時建立三座實測用容器：24.04 舊版後端、26.04 反向代理、26.04 測試端
lxc launch ubuntu:24.04 pqc-app-2404
lxc launch ubuntu:26.04 pqc-proxy-2604
lxc launch ubuntu:26.04 pqc-cli-2604
```

等待三座容器的 `cloud-init` 初始化與網路配置完全就緒，避免在系統未就緒前就拍攝快照。

```bash
# 等待三座容器完成 cloud-init 初始化
lxc exec pqc-app-2404 -- cloud-init status --wait
lxc exec pqc-proxy-2604 -- cloud-init status --wait
lxc exec pqc-cli-2604 -- cloud-init status --wait
```

確認三者皆回傳 `status: done` 後，立刻為三座容器建立名為 `clean-base` 的乾淨基準快照，方便日後隨時一秒還原。

```bash
# 為三座容器建立 clean-base 乾淨基準快照
lxc snapshot pqc-app-2404 clean-base
lxc snapshot pqc-proxy-2604 clean-base
lxc snapshot pqc-cli-2604 clean-base
```

最後檢視帶有 `pqc-` 前綴的容器清單，確認三座容器都是 `RUNNING` 狀態且具備 IPv4 位址，並將 `pqc-app-2404` 與 `pqc-proxy-2604` 的 IPv4 存成宿主機環境變數，供後續所有章節直接引用。

```bash
# 檢視三容器狀態與 IPv4，並擷取 APP_IP 與 PROXY_IP 環境變數
lxc list pqc-
APP_IP=$(lxc list pqc-app-2404 -c 4 --format csv | awk '{print $1}')
PROXY_IP=$(lxc list pqc-proxy-2604 -c 4 --format csv | awk '{print $1}')
echo "pqc-app-2404   IPv4 (APP_IP)   = $APP_IP"
echo "pqc-proxy-2604 IPv4 (PROXY_IP) = $PROXY_IP"
```

> [!TIP]
> **重新開啟終端機時的變數提醒**：若中途換了新的宿主機終端機視窗，請重新執行上述 `APP_IP=...` 與 `PROXY_IP=...` 兩行指令，再繼續執行後續章節指令。

---

## 第 2 章：網路 MTU 1400 分段與 PQC 大封包實測

本章先把後端舊服務與前端 26.04 Nginx 反向代理串起來，再從 `pqc-cli-2604` 把網路介面 `eth0` 的 MTU 限縮到 `1400` 模擬企業 VPN／GRE／IPsec 隧道環境，用 `tcpdump` 親眼捉出 PQC 混合交涉封包被分段的事實。

### 2.1 在 `pqc-app-2404` 啟動舊版 HTTP 後端（Port 8080）

先確認 `pqc-app-2404`（Ubuntu 24.04 LTS）原生內建的 `python3`（`Main`）與 OpenSSL 版本，確認這是一台停留在 OpenSSL 3.0.x 時代的舊版主機。

```bash
# 檢視 pqc-app-2404 的作業系統版本與 OpenSSL 基準版本
lxc exec pqc-app-2404 -- bash -c '
  grep PRETTY_NAME /etc/os-release
  openssl version
  python3 --version
'
```

接著在 `pqc-app-2404` 建立一個極簡的多執行緒 Python HTTP 後端腳本 `/root/legacy_app.py` 並於背景監聽 `0.0.0.0:8080`。這個後端完全不處理 TLS，只負責回傳自身 OS 版本以及從前端代理轉來的 `X-TLS-Protocol` 與 `X-TLS-Group` 標頭，好讓我們在後續章節一眼驗證反向代理卸載效果。

```bash
# 在 pqc-app-2404 建立並背景啟動簡易 HTTP 後端服務（監聽 8080 埠）
lxc exec pqc-app-2404 -- bash -c '
  cat > /root/legacy_app.py << "EOF"
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class AppHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        tls_proto = self.headers.get("X-TLS-Protocol", "none")
        tls_group = self.headers.get("X-TLS-Group", "none")
        body = (
            "Backend: pqc-app-2404 (Ubuntu 24.04 LTS / HTTP :8080)\n"
            f"Proxied-TLS-Protocol: {tls_proto}\n"
            f"Proxied-TLS-Group: {tls_group}\n"
        ).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass

ThreadingHTTPServer(("0.0.0.0", 8080), AppHandler).serve_forever()
EOF
  nohup python3 /root/legacy_app.py >/var/log/legacy_app.log 2>&1 &
  sleep 1
  ss -tlnp | grep 8080
'
```

### 2.2 在 `pqc-proxy-2604` 部署 Nginx PQC TLS 1.3 反向代理

現在前往 `pqc-proxy-2604`（Ubuntu 26.04 LTS）安裝 Canonical `Main` 倉庫的 `nginx` 與 `openssl`，並確認 `nginx` 確實動態連結系統 `libssl.so.3`。

```bash
# 在 pqc-proxy-2604 安裝 nginx（Main）並確認版本與 libssl 連結
lxc exec pqc-proxy-2604 -- bash -c '
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y nginx openssl
  nginx -v
  ldd /usr/sbin/nginx | grep -E "libssl|libcrypto"
'
```

在 `pqc-proxy-2604` 產生一張 ECDSA `prime256v1` 自簽測試憑證（同時將 `pqc-proxy-2604` 與 `$PROXY_IP` 寫入 `SAN`），供測試用戶端進行 TLS 1.3 連線。

```bash
# 在 pqc-proxy-2604 產生 ECDSA prime256v1 自簽憑證
lxc exec pqc-proxy-2604 -- bash -c "
  mkdir -p /etc/nginx/ssl
  openssl req -x509 -nodes -days 365 \
    -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -keyout /etc/nginx/ssl/pqc-proxy.key \
    -out /etc/nginx/ssl/pqc-proxy.crt \
    -subj '/CN=pqc-proxy-2604' \
    -addext 'subjectAltName=DNS:pqc-proxy-2604,IP:$PROXY_IP'
  chmod 600 /etc/nginx/ssl/pqc-proxy.key
"
```

接著寫入 Nginx 反向代理設定 `/etc/nginx/sites-available/pqc-proxy.conf`：
- `ssl_protocols TLSv1.3;`：強制採用 TLS 1.3。
- `ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;`：同時開啟 NIST Level 3（`X25519MLKEM768`）、CNSA 2.0 Level 5（`SecP384r1MLKEM1024`）與古典降級曲線（`X25519`、`prime256v1`），確保第 4 章能對三種群組做同場壓測對比。
- 利用 Nginx 內建變數 `$ssl_protocol` 與 `$ssl_curve`（OpenSSL 3.0+ 支援），同時寫入專屬存取日誌 `/var/log/nginx/pqc_proxy_access.log`、加入 HTTP 回應標頭，並透過 `proxy_pass` 轉發至 `pqc-app-2404` 的 `8080` 埠。

```bash
# 建立並啟用 Nginx PQC 反向代理設定，並替換後端 APP_IP
lxc exec pqc-proxy-2604 -- bash -c '
  cat > /etc/nginx/sites-available/pqc-proxy.conf << "EOF"
log_format pqc_trace "$remote_addr [$time_local] \"$request\" $status "
                     "proto=$ssl_protocol group=$ssl_curve rt=$request_time";

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name pqc-proxy-2604 _;

    ssl_certificate     /etc/nginx/ssl/pqc-proxy.crt;
    ssl_certificate_key /etc/nginx/ssl/pqc-proxy.key;

    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;

    access_log /var/log/nginx/pqc_proxy_access.log pqc_trace;

    location / {
        proxy_pass http://__APP_IP__:8080;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-TLS-Protocol $ssl_protocol;
        proxy_set_header X-TLS-Group $ssl_curve;

        add_header X-TLS-Protocol $ssl_protocol always;
        add_header X-TLS-Group $ssl_curve always;
    }
}
EOF
'
lxc exec pqc-proxy-2604 -- sed -i "s/__APP_IP__/$APP_IP/g" /etc/nginx/sites-available/pqc-proxy.conf
lxc exec pqc-proxy-2604 -- bash -c '
  rm -f /etc/nginx/sites-enabled/default
  ln -sf /etc/nginx/sites-available/pqc-proxy.conf /etc/nginx/sites-enabled/pqc-proxy.conf
  nginx -t && systemctl restart nginx
'
```

在測試端 `pqc-cli-2604` 先安裝本篇核心實驗所需的 `Main` 工具（`curl`、`tcpdump`、`iproute2`、`openssl` 檢查），並用 `curl` 驗證整條「`pqc-cli-2604` → `pqc-proxy-2604` → `pqc-app-2404`」鏈路已經打通。

```bash
# 在 pqc-cli-2604 確認或安裝 curl 與 tcpdump（皆屬 Main），並測試端到端反向代理回應
lxc exec pqc-cli-2604 -- bash -c "
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y curl tcpdump iproute2 openssl
  curl -ski --tlsv1.3 https://$PROXY_IP/
"
```

### 2.3 在 `pqc-cli-2604` 模擬 MTU 1400 並用 `tcpdump` 側錄分段差異

現在進入 MTU 實測核心。先看一眼 `pqc-cli-2604` 目前預設的網路介面 MTU（標準乙太網路預設為 `1500`），然後手動調降為 `1400`，模擬企業 IPSec / WireGuard / GRE 隧道或雲端 Overlay 網路常見的較小 MTU 環境。

```bash
# 檢視預設 MTU（應為 1500），並將 pqc-cli-2604 的 eth0 MTU 暫時限縮為 1400
lxc exec pqc-cli-2604 -- bash -c '
  ip link show dev eth0
  ip link set dev eth0 mtu 1400
  ip link show dev eth0 | grep -E "eth0|mtu"
'
```

> [!NOTE]
> **關於容器內修改 `eth0` MTU**：標準 LXD 非特權容器對自身的網路命名空間介面具有管理權限，因此將 MTU 從 `1500` 調降為 `1400` 與還原回 `1500` 皆可正常執行（請勿設定大於宿主機 `lxdbr0` 的 `1500`）。

接下來在 `pqc-cli-2604` 同時以 `tcpdump` 側錄寫入 `.pcap` 檔（先寫檔再讀取分析，可避免終端即時輸出漏封包），依序抓取兩次獨立 TLS 1.3 連線的封包明細：
1. **對照組（古典 `X25519`）**：觸發古典金鑰交換，記錄 `ClientHello` 與 `ServerHello` 封包長度。
2. **實驗組（混合 `X25519MLKEM768`）**：觸發 NIST Level 3 後量子混合金鑰交換，觀察 IP 封包長度逼近 `1400` bytes 門檻並拆成多個 TCP 分段（Segment）。

```bash
# 實驗 A：在 MTU 1400 下側錄古典 X25519 握手封包
lxc exec pqc-cli-2604 -- bash -c "
  tcpdump -i eth0 -s 0 -w /tmp/cap_x25519.pcap 'host $PROXY_IP and port 443' >/dev/null 2>&1 &
  TD_PID=\$!
  sleep 1
  openssl s_client -connect $PROXY_IP:443 -tls1_3 -groups X25519 </dev/null >/dev/null 2>&1
  sleep 1
  kill \$TD_PID
  wait \$TD_PID 2>/dev/null || true
  echo '=== [MTU 1400] X25519 封包摘要 ==='
  tcpdump -nn -r /tmp/cap_x25519.pcap | head -n 20
"
```

接著對照組改成 `X25519MLKEM768`，觀察相同 MTU 1400 條件下，送往 `$PROXY_IP.443` 的前幾個資料封包長度與數量變化：

```bash
# 實驗 B：在 MTU 1400 下側錄混合 X25519MLKEM768 握手封包
lxc exec pqc-cli-2604 -- bash -c "
  tcpdump -i eth0 -s 0 -w /tmp/cap_mlkem768.pcap 'host $PROXY_IP and port 443' >/dev/null 2>&1 &
  TD_PID=\$!
  sleep 1
  openssl s_client -connect $PROXY_IP:443 -tls1_3 -groups X25519MLKEM768 </dev/null >/dev/null 2>&1
  sleep 1
  kill \$TD_PID
  wait \$TD_PID 2>/dev/null || true
  echo '=== [MTU 1400] X25519MLKEM768 封包摘要 ==='
  tcpdump -nn -r /tmp/cap_mlkem768.pcap | head -n 20
"
```

想更精確比對 `ClientHello`（由用戶端送往 `$PROXY_IP.443` 的帶有 TLS Payload 封包）與 `ServerHello`（由伺服器回傳的帶有 Payload 封包）各自佔了幾個 TCP 區段與幾 bytes，可以用以下過濾指令快速統計兩份 `.pcap` 中的非零長度封包（`length > 0`）：

```bash
# 比對兩份擷取檔中帶有實際資料的封包筆數與各封包 TCP payload 長度
lxc exec pqc-cli-2604 -- bash -c '
  echo "=== X25519 有效資料封包（TCP payload > 0） ==="
  tcpdump -nn -r /tmp/cap_x25519.pcap | grep -v "length 0"
  echo "=== X25519MLKEM768 有效資料封包（TCP payload > 0） ==="
  tcpdump -nn -r /tmp/cap_mlkem768.pcap | grep -v "length 0"
'
```

實測輸出中，古典 `X25519` 的 `ClientHello` 約 **226 bytes**、`ServerHello` 約 **813 bytes**，皆遠低於 `MTU 1400` 下的 TCP MSS（約 `1,348 bytes`）；而切換為 `X25519MLKEM768` 後，`ClientHello` 因夾帶 `1,184 bytes` 的 `ML-KEM-768` 公鑰而暴增至 **1,402 bytes**，`ServerHello`（夾帶 `1,088 bytes` 密文）亦增至 **1,888 bytes**。需特別留意的是：在 LXD 虛擬網路介面（`veth`）預設啟用 GSO／TSO（Generic／TCP Segmentation Offload，分段卸載）的情況下，`tcpdump` 會看到尚未經過網卡硬體拆包的邏輯長度（直接顯示 `1,402` 與 `1,888` bytes），但在真實實體網卡、VPN 或 WAF 的 `MTU 1400`（TCP MSS 約 `1,348 bytes`）環境下，這兩筆封包皆已超過 MSS，實際傳輸必須各自拆分為 **2 個 TCP 分段**，這正是企業中介設備容易卡住或誤判逾時的根本原因（若換成 `SecP384r1MLKEM1024`，就連在標準 `MTU 1500` 環境也同樣會分段）。

> [!IMPORTANT]
> **實測完畢務必還原 MTU 1500**：確認側錄結果後，立即把 `pqc-cli-2604` 的 `eth0` MTU 還原為預設 `1500`，以免影響第 3 章與第 4 章的應用相容性與效能基準數據。

```bash
# 將 pqc-cli-2604 的 eth0 MTU 還原回標準預設值 1500 並驗證
lxc exec pqc-cli-2604 -- bash -c '
  ip link set dev eth0 mtu 1500
  ip link show dev eth0 | grep -E "eth0|mtu"
'
```

---

## 第 3 章：應用層相容性實測與 Reverse Proxy 卸載

在 [`02_CBOM_CRYPTOGRAPHIC_INVENTORY_GUIDE.md`](02_CBOM_CRYPTOGRAPHIC_INVENTORY_GUIDE.md) 盤點密碼學資產時，我們把應用程式分成「**吃系統 `libssl.so.3`**」與「**自帶獨立加密堆疊**」兩大陣營。本章直接在 `pqc-cli-2604` 用 `python3`（`Main`）與 `golang-go`（`Main`）實測這兩類程式的實際表現，並驗證 **Ubuntu 26.04 Nginx 反向代理** 如何讓無原生 PQC 能力的 `pqc-app-2404` 舊後端直接受惠。

### 3.1 `python3`（`Main`）實測：動態連結系統 `libssl.so.3` 自動獲得 PQC

先檢查 `pqc-cli-2604` 的 Python 3（Ubuntu 26.04 內建 Python 3.14，`Main`）底層 `_ssl` C 擴充模組是否動態連結系統的 `/usr/lib/x86_64-linux-gnu/libssl.so.3`，並印出它實際載入的 OpenSSL 版本字串。

```bash
# 檢查 python3 _ssl 模組動態連結的 OpenSSL 函式庫與版本
lxc exec pqc-cli-2604 -- bash -c '
  python3 --version
  SSL_SO=$(python3 -c "import _ssl; print(_ssl.__file__)")
  echo "_ssl path = $SSL_SO"
  ldd "$SSL_SO" | grep -E "libssl|libcrypto"
  python3 -c "import ssl; print(\"Python ssl.OPENSSL_VERSION =\", ssl.OPENSSL_VERSION)"
'
```

接著直接用 Python 3 標準函式庫 `urllib.request` 與 `ssl` 建立預設 TLS 連線打向 `https://$PROXY_IP/`（不需安裝任何第三方套件、也不需修改任何演算法設定），觀察伺服器回傳的 `X-TLS-Group` 標頭與 `pqc-app-2404` 後端回應內容。

```bash
# 以 Python 3 標準函式庫預設 TLS 設定連線 pqc-proxy-2604，驗證自動交涉 X25519MLKEM768
lxc exec pqc-cli-2604 -- python3 -c "
import ssl, urllib.request
ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
with urllib.request.urlopen('https://$PROXY_IP/', context=ctx, timeout=5) as resp:
    print('Status:', resp.status)
    print('Header X-TLS-Protocol:', resp.headers.get('X-TLS-Protocol'))
    print('Header X-TLS-Group:', resp.headers.get('X-TLS-Group'))
    print('--- Response Body ---')
    print(resp.read().decode('utf-8').strip())
"
```

> [!NOTE]
> **為什麼不直接呼叫 `ssock.group()`？**  
> Python 3.14 的標準 `ssl.SSLSocket` 尚未納入 `.group()` 方法（該 API 於 Python 3.15 才加入）；但因為 Python 底層動態連結了系統的 `OpenSSL 3.5+`（`libssl.so.3`），所以只要使用預設 `ssl.create_default_context()`，就已經自動帶上 `X25519MLKEM768` 並由後端 Nginx `$ssl_curve` 證實交涉成功。這就是「動態連結系統 `libssl` 免改碼受惠」的實證。

### 3.2 `golang-go`（`Main`）實測：獨立 `crypto/tls` 堆疊與版本差異

接下來測試企業微服務最常使用的 **Go（`golang-go`，`Main`）**。Go 程式採用完全獨立的 `crypto/tls` 實作，編譯出的執行檔**不會**連結作業系統的 `libssl.so.3`——也就是說，**Go 程式能不能用 PQC，完全取決於「編譯它當時的 Go 版本與程式碼設定」，跟底層跑在哪一版 Ubuntu 完全無關**。

先在 `pqc-cli-2604` 安裝 Canonical `Main` 倉庫的 `golang-go`，並檢查其版本。

```bash
# 在 pqc-cli-2604 安裝 golang-go（Main）並查看版本
lxc exec pqc-cli-2604 -- bash -c '
  DEBIAN_FRONTEND=noninteractive apt-get install -y golang-go
  go version
'
```

在 `pqc-cli-2604` 撰寫一支小型測試程式 `/tmp/pqc_probe.go` 並編譯成執行檔 `/tmp/pqc_probe`：
- 先用 `ldd /tmp/pqc_probe` 證明 Go 執行檔裡完全沒有 `libssl.so.3`。
- 透過 `resp.TLS.CurveID` 讀取 Go 實際交涉到的曲線資訊（底層 `tls.X25519MLKEM768` 常數值為 `4588`；在 Ubuntu 26.04 實測的 `go1.26.8` 中，`resp.TLS.CurveID` 的 `%v` 會直接印出名稱字串 `X25519MLKEM768`／`X25519`）。
- 同時示範：在 Ubuntu 26.04 內建新版 Go 上，預設會自動交涉 `X25519MLKEM768`；但只要加上 `GODEBUG=tlsmlkem=0`（模擬企業裡大量尚未重新編譯的 **Go 1.22 / 1.23 舊執行檔**，例如直接從 Ubuntu 24.04 編譯搬過來的二進位檔），就算主機本身是 Ubuntu 26.04，Go 依然只會送出古典 `X25519`！

```bash
# 撰寫、編譯 Go 探測程式，驗證不依賴 libssl.so.3 並對比預設 vs 模擬舊版 Go 行為
lxc exec pqc-cli-2604 -- bash -c '
  cat > /tmp/pqc_probe.go << "EOF"
package main

import (
	"crypto/tls"
	"fmt"
	"io"
	"net/http"
	"os"
	"runtime"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Println("usage: pqc_probe <url>")
		os.Exit(1)
	}
	client := &http.Client{
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true},
		},
	}
	resp, err := client.Get(os.Args[1])
	if err != nil {
		fmt.Println("ERR:", err)
		os.Exit(1)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)

	fmt.Printf("Go Runtime       : %s\n", runtime.Version())
	fmt.Printf("Client CurveID   : %v (4588 = X25519MLKEM768)\n", resp.TLS.CurveID)
	fmt.Printf("Header X-TLS-Grp : %s\n", resp.Header.Get("X-TLS-Group"))
	fmt.Printf("Body:\n%s\n", string(body))
}
EOF
  go build -o /tmp/pqc_probe /tmp/pqc_probe.go
  echo "=== 檢查 Go 執行檔動態連結（預期無 libssl.so.3） ==="
  ldd /tmp/pqc_probe || true
'
```

現在分別以預設模式與 `GODEBUG=tlsmlkem=0`（模擬舊版 Go 編譯成品）執行 `/tmp/pqc_probe`，比較兩者的交涉結果：

```bash
# 執行 Go 探測程式：先測預設（Go 1.24+ 原生 ML-KEM），再測 GODEBUG=tlsmlkem=0（模擬舊 Go 執行檔）
lxc exec pqc-cli-2604 -- bash -c "
  echo '=== 1. Go 預設模式（Ubuntu 26.04 golang-go） ==='
  /tmp/pqc_probe https://$PROXY_IP/
  echo '=== 2. 模擬舊版 Go（GODEBUG=tlsmlkem=0，不因 OS 升級自動獲得 PQC） ==='
  GODEBUG=tlsmlkem=0 /tmp/pqc_probe https://$PROXY_IP/
"
```

### 3.3 選用對照（`Universe`）：檢查 `nodejs` 是否自帶內嵌 OpenSSL

> [!NOTE]
> **Canonical `Universe` 選用步驟**：本節僅用於觀察 Node.js 獨立加密堆疊特性；若測試環境政策嚴格限制僅能使用 `Main` 倉庫，可略過本小節指令。

與 Go 類似，Node.js 通常在編譯期內嵌特定版本的 OpenSSL（可從 `process.versions.openssl` 直接查看，且 `ldd $(which node)` 未必連結系統 `libssl.so.3`）。若環境允許啟用 `Universe` 倉庫，可在 `pqc-cli-2604` 快速驗證 Node.js 使用的 OpenSSL 版本來源：

```bash
# [選用 Universe] 安裝 nodejs 並檢查其內嵌 OpenSSL 版本與動態連結狀況
lxc exec pqc-cli-2604 -- bash -c '
  DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs
  node -v
  node -p "\"Node OpenSSL = \" + process.versions.openssl"
  ldd "$(command -v node)" | grep -E "libssl|libcrypto" || echo "（無連結系統 libssl.so.3，屬自帶內嵌 OpenSSL）"
'
```

### 3.4 檢視反向代理日誌，確認 `pqc-app-2404` 零改碼卸載成果

透過前面的 `curl`、`python3` 與 `golang-go` 測試，我們已經親眼看見回應內容印出：
- `Backend: pqc-app-2404 (Ubuntu 24.04 LTS / HTTP :8080)`
- `Proxied-TLS-Group: X25519MLKEM768`

最後再到 `pqc-proxy-2604` 查看 Nginx 的存取日誌 `/var/log/nginx/pqc_proxy_access.log`，確認前端反向代理確實已將每一筆請求的實際協商群組（`group=X25519MLKEM768` vs `group=X25519`）與回應延遲精準留存稽核紀錄。

```bash
# 在 pqc-proxy-2604 檢視 Nginx PQC 反向代理追蹤日誌
lxc exec pqc-proxy-2604 -- tail -n 15 /var/log/nginx/pqc_proxy_access.log
```

---

## 第 4 章：TLS 握手效能基準測試（`openssl s_time` 與 `ab`）

驗證完封包分段與應用層相容性後，最後一步是量化評估：**啟用 `X25519MLKEM768`（NIST Level 3）或 `SecP384r1MLKEM1024`（CNSA 2.0 Level 5）之後，伺服器的每秒 TLS 握手連線數（CPS）與併發 HTTPS 吞吐量會受多少影響？**

### 4.1 用 `OPENSSL_CONF` 精準控制 `openssl s_time` 的測試群組

OpenSSL 3.5 的 `openssl s_time` 工具支援 `-new`（強制每次完整握手，不走 Session Resumption）、`-tls1_3` 與 `-time <秒數>`，但**沒有**像 `s_client` 那樣的 `-groups` 參數。為了讓 `openssl s_time` 與後續的 `ab` 壓測都能只用單一指定群組發起握手（避免用戶端預設送出不對齊的 KeyShare 觸發額外的 `HelloRetryRequest` 回合而失真），我們先在 `pqc-cli-2604` 建立三份極簡的 `OPENSSL_CONF` 設定檔：
1. `/tmp/ossl_x25519.cnf` → 僅允許 `Groups = X25519`（古典基準組）
2. `/tmp/ossl_mlkem768.cnf` → 僅允許 `Groups = X25519MLKEM768`（NIST Level 3）
3. `/tmp/ossl_mlkem1024.cnf` → 僅允許 `Groups = SecP384r1MLKEM1024`（CNSA 2.0 Level 5）

```bash
# 在 pqc-cli-2604 建立三組 OpenSSL 基準測試專用設定檔（控制 ClientHello KeyShare 群組）
lxc exec pqc-cli-2604 -- bash -c '
  for pair in "x25519:X25519" "mlkem768:X25519MLKEM768" "mlkem1024:SecP384r1MLKEM1024"; do
    key="${pair%%:*}"
    grp="${pair##*:}"
    cat > "/tmp/ossl_${key}.cnf" << EOF
openssl_conf = default_conf

[ default_conf ]
ssl_conf = ssl_sect

[ ssl_sect ]
system_default = system_default_sect

[ system_default_sect ]
MinProtocol = TLSv1.3
MaxProtocol = TLSv1.3
Groups = ${grp}
EOF
  done
  ls -l /tmp/ossl_*.cnf
'
```

在開跑壓測前，先用 `openssl s_client` 搭配 `OPENSSL_CONF` 確認三份設定檔都確實能讓 `pqc-cli-2604` 1-RTT 交涉出預期群組。需注意 OpenSSL 3.5 的輸出格式差異：對古典 `X25519` 會印出 `Peer Temp Key: X25519, 253 bits`，而對後量子混合群組才會印出 `Negotiated TLS1.3 group: ...`，因此指令中以 `grep -E` 同時比對兩者，避免測試 `x25519` 時看到空白輸出而誤以為連線失敗。

```bash
# 驗證三份 OPENSSL_CONF 設定檔都能精準觸發目標 TLS 1.3 群組
lxc exec pqc-cli-2604 -- bash -c "
  for key in x25519 mlkem768 mlkem1024; do
    echo \"=== Check OPENSSL_CONF=/tmp/ossl_\${key}.cnf ===\"
    OPENSSL_CONF=/tmp/ossl_\${key}.cnf openssl s_client -connect $PROXY_IP:443 -tls1_3 </dev/null 2>&1 | grep -E 'Negotiated TLS1.3 group|Peer Temp Key'
  done
"
```

### 4.2 執行 `openssl s_time -new` 純握手 CPS 基準測試

現在使用 `openssl s_time -connect $PROXY_IP:443 -new -tls1_3 -time 5`，對三種群組各進行 5 秒鐘的純 TLS 1.3 完整握手壓測（`s_time` 未指定 `-www` 時僅做 TLS 握手而不傳送 HTTP 負載，最能隔離出密碼學運算成本；加上 `-new` 則確保每次都是全新金鑰交換）。

```bash
# 執行純 TLS 1.3 完整握手 CPS 基準測試（-new 強制不重用 Session，各測 5 秒）
lxc exec pqc-cli-2604 -- bash -c "
  for key in x25519 mlkem768 mlkem1024; do
    echo \"=== openssl s_time -new [\${key}] ===\"
    OPENSSL_CONF=/tmp/ossl_\${key}.cnf openssl s_time -connect $PROXY_IP:443 -new -tls1_3 -time 5 2>&1 | grep -E 'connections in|connections/user sec|Now timing'
  done
"
```

如果想對照 `-reuse` 參數的實際行為，可以補跑一輪將 `-new` 換成 `-reuse` 的指令。需誠實說明的是：在 TLS 1.3 下，`openssl s_time -reuse` 若未加上 `-www /` 讀取伺服器於握手後發送的 `NewSessionTicket`，不會真正觸發 Session Resumption，因此測得 CPS（約 `2,575.87`）會與 `-new`（約 `2,561.64`）相近；工作階段復用或長連線攤提效果建議直接看 `4.3` 節的 `ab -k` 實測。

```bash
# [補充對照] 使用 -reuse 觀察 TLS 1.3 Session Resumption 下 X25519MLKEM768 的 CPS 表現
lxc exec pqc-cli-2604 -- bash -c "
  OPENSSL_CONF=/tmp/ossl_mlkem768.cnf openssl s_time -connect $PROXY_IP:443 -reuse -tls1_3 -time 5 2>&1 | grep -E 'connections in|connections/user sec|Now timing'
"
```

### 4.3 安裝並執行 `ab`（`apache2-utils`，`Main`）併發 HTTPS 壓測

接著測試完整「`pqc-cli-2604` → `pqc-proxy-2604`（Nginx TLS 1.3 卸載）→ `pqc-app-2404`（HTTP 後端）」端到端併發請求表現。在 `pqc-cli-2604` 安裝 Canonical `Main` 倉庫的 `apache2-utils`（內含 `ab` 工具），並先用 `ldd` 確認 `ab` 確實動態連結系統 `libssl.so.3`（因此同樣會遵循 `OPENSSL_CONF` 的 `Groups` 設定）。

```bash
# 在 pqc-cli-2604 安裝 apache2-utils（Main）並確認 ab 連結 libssl.so.3
lxc exec pqc-cli-2604 -- bash -c '
  DEBIAN_FRONTEND=noninteractive apt-get install -y apache2-utils
  ab -V | head -n 2
  ldd "$(command -v ab)" | grep -E "libssl|libcrypto"
'
```

首先在不加 `-k`（停用 HTTP Keep-Alive，每筆請求都重新做一次 TCP + TLS 1.3 完整握手）的條件下，以 `ab -n 300 -c 10` 對三種群組各打 300 筆請求（10 條併發連線），觀察端到端 `Requests per second` 與 `Time per request` 差異：

> [!TIP]
> **關於 `ab` 的 `-f` 與 `-Z` 參數**：較早編譯的 `ab` 參數檢查清單有時不認得 `-f TLS1.3` 或無法用 `-Z` 指定 TLS 1.3 Ciphersuite；直接省略 `-f` 與 `-Z`、透過 `OPENSSL_CONF` 交由系統 `libssl.so.3` 控制 `MinProtocol = TLSv1.3` 與 `Groups`，是最穩定且零相容誤差的做法。

```bash
# 使用 ab（無 -k，每筆請求強制完整 TLS 握手）對比三種群組的端到端吞吐量
lxc exec pqc-cli-2604 -- bash -c "
  for key in x25519 mlkem768 mlkem1024; do
    echo \"=== ab -n 300 -c 10 (無 Keep-Alive) [\${key}] ===\"
    OPENSSL_CONF=/tmp/ossl_\${key}.cnf ab -n 300 -c 10 -q https://$PROXY_IP/ 2>&1 | grep -E 'SSL/TLS Protocol|Requests per second|Time per request|Failed requests'
  done
"
```

接著對 `X25519MLKEM768` 加上 `-k`（開啟 HTTP Keep-Alive 長連線），對照真實網頁或內部微服務啟用 Keep-Alive 連線池之後，PQC 握手成本被攤提掉的實際吞吐提升幅度。

```bash
# 對照組：在 X25519MLKEM768 下開啟 -k（HTTP Keep-Alive 長連線）觀察吞吐變化
lxc exec pqc-cli-2604 -- bash -c "
  echo '=== ab -n 1000 -c 10 -k (Keep-Alive 開啟) [mlkem768] ==='
  OPENSSL_CONF=/tmp/ossl_mlkem768.cnf ab -n 1000 -c 10 -k -q https://$PROXY_IP/ 2>&1 | grep -E 'SSL/TLS Protocol|Requests per second|Time per request|Failed requests'
"
```

> [!NOTE]
> **關於 `ab -c 10` 短連線壓測與後端 `listen backlog=5` 的判讀提醒**：  
> 本實測中的舊版後端 `pqc-app-2404` 使用 Python `ThreadingHTTPServer`，其預設 TCP listen backlog 僅為 **`5`**。在 `ab -n 300 -c 10`（無 `-k`）短連線壓測下，瞬間併發極易造成後端 SYN 佇列溢位並觸發約 **1 秒的 TCP SYN 重傳**（Nginx `pqc_proxy_access.log` 可觀察到 `rt=1.02s`），導致單組 `ab` RPS 受後端影響而不如預期排序（例如 `X25519` 與 `X25519MLKEM768` 落在 `273–277 RPS`，而純握手較慢、連線請求較分散的 `SecP384r1MLKEM1024` 反而測得 `720.47 RPS`）。因此，**純密碼學握手成本請以 `4.2` 節 `openssl s_time -new` 數據為準**，`ab` 則用以觀察含後端的端到端長連線 `ab -k` 吞吐提升效果。

### 4.4 選用高併發壓測補充（`wrk`，`Universe`）

> [!NOTE]
> **Canonical `Universe` 選用步驟**：`ab` 為單執行緒架構，在多核心 Staging 環境測試高併發長連線（Keep-Alive）時容易先卡在壓測端本身的單核瓶頸；若需要在高規格環境壓測數百條併發連線，可改用 Canonical `Universe` 倉庫的 **`wrk`**。若政策僅限 `Main`，請直接使用上節 `openssl s_time` 與 `ab` 結果即可。

```bash
# [選用 Universe] 安裝多執行緒壓測工具 wrk，對 PQC 反向代理執行 5 秒高併發測試
lxc exec pqc-cli-2604 -- bash -c "
  DEBIAN_FRONTEND=noninteractive apt-get install -y wrk
  OPENSSL_CONF=/tmp/ossl_mlkem768.cnf wrk -t2 -c20 -d5s https://$PROXY_IP/
"
```

### 4.5 實測數據紀錄與判讀對照表

以下為 `demo-ubuntu`（`Ubuntu 26.04.1 LTS` + `LXD 6.10.3 LTS`）實機測試輸出的實測數據紀錄與判讀對照表：

| 測試群組 | 安全等級 | ClientHello 封包特性 | `openssl s_time -new`（user CPS） | `ab -n 300 -c 10`（無 `-k` RPS） | `ab -k`（Keep-Alive RPS） | 備註 |
| :--- | :--- | :--- | :---: | :---: | :---: | :--- |
| **`X25519`** | 古典基準（不抗量子） | 單一封包（實測 `226` B） | `3,450.86` | `273.79` | — | 短連線受後端 `ThreadingHTTPServer` 預設 `backlog=5` 觸發 SYN 重傳（`rt≈1.02s`）拖累 |
| **`X25519MLKEM768`** | NIST Level 3（商業首選） | **MTU 1400 下拆為 2 段**（實測 `1,402` B） | `2,561.64` | `276.62` | `955.98` | 無 `-k` 同受後端 `backlog=5` 影響；開啟 `-k` 後吞吐提升至 `955.98` RPS |
| **`SecP384r1MLKEM1024`** | CNSA 2.0 Level 5（極高機敏） | **MTU 1500 下亦會分段** | `1,192.86` | `720.47` | — | 因純握手較慢使後端壓力較分散、較少撞到 `backlog=5` 溢位；純握手比較請以 `s_time -new` 為準 |

> **企業容量規劃判斷原則**：在單純以 `X25519MLKEM768` 取代 `X25519` 時，TLS 握手本身的 CPU 延遲與頻寬開銷雖然會上升，但**真正決定應用體驗的關鍵在於有沒有開妥 Keep-Alive 與 TLS Session Resumption**。只要長連線與會話恢復正常運作，反代層多數時候幾乎感受不到延遲上升；只有遇到「每次連線都不重用的短連線 API 暴衝（例如無連線池的 Webhook 或爬蟲）」時，才需要依據 `s_time -new` 與無 `-k` 的壓測比例擴充 `nginx` 的 `worker_processes` 與 vCPU 核數。

---

## 第 5 章：實驗後環境清除

完成第 1 至第 4 章所有實測與終端輸出收集後，回到 **Ubuntu Desktop 宿主機** 強制刪除三座測試容器（連同內部服務與 `clean-base` 快照一併釋放），並再次以 `lxc list pqc-` 確認實驗容器已完全清空。

```bash
# 強制刪除三座實驗容器並確認 pqc- 容器清單已清空
lxc delete --force pqc-app-2404 pqc-proxy-2604 pqc-cli-2604
lxc list pqc-
```

---

## 第 6 章：實機驗證日誌歸檔區

> [!NOTE]
> **實測狀態：已實測通過（2026-12-12，獨立潔淨室盲測驗收，略過選用 Universe 3.3 與 4.4）**  
> 以下完整收錄來自實測環境 **`demo-ubuntu`**（**Ubuntu 26.04.1 LTS + LXD 6.10.3 LTS**、`default` project，執行日期：**2026-12-12**）獨立潔淨室盲測之**完整逐字終端輸出**。

### 6.1 第 1 章：三容器拓樸建置與 `APP_IP` / `PROXY_IP` 就緒輸出

- **執行日期**：2026-12-12
- **宿主機／LXD 版本**：`demo-ubuntu`（`Ubuntu 26.04.1 LTS` + `LXD 6.10.3 LTS`、`default` project）
- **終端輸出**：

```text
2026-12-12
demo-ubuntu
PRETTY_NAME="Ubuntu 26.04.1 LTS"
Client version: 6.10.3 LTS
Server version: 6.10.3 LTS
Launching pqc-app-2404
Launching pqc-proxy-2604
Launching pqc-cli-2604
status: done
status: done
......status: done
+----------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
|      NAME      |  STATE  |        IPV4         |                     IPV6                      |   TYPE    | SNAPSHOTS |
+----------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
| pqc-app-2404   | RUNNING | 10.28.93.93 (eth0)  | fd42:e001:314f:f19d:216:3eff:fe7d:ab64 (eth0) | CONTAINER | 1         |
+----------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
| pqc-cli-2604   | RUNNING | 10.28.93.239 (eth0) | fd42:e001:314f:f19d:216:3eff:fe62:a869 (eth0) | CONTAINER | 1         |
+----------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
| pqc-proxy-2604 | RUNNING | 10.28.93.11 (eth0)  | fd42:e001:314f:f19d:216:3eff:fe60:c006 (eth0) | CONTAINER | 1         |
+----------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
pqc-app-2404   IPv4 (APP_IP)   = 10.28.93.93
pqc-proxy-2604 IPv4 (PROXY_IP) = 10.28.93.11
```

### 6.2 第 2 章：MTU 1400 限縮、`tcpdump` 封包分段對比與還原 MTU 1500 輸出

- **執行日期**：2026-12-12
- **終端輸出**：

```text
=== 2.1 pqc-app-2404 OS/OpenSSL/Python3 ===
PRETTY_NAME="Ubuntu 24.04.5 LTS"
OpenSSL 3.0.13 30 Jan 2024 (Library: OpenSSL 3.0.13 30 Jan 2024)
Python 3.12.3
=== 2.1 pqc-app-2404 legacy_app.py ===
LISTEN 0      5            0.0.0.0:8080      0.0.0.0:*    users:(("python3",pid=674,fd=3))         
=== 2.2 pqc-proxy-2604 nginx & ldd ===
nginx version: nginx/1.28.3 (Ubuntu)
	libssl.so.3 => /usr/lib/x86_64-linux-gnu/libssl.so.3 (0x00007dede18ef000)
	libcrypto.so.3 => /usr/lib/x86_64-linux-gnu/libcrypto.so.3 (0x00007dede1200000)
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
=== 2.2 pqc-cli-2604 curl -ski --tlsv1.3 https://10.28.93.11/ ===
HTTP/1.1 200 OK
Server: nginx/1.28.3 (Ubuntu)
Date: Sat, 12 Dec 2026 15:44:29 GMT
Content-Type: text/plain; charset=utf-8
Content-Length: 118
Connection: keep-alive
X-TLS-Protocol: TLSv1.3
X-TLS-Group: X25519MLKEM768

Backend: pqc-app-2404 (Ubuntu 24.04 LTS / HTTP :8080)
Proxied-TLS-Protocol: TLSv1.3
Proxied-TLS-Group: X25519MLKEM768
```

```text
=== 2.3 Set MTU 1400 ===
61: eth0@if62: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP mode DEFAULT group default qlen 1000
    link/ether 00:16:3e:62:a8:69 brd ff:ff:ff:ff:ff:ff link-netnsid 0
61: eth0@if62: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1400 qdisc noqueue state UP mode DEFAULT group default qlen 1000
=== 2.3 Compare non-zero payload packets ===
=== X25519 有效資料封包（TCP payload > 0） ===
reading from file /tmp/cap_x25519.pcap, link-type EN10MB (Ethernet), snapshot length 262144
15:44:46.953532 IP 10.28.93.239.48962 > 10.28.93.11.443: Flags [P.], seq 1:227, ack 1, win 64, options [nop,nop,TS val 2165401344 ecr 341073165], length 226
15:44:46.954042 IP 10.28.93.11.443 > 10.28.93.239.48962: Flags [P.], seq 1:814, ack 227, win 64, options [nop,nop,TS val 341073165 ecr 2165401344], length 813
15:44:46.954497 IP 10.28.93.239.48962 > 10.28.93.11.443: Flags [P.], seq 227:307, ack 814, win 64, options [nop,nop,TS val 2165401345 ecr 341073165], length 80
15:44:46.954549 IP 10.28.93.239.48962 > 10.28.93.11.443: Flags [P.], seq 307:331, ack 814, win 64, options [nop,nop,TS val 2165401345 ecr 341073165], length 24
15:44:46.954683 IP 10.28.93.11.443 > 10.28.93.239.48962: Flags [P.], seq 814:1085, ack 332, win 64, options [nop,nop,TS val 341073166 ecr 2165401345], length 271
15:44:46.954713 IP 10.28.93.11.443 > 10.28.93.239.48962: Flags [P.], seq 1085:1356, ack 332, win 64, options [nop,nop,TS val 341073166 ecr 2165401345], length 271
=== X25519MLKEM768 有效資料封包（TCP payload > 0） ===
reading from file /tmp/cap_mlkem768.pcap, link-type EN10MB (Ethernet), snapshot length 262144
15:44:49.102547 IP 10.28.93.239.55922 > 10.28.93.11.443: Flags [P.], seq 1:1403, ack 1, win 64, options [nop,nop,TS val 3926751644 ecr 4095582346], length 1402
15:44:49.103285 IP 10.28.93.11.443 > 10.28.93.239.55922: Flags [P.], seq 1:1889, ack 1403, win 66, options [nop,nop,TS val 4095582347 ecr 3926751644], length 1888
15:44:49.103792 IP 10.28.93.239.55922 > 10.28.93.11.443: Flags [P.], seq 1403:1483, ack 1889, win 67, options [nop,nop,TS val 3926751645 ecr 4095582347], length 80
15:44:49.103849 IP 10.28.93.239.55922 > 10.28.93.11.443: Flags [P.], seq 1483:1507, ack 1889, win 67, options [nop,nop,TS val 3926751645 ecr 4095582347], length 24
15:44:49.103953 IP 10.28.93.11.443 > 10.28.93.239.55922: Flags [P.], seq 1889:2160, ack 1508, win 66, options [nop,nop,TS val 4095582347 ecr 3926751645], length 271
15:44:49.103987 IP 10.28.93.11.443 > 10.28.93.239.55922: Flags [P.], seq 2160:2431, ack 1508, win 66, options [nop,nop,TS val 4095582347 ecr 3926751645], length 271
=== 2.3 Restore MTU 1500 ===
61: eth0@if62: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP mode DEFAULT group default qlen 1000
```

### 6.3 第 3 章：`python3`、`golang-go` 相容性與 Reverse Proxy 卸載驗證輸出

- **執行日期**：2026-12-12
- **終端輸出**：

```text
=== 3.1 python3 _ssl ldd & version ===
Python 3.14.4
_ssl path = /usr/lib/python3.14/lib-dynload/_ssl.cpython-314-x86_64-linux-gnu.so
	libssl.so.3 => /usr/lib/x86_64-linux-gnu/libssl.so.3 (0x000078ba3cc38000)
	libcrypto.so.3 => /usr/lib/x86_64-linux-gnu/libcrypto.so.3 (0x000078ba3c600000)
Python ssl.OPENSSL_VERSION = OpenSSL 3.5.5 27 Jan 2026
=== 3.1 python3 urllib.request test ===
Status: 200
Header X-TLS-Protocol: TLSv1.3
Header X-TLS-Group: X25519MLKEM768
--- Response Body ---
Backend: pqc-app-2404 (Ubuntu 24.04 LTS / HTTP :8080)
Proxied-TLS-Protocol: TLSv1.3
Proxied-TLS-Group: X25519MLKEM768
=== 3.2 golang-go ===
go version go1.26.8 linux/amd64
=== 檢查 Go 執行檔動態連結（預期無 libssl.so.3） ===
	not a dynamic executable
=== 1. Go 預設模式（Ubuntu 26.04 golang-go） ===
Go Runtime       : go1.26.8
Client CurveID   : X25519MLKEM768 (4588 = X25519MLKEM768)
Header X-TLS-Grp : X25519MLKEM768
Body:
Backend: pqc-app-2404 (Ubuntu 24.04 LTS / HTTP :8080)
Proxied-TLS-Protocol: TLSv1.3
Proxied-TLS-Group: X25519MLKEM768

=== 2. 模擬舊版 Go（GODEBUG=tlsmlkem=0，不因 OS 升級自動獲得 PQC） ===
Go Runtime       : go1.26.8
Client CurveID   : X25519 (4588 = X25519MLKEM768)
Header X-TLS-Grp : X25519
Body:
Backend: pqc-app-2404 (Ubuntu 24.04 LTS / HTTP :8080)
Proxied-TLS-Protocol: TLSv1.3
Proxied-TLS-Group: X25519

=== 3.4 Nginx pqc_proxy_access.log ===
10.28.93.239 [12/Dec/2026:15:44:29 +0000] "GET / HTTP/1.1" 200 proto=TLSv1.3 group=X25519MLKEM768 rt=0.001
10.28.93.239 [12/Dec/2026:15:45:08 +0000] "GET / HTTP/1.1" 200 proto=TLSv1.3 group=X25519MLKEM768 rt=0.001
10.28.93.239 [12/Dec/2026:15:45:26 +0000] "GET / HTTP/1.1" 200 proto=TLSv1.3 group=X25519MLKEM768 rt=0.001
10.28.93.239 [12/Dec/2026:15:45:26 +0000] "GET / HTTP/1.1" 200 proto=TLSv1.3 group=X25519 rt=0.001
```

### 6.4 第 4 章：`openssl s_time`、`ab`（及選用 `wrk`）效能基準輸出

- **執行日期**：2026-12-12
- **終端輸出**：

```text
=== 4.1 Verify OPENSSL_CONF with s_client ===
=== Check OPENSSL_CONF=/tmp/ossl_x25519.cnf ===
Peer Temp Key: X25519, 253 bits
=== Check OPENSSL_CONF=/tmp/ossl_mlkem768.cnf ===
Negotiated TLS1.3 group: X25519MLKEM768
=== Check OPENSSL_CONF=/tmp/ossl_mlkem1024.cnf ===
Negotiated TLS1.3 group: SecP384r1MLKEM1024
=== 4.2 openssl s_time -new ===
=== openssl s_time -new [x25519] ===
10042 connections in 2.91s; 3450.86 connections/user sec, bytes read 0
10042 connections in 6 real seconds, 0 bytes read per connection
=== openssl s_time -new [mlkem768] ===
8146 connections in 3.18s; 2561.64 connections/user sec, bytes read 0
8146 connections in 6 real seconds, 0 bytes read per connection
=== openssl s_time -new [mlkem1024] ===
3674 connections in 3.08s; 1192.86 connections/user sec, bytes read 0
3674 connections in 6 real seconds, 0 bytes read per connection
=== 4.2 openssl s_time -reuse [mlkem768] ===
Now timing with session id reuse.
8114 connections in 3.15s; 2575.87 connections/user sec, bytes read 0
8114 connections in 6 real seconds, 0 bytes read per connection
=== 4.3 ab -n 300 -c 10 (no Keep-Alive) ===
=== ab -n 300 -c 10 (無 Keep-Alive) [x25519] ===
SSL/TLS Protocol:       TLSv1.3,TLS_AES_256_GCM_SHA384,256,256
Failed requests:        0
Requests per second:    273.79 [#/sec] (mean)
=== ab -n 300 -c 10 (無 Keep-Alive) [mlkem768] ===
SSL/TLS Protocol:       TLSv1.3,TLS_AES_256_GCM_SHA384,256,256
Failed requests:        0
Requests per second:    276.62 [#/sec] (mean)
=== ab -n 300 -c 10 (無 Keep-Alive) [mlkem1024] ===
SSL/TLS Protocol:       TLSv1.3,TLS_AES_256_GCM_SHA384,256,256
Failed requests:        0
Requests per second:    720.47 [#/sec] (mean)
=== 4.3 ab -n 1000 -c 10 -k (Keep-Alive) [mlkem768] ===
SSL/TLS Protocol:       TLSv1.3,TLS_AES_256_GCM_SHA384,256,256
Failed requests:        0
Requests per second:    955.98 [#/sec] (mean)
```

### 6.5 第 5 章：實驗後環境清除輸出

- **執行日期**：2026-12-12
- **終端輸出**：

```text
=== 5. Cleanup (lxc list pqc-) ===
+------+-------+------+------+------+-----------+
| NAME | STATE | IPV4 | IPV6 | TYPE | SNAPSHOTS |
+------+-------+------+------+------+-----------+
```
