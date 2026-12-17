# 08｜組合 B：Ubuntu 26.04 原生純後量子 `ML-DSA-65`／`ML-DSA-87` 雙層 PKI、CRL／OCSP 膨脹壓測與雙根過渡策略

> **適用環境**：Ubuntu Desktop（宿主機）＋ LXD（2 台 `ubuntu:26.04` 隔離容器：`pqc-pki-2604` 與 `pqc-cli-2604`）  
> **使用軟體來源**：`openssl` `3.5.5`（`Main`）、`nginx` `1.28.3`（`Main`），零第三方軟體源；另誠實註記 `easy-rsa` `3.2.5` 位於 `Universe`（僅供古典 RSA／ECDSA PKI 對照），而 **`dogtag-pki` 於 Ubuntu 26.04 官方倉庫已未收錄**  
> **關聯總指南**：[`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md)｜關聯指南：[`03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md`](03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md)、[`06_PKCS11_HSM_PRIVATE_KEY_PROTECTION.md`](06_PKCS11_HSM_PRIVATE_KEY_PROTECTION.md)、[`07_COMBO_A_ACME_AUTO_ROTATION_HYBRID_TLS.md`](07_COMBO_A_ACME_AUTO_ROTATION_HYBRID_TLS.md)

這份實戰指南會帶你在兩座乾淨的 **Ubuntu 26.04 LTS（Resolute Raccoon）** 容器之間，建置企業 PQC 導入策略中的**組合 B（Pure PQC PKI Validation，純後量子雙層 PKI 與體積膨脹壓測）**：完全使用 Ubuntu 26.04 `Main` 倉庫原生提供的 **OpenSSL `3.5.5`** 與 **Nginx `1.28.3`**，從頭建立一組對照組（`ECDSA P-256` 雙層 CA）與一組純後量子雙層 CA（**`ML-DSA-87` Root CA → `ML-DSA-65` Issuing CA**），實機量測金鑰、憑證鏈、**1 筆 vs 1,000 筆撤銷 CRL（Certificate Revocation List，憑證撤銷清冊）** 以及 **OCSP（Online Certificate Status Protocol，線上憑證狀態協定）** 的 DER 位元組膨脹效應；最後於 Nginx `1.28.3` 實作 **`:8443` 純後量子站台** 與 **`:443` 雙根／雙憑證動態過渡站台**，並釐清 2031 年全面遷移至純後量子數位簽章前的企業架構選型邊界。

---

## 架構總覽與學習目標

本篇在宿主機的 LXD `lxdbr0` 虛擬橋接網路上部署 **`pqc-pki-2604`（雙軌 CA 簽發中心、OCSP Responder 與 Nginx 雙站台）** 與 **`pqc-cli-2604`（壓測與驗證用戶端）**，在同一套網路拓樸中對比古典 `ECDSA P-256` 與純後量子 `ML-DSA` 的簽章、撤銷與 TLS 1.3 雙根過渡行為：

```mermaid
flowchart LR
    Host["Ubuntu Desktop 宿主機 (lxc CLI / LXD)"]
    Bridge["lxdbr0 虛擬橋接網路 (/etc/hosts 互通)"]

    subgraph PKI["pqc-pki-2604 (Ubuntu 26.04 — PKI 與 Web 伺服器)"]
        MLROOT["ML-DSA-87 Root CA (Level 5)"]
        MLINT["ML-DSA-65 Issuing CA (Level 3)"]
        ECROOT["ECDSA P-256 對照 Root → Issuing CA"]
        OCSP["OpenSSL OCSP Responder (:8888)<br/>無 -rmd / 對照 -resp_no_certs"]
        CRL["CRL 壓測檔 (1 筆 vs 1,000 筆 DER)"]
        NGX8443["Nginx 1.28.3 (:8443)<br/>純 ML-DSA-65 + X25519MLKEM768:MLKEM1024"]
        NGX443["Nginx 1.28.3 (:443)<br/>ECDSA P-256 + ML-DSA-65 雙憑證過渡"]

        MLROOT -- "簽發中繼憑證 (default_md = default)" --> MLINT
        MLINT -- "簽發葉片與 OCSP 憑證" --> OCSP
        MLINT -- "產生 CRL (gencrl)" --> CRL
        MLINT --> NGX8443
        MLINT --> NGX443
        ECROOT --> NGX443
    end

    subgraph CLI["pqc-cli-2604 (Ubuntu 26.04 — 驗證與壓測用戶端)"]
        SCLIENT["openssl s_client<br/>(-sigalgs mldsa65 / ecdsa_secp256r1_sha256)"]
        OCSPCLI["openssl ocsp 查詢 & DER 體積量測"]
        PKEY["openssl pkeyutl -sign / -verify 實測"]
    end

    Host --> Bridge
    Bridge --> PKI
    Bridge --> CLI
    OCSPCLI -- "HTTP :8888 OCSP 查詢" --> OCSP
    SCLIENT -- "TLS 1.3 :8443 純後量子握手" --> NGX8443
    SCLIENT -- "TLS 1.3 :443 雙根動態選證握手" --> NGX443
```

### 學習目標

完成本指南後，你將能夠：
- 在 LXD 建置 `pqc-pki-2604` 與 `pqc-cli-2604` 雙容器隔離沙盒、建立 `clean-base` 快照並完成 `/etc/hosts` 互通，盤點 Ubuntu 26.04 `Main` 倉庫（`openssl` `3.5.5`、`nginx` `1.28.3`）與 `Universe` 邊界（`easy-rsa` `3.2.5`、`dogtag-pki` 已未收錄）。
- 正確編寫相容純後量子與古典演算法的 `ca.cnf`（`[ CA_default ]` 設 `default_md = default`、而 `[ req ]` 省略不設 `default_md`），建置 **`ML-DSA-87` Root CA → `ML-DSA-65` Issuing CA** 雙層信任鏈與 **`ECDSA P-256`** 對照組，並量測公私鑰、單張憑證與完整憑證鏈的 DER 位元組差距。
- 執行 **1 筆撤銷 vs 1,000 筆大量撤銷** 的 CRL DER 體積壓測，並操作 `openssl ocsp`（避開 `-rmd sha256` 地雷，實測預設內嵌 Responder 憑證與 `-resp_no_certs` 的膨脹差異）。
- 在 Nginx `1.28.3` 上同時驗證 **`:8443` 純 `ML-DSA-65` ＋ `X25519MLKEM768:MLKEM1024` 站台** 與 **`:443` `ECDSA` ＋ `ML-DSA-65` 雙憑證動態選證**，並驗證以 `openssl pkeyutl -sign`（而非 `dgst -sign`）對純 `ML-DSA` 進行單次簽章。
- 比較 OpenSSL CLI 實驗室、組合 A（OpenBao ACME）與企業級 PKI 平台的定位差異，產出務實的 2031 雙軌遷移建議。

---

## 核心觀念先備：組合 B 的四個關鍵原理與設計取捨

在動手建置雙層 CA 之前，先用白話釐清組合 B 最容易混淆的四個底層原理：

> **白話一句話（為什麼純 `ML-DSA` 在 `[ CA_default ]` 須設 `default_md = default`，而 `[ req ]` 卻不能寫 `default_md = default`？）**：  
> 傳統 RSA 或 ECDSA 簽章分成兩步：「先把文件用 SHA-256 壓縮成 32 bytes 摘要，再拿私鑰對摘要蓋章」。但 **ML-DSA（FIPS 204）** 屬於**原生單次簽章（Pure / One-shot）**架構，演算法內部已經綁定專屬的 SHAKE256 雜湊與訊息編碼邏輯，不允許外部強行塞入傳統 SHA-256 摘要。在 OpenSSL `3.5.5` 中，`openssl ca`（`[ CA_default ]`）必須設定 **`default_md = default`**，代表「交由金鑰演算法自己決定預設簽章方式（對 ML-DSA 傳入 `NULL` 雜湊，對 ECDSA 則自動套用 SHA-256）」；但 **`openssl req`（`[ req ]`）並不認識 `default` 關鍵字**，若在 `[ req ]` 寫死 `default_md = default`，`openssl req` 簽發 ECDSA 時會把 `"default"` 當成演算法名稱而報錯 `Algorithm (default : 0) unsupported`。因此最穩妥的共通寫法是：**`[ CA_default ]` 保留 `default_md = default`，`[ req ]` 省略不填 `default_md`**。

> **白話一句話（為什麼單筆 CRL 與 OCSP 回應會膨脹 10–25 倍，但 1,000 筆撤銷的 CRL 只多出固定約 3.3 KB 簽章？）**：  
> 一張古典 `ECDSA P-256` 簽章只有約 **64–72 bytes**，因此只撤銷 1 筆憑證的 CRL 或單筆 OCSP 回應總體積不到 400 bytes；換成 `ML-DSA-65` 後，**光是一顆簽章本體就固定佔用約 3,309 bytes**，如果 OCSP 回應又內嵌一張約 5 KB 的 Responder 憑證（含 `ML-DSA-65` 公鑰與上一層簽章），單次網路傳輸就會暴增 10 到 25 倍。相反地，當 CRL 清冊塞進 **1,000 筆撤銷序號與日期** 時，清冊清單本體已經佔去數十 KB，而整份 CRL **依然只在最末端蓋一顆約 3.3 KB 的簽章**——這代表「高撤銷量環境下，CRL 總體積只多出固定簽章開銷，反而是高頻率單筆 OCSP 與憑證鏈握手傳輸會承受最大膨脹衝擊」。

> **白話一句話（為什麼說 OpenSSL CLI 只是「實驗室壓測工具」，不能直接當成企業正式 CA？）**：  
> `openssl ca` 與 `openssl ocsp` 就像「手搖精密磅秤」，非常適合在零第三方依賴的隔離實驗室裡精確量測演算法相容性與位元組膨脹；但它**沒有 ACME／REST 自動續約 API、沒有多節點高可用（HA）資料庫、沒有權限審批工作流，也不具備內建防重放與並行鎖定機制**。正式環境仍須交給組合 A（OpenBao）或企業級 PKI 平台承擔自動化與治理職責。

> **白話一句話（什麼是「雙根並行過渡（Dual-Root / Dual-Cert Transition）」？）**：  
> 在 2031 年全面停用古典簽章之前，企業不可能要求所有老舊手機、IoT 設備與銀行客戶端在一夜之間全部升級認得 `ML-DSA` 根憑證。**雙根並行過渡**的做法是：伺服器同時掛載「傳統 `ECDSA P-256` 憑證鏈」與「純後量子 `ML-DSA-65` 憑證鏈」兩張身分證；當新世代支援後量子的用戶端來敲門（`ClientHello` 的 `signature_algorithms` 帶有 `mldsa65`），Nginx 就自動遞出 `ML-DSA-65` 憑證；當舊用戶端來連線，Nginx 則動態遞出 `ECDSA P-256` 憑證，讓新舊兩代系統在同一個 `:443` 埠位上無痛共存。

---

## 第 1 章：建置 `pqc-pki-2604` 與 `pqc-cli-2604` 雙容器沙盒與原生素質盤點

本章所有指令皆在 **Ubuntu Desktop 宿主機** 執行。若尚未初始化 LXD，請先參考 [`01_LXD_SANDBOX_AND_PQC_READINESS.md`](01_LXD_SANDBOX_AND_PQC_READINESS.md) 完成 `lxd init --minimal`。

### 1.1 確認 LXD Project 與啟動雙容器

先確認目前作用的 LXD Project（通常為 `default`），接著從 Canonical 官方 `ubuntu:26.04` 映像檔啟動 `pqc-pki-2604`（CA／OCSP／Nginx 伺服器）與 `pqc-cli-2604`（驗證與壓測用戶端）。

```bash
# 確認當前 LXD Project 並啟動 Ubuntu 26.04 雙容器沙盒
lxc project list
lxc launch ubuntu:26.04 pqc-pki-2604
lxc launch ubuntu:26.04 pqc-cli-2604
```

### 1.2 等待 `cloud-init` 就緒、建立 `clean-base` 快照與擷取 IP

等待兩座容器完成初始開機配置後，在安裝任何套件或產生金鑰前拍攝 `clean-base` 基準快照，以便隨時一秒還原重測。

```bash
# 等待 cloud-init 就緒並拍攝 clean-base 基準快照
lxc exec pqc-pki-2604 -- cloud-init status --wait
lxc exec pqc-cli-2604 -- cloud-init status --wait
lxc snapshot pqc-pki-2604 clean-base
lxc snapshot pqc-cli-2604 clean-base
```

使用 `lxc list pqc-` 前綴過濾確認雙容器皆為 `RUNNING` 且各有 `1` 份快照，同時擷取雙容器 IPv4 位址存入宿主機變數。

```bash
# 以 pqc- 前綴過濾檢視狀態並擷取 IPv4
lxc list pqc-
PKI_IP=$(lxc list pqc-pki-2604 -c 4 --format csv | awk '{print $1}')
CLI_IP=$(lxc list pqc-cli-2604 -c 4 --format csv | awk '{print $1}')
echo "pqc-pki-2604 IPv4 = $PKI_IP"
echo "pqc-cli-2604 IPv4 = $CLI_IP"
```

### 1.3 設定雙容器 `/etc/hosts` 互通並驗證網路

因為我們的實驗憑證 SAN（Subject Alternative Name，主體別名）與 OCSP URL 會使用統一的內網網域 `pki.pqc.internal`，因此必須將雙容器的 `/etc/hosts` 寫入對應解析並測試 `ping` 連通性。

```bash
# 寫入雙向 /etc/hosts 並驗證內網名稱解析互通
for c in pqc-pki-2604 pqc-cli-2604; do
  lxc exec "$c" -- bash -c "
    sed -i '/pqc\.internal/d' /etc/hosts
    printf '%s\tpki.pqc.internal\n%s\tcli.pqc.internal\n' '$PKI_IP' '$CLI_IP' >> /etc/hosts
  "
done
lxc exec pqc-cli-2604 -- ping -c 2 pki.pqc.internal
lxc exec pqc-pki-2604 -- ping -c 2 cli.pqc.internal
```

### 1.4 查驗 Canonical 軟體來源與版本現況

在正式建立 CA 前，先在 `pqc-pki-2604` 更新套件索引並查驗相關套件在 Ubuntu 26.04 官方倉庫的實際版本與區段（`Main` vs `Universe`），誠實釐清每個套件的維護來源與存在狀態：

- `openssl`（`3.5.5`）與 `nginx`（`1.28.3`）：位於 `Main` 倉庫，享有 Canonical 完整安全維護與原生 FIPS 203／204 支援。
- `easy-rsa`（`3.2.5`）：位於 `Universe` 倉庫，其設定範本與腳本主要為傳統 RSA／ECDSA 設計，本指南僅作古典參考說明，核心實驗全面使用 `Main` 倉庫的 `openssl`。
- `dogtag-pki`：**於 Ubuntu 26.04（Resolute）官方倉庫已未收錄**（查詢時會顯示無可安裝候選版本），無法直接透過 `apt` 部署。

```bash
# 查驗 openssl、nginx、easy-rsa 與 dogtag-pki 在 Ubuntu 26.04 倉庫的來源與版本
lxc exec pqc-pki-2604 -- bash -c '
  apt-get update -qq
  openssl version
  apt-cache policy openssl nginx easy-rsa dogtag-pki
'
```

### 1.5 盤點 OpenSSL `3.5.5` 原生 `ML-DSA` 簽章演算法與 TLS 群組

確認 `pqc-pki-2604` 與 `pqc-cli-2604` 的 OpenSSL `3.5.5` 皆已原生註冊 `ML-DSA-44`、`ML-DSA-65`、`ML-DSA-87` 簽章演算法，以及 `X25519MLKEM768`、`MLKEM1024`、`SecP384r1MLKEM1024` 等 TLS 1.3 金鑰交換群組。

```bash
# 盤點原生 ML-DSA 簽章演算法與 PQC TLS 1.3 群組
lxc exec pqc-pki-2604 -- bash -c '
  echo "=== Signature Algorithms (ML-DSA) ==="
  openssl list -signature-algorithms | grep -iE "ML-DSA|mldsa"
  echo "=== TLS Groups (ML-KEM / Hybrid) ==="
  openssl list -tls-groups | grep -iE "MLKEM|X25519|prime256v1"
'
```

---

## 第 2 章：雙層 CA 建置（`ECDSA P-256` 對照組 vs 純後量子 `ML-DSA-87` → `ML-DSA-65`）與體積量測

為了精確量化「從古典遷移到純後量子 PKI 究竟膨脹多少位元組」，本章我們在 `pqc-pki-2604` 建立結構完全對稱的兩套雙層 PKI：
1. **對照組（古典）**：`ECDSA P-256` Root CA → `ECDSA P-256` Issuing CA → 簽發 Nginx 伺服器憑證與 OCSP Responder 憑證。
2. **實驗組（純後量子）**：`ML-DSA-87`（NIST Level 5 / CNSA 2.0）Root CA → `ML-DSA-65`（NIST Level 3）Issuing CA → 簽發 Nginx 伺服器憑證、OCSP Responder 憑證與 1 張待撤銷測試憑證。

> [!TIP]
> **為何 Root CA 選 `ML-DSA-87`、Issuing CA 與葉片憑證選 `ML-DSA-65`？**  
> 根憑證（Root CA）效期動輒 10–20 年且極少在 TLS 握手中重複傳輸（用戶端預先信任安裝），採用最高強度的 **Level 5（`ML-DSA-87`）** 可最大化長期防禦；而中繼憑證（Issuing CA）與葉片憑證（Leaf）每次 TLS 握手與 OCSP 回應都必須在網路上傳遞，採用主流商業平衡的 **Level 3（`ML-DSA-65`）** 能在合規強度與頻寬開銷之間取得最佳平衡。

### 2.1 規劃 PKI 目錄樹與核心 `ca.cnf`（關鍵：`default_md = default`）

先建立統一的目錄結構 `/root/pqc-pki/{ecdsa,mldsa}/{root,int}` 與自動化輔助產生 `ca.cnf` 的腳本邏輯。請特別注意設定檔內 `[ CA_default ]` 須設 **`default_md = default`**，而 `[ req ]` 區塊則**省略不寫 `default_md`**——這是讓 `openssl ca` 與 `openssl req` 在 OpenSSL `3.5.5` 下同時相容 `ML-DSA` 與 `ECDSA` 的關鍵寫法。

```bash
# 在 pqc-pki-2604 建立對稱的雙層 CA 目錄結構與初始資料庫檔案
lxc exec pqc-pki-2604 -- bash -c '
  rm -rf /root/pqc-pki
  for fam in ecdsa mldsa; do
    for tier in root int; do
      BASE="/root/pqc-pki/$fam/$tier"
      mkdir -p "$BASE"/{certs,crl,newcerts,private}
      chmod 700 "$BASE/private"
      : > "$BASE/index.txt"
      echo "unique_subject = no" > "$BASE/index.txt.attr"
      echo "1000" > "$BASE/serial"
      echo "1000" > "$BASE/crlnumber"
    done
  done
  ls -la /root/pqc-pki/mldsa/
'
```

接著為兩套雙層 CA 產生各自對應路徑的 `ca.cnf`。每一層的 `ca.cnf` 都清楚定義：
- `[ CA_default ]`：設定 **`default_md = default`**，讓 `openssl ca` 依各金鑰演算法自動選取預設簽章模式；`[ req ]` 則省略 `default_md`，避免 `openssl req` 簽發 `ECDSA` 時誤將 `default` 當作雜湊演算法名稱而失敗。
- `[ v3_ca ]`（Root CA）、`[ v3_intermediate_ca ]`（Issuing CA，帶 `pathlen:0`）、`[ server_cert ]`（帶 `SAN=DNS:pki.pqc.internal,IP:...`）、`[ ocsp_cert ]`（帶 `extendedKeyUsage = OCSPSigning` 與 `noCheck`）及 `[ crl_ext ]`（CRL 延伸欄位）。

```bash
# 在 pqc-pki-2604 產生通用的 ca.cnf 範本並套用至 ecdsa / mldsa 的 root 與 int
lxc exec pqc-pki-2604 -- env PKI_IP="$PKI_IP" bash << 'EOS'
for fam in ecdsa mldsa; do
  for tier in root int; do
    BASE="/root/pqc-pki/$fam/$tier"
    cat > "$BASE/ca.cnf" << EOF
[ ca ]
default_ca = CA_default

[ CA_default ]
dir               = $BASE
certs             = \$dir/certs
crl_dir           = \$dir/crl
new_certs_dir     = \$dir/newcerts
database          = \$dir/index.txt
serial            = \$dir/serial
crlnumber         = \$dir/crlnumber
crl               = \$dir/crl/ca.crl.pem
private_key       = \$dir/private/ca.key
certificate       = \$dir/certs/ca.crt
default_days      = 365
default_crl_days  = 30
default_md        = default
preserve          = no
policy            = policy_loose
crl_extensions    = crl_ext

[ policy_loose ]
countryName             = optional
stateOrProvinceName     = optional
localityName            = optional
organizationName        = optional
organizationalUnitName  = optional
commonName              = supplied
emailAddress            = optional

[ req ]
distinguished_name  = req_distinguished_name
string_mask         = utf8only
x509_extensions     = v3_ca

[ req_distinguished_name ]
commonName          = Common Name

[ v3_ca ]
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid:always,issuer
basicConstraints       = critical, CA:true
keyUsage               = critical, digitalSignature, cRLSign, keyCertSign

[ v3_intermediate_ca ]
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid:always,issuer
basicConstraints       = critical, CA:true, pathlen:0
keyUsage               = critical, digitalSignature, cRLSign, keyCertSign

[ server_cert ]
basicConstraints       = CA:FALSE
nsCertType             = server
nsComment              = "Ubuntu 26.04 PQC Lab Server Cert"
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid,issuer:always
keyUsage               = critical, digitalSignature
extendedKeyUsage       = serverAuth
subjectAltName         = @alt_names_pki

[ ocsp_cert ]
basicConstraints       = CA:FALSE
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid,issuer
keyUsage               = critical, digitalSignature
extendedKeyUsage       = critical, OCSPSigning
noCheck                = ignored

[ crl_ext ]
authorityKeyIdentifier = keyid:always

[ alt_names_pki ]
DNS.1 = pki.pqc.internal
IP.1  = $PKI_IP
EOF
  done
done
grep -n 'default_md' /root/pqc-pki/mldsa/root/ca.cnf
EOS
```

> [!WARNING]
> **常見設定地雷提醒（`server_cert` 的 `keyUsage` 與 `[ req ]` 的 `default_md`）**：  
> 純數位簽章憑證（包含 `ECDSA` 與 `ML-DSA`）在 TLS 1.3 下僅負責驗證身分簽章，**絕對不要**在 `keyUsage` 填入僅屬 RSA 加密時代的 `keyEncipherment`。同時，在 `ca.cnf` 中只有 `[ CA_default ]` 需設定 `default_md = default`；若誤將 `default_md = default` 寫進 `[ req ]`，對 `ECDSA` 執行 `openssl req` 時會立即觸發 `inner_evp_generic_fetch:unsupported ... Algorithm (default : 0)` 錯誤。另外請留意：OpenSSL `3.5.5` 的 `openssl req`／`openssl ca` 在處理 `ML-DSA` 時會忽略額外指定的 `-sha256` 並改用原生簽章，但 `openssl ocsp -rmd sha256`（第 3.2 節）與 `openssl dgst -sha256 -sign`（第 4.4 節）則會直接回報 `Explicit digest not supported for ML-DSA operations` 而失敗。

### 2.2 建置古典對照組：`ECDSA P-256` 雙層 CA 與伺服器／OCSP 憑證

先建立古典 `ECDSA P-256`（`prime256v1`）Root CA 與 Issuing CA，再由 Issuing CA 簽發 Nginx 站台憑證（`server.crt`）與 OCSP Responder 憑證（`ocsp.crt`），最後組成伺服器端使用的 `fullchain.pem`（Leaf ＋ Issuing CA）。

```bash
# 建立古典 ECDSA P-256 雙層 CA、Server 憑證與 OCSP Responder 憑證
lxc exec pqc-pki-2604 -- bash -c '
  set -e
  ROOT=/root/pqc-pki/ecdsa/root
  INT=/root/pqc-pki/ecdsa/int

  # 1. ECDSA Root CA
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$ROOT/private/ca.key"
  openssl req -config "$ROOT/ca.cnf" -key "$ROOT/private/ca.key" -new -x509 -days 3650 \
    -extensions v3_ca -subj "/CN=Ubuntu PQC Lab ECDSA Root CA" -out "$ROOT/certs/ca.crt"

  # 2. ECDSA Issuing CA (由 Root CA 簽發)
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$INT/private/ca.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/ca.key" -new \
    -subj "/CN=Ubuntu PQC Lab ECDSA Issuing CA" -out "$INT/certs/int.csr"
  openssl ca -batch -config "$ROOT/ca.cnf" -extensions v3_intermediate_ca \
    -days 1825 -notext -in "$INT/certs/int.csr" -out "$INT/certs/ca.crt"
  cat "$INT/certs/ca.crt" "$ROOT/certs/ca.crt" > "$INT/certs/ca-chain.crt"

  # 3. ECDSA Server 憑證與 OCSP Responder 憑證
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$INT/private/server.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/server.key" -new \
    -subj "/CN=pki.pqc.internal" -out "$INT/certs/server.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions server_cert \
    -days 365 -notext -in "$INT/certs/server.csr" -out "$INT/certs/server.crt"
  cat "$INT/certs/server.crt" "$INT/certs/ca.crt" > "$INT/certs/server-fullchain.crt"

  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$INT/private/ocsp.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/ocsp.key" -new \
    -subj "/CN=ocsp-ecdsa.pqc.internal" -out "$INT/certs/ocsp.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions ocsp_cert \
    -days 365 -notext -in "$INT/certs/ocsp.csr" -out "$INT/certs/ocsp.crt"

  # 4. 加發一張待撤銷測試憑證 (供第 3 章 1 筆 CRL 與 OCSP revoked 實測)
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$INT/private/revoked-test.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/revoked-test.key" -new \
    -subj "/CN=revoked-ecdsa.pqc.internal" -out "$INT/certs/revoked-test.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions server_cert \
    -days 365 -notext -in "$INT/certs/revoked-test.csr" -out "$INT/certs/revoked-test.crt"

  openssl verify -CAfile "$INT/certs/ca-chain.crt" "$INT/certs/server.crt"
'
```

### 2.3 建置純後量子雙層 PKI：`ML-DSA-87` Root → `ML-DSA-65` Issuing

現在使用完全相同的流程與 `ca.cnf` 結構，建置純後量子雙層 CA：**`ML-DSA-87` Root CA → `ML-DSA-65` Issuing CA**，並簽發 `ML-DSA-65` Nginx 站台憑證、`ML-DSA-65` OCSP Responder 憑證，以及 1 張用於撤銷實測的測試憑證（註：OpenSSL `3.5.5` 的 `openssl req`／`openssl ca` 會自動無視 `-sha256` 並維持 `ML-DSA` 原生簽章；真正會因外部雜湊參數而拒簽的 `openssl ocsp -rmd sha256` 與 `openssl dgst -sha256 -sign` 負向驗證將分別於第 3.2 節與第 4.4 節實測）。

```bash
# 建置 ML-DSA-87 Root CA → ML-DSA-65 Issuing CA 雙層憑證鏈與測試憑證
lxc exec pqc-pki-2604 -- bash -c '
  set -e
  ROOT=/root/pqc-pki/mldsa/root
  INT=/root/pqc-pki/mldsa/int

  # 1. ML-DSA-87 Root CA 金鑰與自簽根憑證
  openssl genpkey -algorithm ML-DSA-87 -out "$ROOT/private/ca.key"
  openssl req -config "$ROOT/ca.cnf" -key "$ROOT/private/ca.key" -new -x509 -days 3650 \
    -extensions v3_ca -subj "/CN=Ubuntu PQC Lab ML-DSA-87 Root CA" -out "$ROOT/certs/ca.crt"

  # 3. ML-DSA-65 Issuing CA (由 ML-DSA-87 Root CA 簽發)
  openssl genpkey -algorithm ML-DSA-65 -out "$INT/private/ca.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/ca.key" -new \
    -subj "/CN=Ubuntu PQC Lab ML-DSA-65 Issuing CA" -out "$INT/certs/int.csr"
  openssl ca -batch -config "$ROOT/ca.cnf" -extensions v3_intermediate_ca \
    -days 1825 -notext -in "$INT/certs/int.csr" -out "$INT/certs/ca.crt"
  cat "$INT/certs/ca.crt" "$ROOT/certs/ca.crt" > "$INT/certs/ca-chain.crt"

  # 4. ML-DSA-65 Server 憑證、OCSP Responder 憑證與待撤銷測試憑證
  openssl genpkey -algorithm ML-DSA-65 -out "$INT/private/server.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/server.key" -new \
    -subj "/CN=pki.pqc.internal" -out "$INT/certs/server.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions server_cert \
    -days 365 -notext -in "$INT/certs/server.csr" -out "$INT/certs/server.crt"
  cat "$INT/certs/server.crt" "$INT/certs/ca.crt" > "$INT/certs/server-fullchain.crt"

  openssl genpkey -algorithm ML-DSA-65 -out "$INT/private/ocsp.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/ocsp.key" -new \
    -subj "/CN=ocsp-mldsa.pqc.internal" -out "$INT/certs/ocsp.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions ocsp_cert \
    -days 365 -notext -in "$INT/certs/ocsp.csr" -out "$INT/certs/ocsp.crt"

  openssl genpkey -algorithm ML-DSA-65 -out "$INT/private/revoked-test.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/revoked-test.key" -new \
    -subj "/CN=revoked-mldsa.pqc.internal" -out "$INT/certs/revoked-test.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions server_cert \
    -days 365 -notext -in "$INT/certs/revoked-test.csr" -out "$INT/certs/revoked-test.crt"

  openssl verify -CAfile "$INT/certs/ca-chain.crt" "$INT/certs/server.crt"
  openssl x509 -in "$INT/certs/server.crt" -noout -text | grep -E "Issuer:|Subject:|Public Key Algorithm:|Signature Algorithm:"
'
```

### 2.4 精確量測三者金鑰、單張憑證與完整憑證鏈（DER）位元組差異

為了排除 PEM Base64 編碼造成的 33% 膨脹誤差，我們將各演算法的**私鑰（PKCS#8 DER）**、**公鑰（SubjectPublicKeyInfo DER）**、**單張憑證（X.509 DER）**以及 **TLS 伺服器實際傳送的憑證鏈（Leaf DER ＋ Issuing CA DER）** 精確轉為 DER 二進位格式，並列出三組（`ECDSA P-256`、`ML-DSA-65`、`ML-DSA-87`）的精確位元組對照。

```bash
# 量測 ECDSA P-256、ML-DSA-65 與 ML-DSA-87 之 DER 位元組與完整憑證鏈大小
lxc exec pqc-pki-2604 -- bash -c '
  mkdir -p /tmp/pqc-size-bench
  cd /tmp/pqc-size-bench

  # 轉出 DER 格式以計算真實網路二進位負載
  openssl pkey -in /root/pqc-pki/ecdsa/int/private/server.key -outform DER -out ec_priv.der
  openssl pkey -in /root/pqc-pki/ecdsa/int/private/server.key -pubout -outform DER -out ec_pub.der
  openssl x509 -in /root/pqc-pki/ecdsa/int/certs/server.crt -outform DER -out ec_leaf.der
  openssl x509 -in /root/pqc-pki/ecdsa/int/certs/ca.crt -outform DER -out ec_int.der
  openssl x509 -in /root/pqc-pki/ecdsa/root/certs/ca.crt -outform DER -out ec_root.der

  openssl pkey -in /root/pqc-pki/mldsa/int/private/server.key -outform DER -out mldsa65_priv.der
  openssl pkey -in /root/pqc-pki/mldsa/int/private/server.key -pubout -outform DER -out mldsa65_pub.der
  openssl x509 -in /root/pqc-pki/mldsa/int/certs/server.crt -outform DER -out mldsa65_leaf.der
  openssl x509 -in /root/pqc-pki/mldsa/int/certs/ca.crt -outform DER -out mldsa65_int.der

  openssl pkey -in /root/pqc-pki/mldsa/root/private/ca.key -outform DER -out mldsa87_priv.der
  openssl pkey -in /root/pqc-pki/mldsa/root/private/ca.key -pubout -outform DER -out mldsa87_pub.der
  openssl x509 -in /root/pqc-pki/mldsa/root/certs/ca.crt -outform DER -out mldsa87_root.der

  printf "%-24s %10s %10s %12s %18s\n" "項目" "Priv(B)" "Pub(B)" "Cert_DER(B)" "TLS_Chain_DER(B)"
  EC_CHAIN=$(( $(wc -c < ec_leaf.der) + $(wc -c < ec_int.der) ))
  ML_CHAIN=$(( $(wc -c < mldsa65_leaf.der) + $(wc -c < mldsa65_int.der) ))
  printf "%-24s %10d %10d %12d %18d\n" "ECDSA P-256 (Leaf+Int)" $(wc -c < ec_priv.der) $(wc -c < ec_pub.der) $(wc -c < ec_leaf.der) $EC_CHAIN
  printf "%-24s %10d %10d %12d %18d\n" "ML-DSA-65 (Leaf/Int)" $(wc -c < mldsa65_priv.der) $(wc -c < mldsa65_pub.der) $(wc -c < mldsa65_leaf.der) $ML_CHAIN
  printf "%-24s %10d %10d %12d %18s\n" "ML-DSA-87 (Root CA)" $(wc -c < mldsa87_priv.der) $(wc -c < mldsa87_pub.der) $(wc -c < mldsa87_root.der) "N/A (Root offline)"
'
```

> [!NOTE]
> **實測觀察重點（對照 [`04_NETWORK_MTU_APP_COMPATIBILITY_BENCHMARK.md`](04_NETWORK_MTU_APP_COMPATIBILITY_BENCHMARK.md)）**：  
> 傳統乙太網路單一封包 **MTU（Maximum Transmission Unit，最大傳輸單元）** 上限為 **1,500 bytes**（扣除 TCP/IP 標頭後有效承載約 1,460 bytes）。古典 `ECDSA P-256` 兩層憑證鏈通常低於 1 KB，能在 1 個封包內傳完；但 `ML-DSA-65` 葉片憑證本身（包含公鑰與中繼簽章）與 `ML-DSA-65` 中繼憑證（包含中繼公鑰與 `ML-DSA-87` Root 簽章）相加後，僅 TLS `Certificate` 訊息就會跨越 **10+ KB**（7–9 個 TCP 封包），必須確認沿途防火牆與負載平衡器允許分段與較大的緩衝區。

---

## 第 3 章：CRL 與 OCSP 膨脹壓測（1 筆 vs 1,000 筆撤銷與 `-rmd`／`-resp_no_certs`）

許多企業在評估 PQC 時只注意到了「憑證變大」，卻忽略了日常維運中更高頻率發生的 **憑證撤銷狀態檢查（CRL 下載與 OCSP 查詢）**。本章會把 1 筆撤銷與 1,000 筆大量撤銷的真實 DER 體積攤在陽光下量測。

### 3.1 CRL 膨脹壓測：1 筆真實撤銷 vs 1,000 筆大量撤銷

先分別在 `ECDSA P-256` Issuing CA 與 `ML-DSA-65` Issuing CA 上，使用 `openssl ca -revoke` 撤銷第 2 章預先產生的 `revoked-test.crt`（1 筆撤銷），並產出對應的 **1 筆撤銷 CRL（DER）**。同時我們先備份兩者的 `index.txt` 為 `index.txt.1rev`，以便壓測 1,000 筆後能還原乾淨狀態供第 3.2 節 OCSP 實測使用。

```bash
# 撤銷 1 筆測試憑證並產出 1 筆 CRL (DER)，同時備份 index.txt.1rev
lxc exec pqc-pki-2604 -- bash -c '
  set -e
  for fam in ecdsa mldsa; do
    INT="/root/pqc-pki/$fam/int"
    openssl ca -config "$INT/ca.cnf" -revoke "$INT/certs/revoked-test.crt"
    cp "$INT/index.txt" "$INT/index.txt.1rev"
    openssl ca -config "$INT/ca.cnf" -gencrl -out "$INT/crl/crl_1.pem"
    openssl crl -in "$INT/crl/crl_1.pem" -outform DER -out "$INT/crl/crl_1.der"
  done
  ls -lh /root/pqc-pki/*/int/crl/crl_1.der
'
```

接著進行 **1,000 筆大量撤銷壓測**：我們保留既有 1 筆真實撤銷紀錄，再透過腳本於 `index.txt` 寫入 999 筆標準 OpenSSL `index.txt` 格式的撤銷紀錄（狀態 `R`、到期日、撤銷時間與原因 `keyCompromise`、唯一 16 進位序號），合計整整 1,000 筆撤銷紀錄，分別產生 `ECDSA P-256` 與 `ML-DSA-65` 的 `crl_1000.der` 並比較增幅；量測完畢後立即還原 `index.txt.1rev`。

```bash
# 模擬 1,000 筆撤銷紀錄產生 CRL (DER)，計算膨脹倍數與固定簽章差額後還原 index.txt
lxc exec pqc-pki-2604 -- bash -c '
  set -e
  for fam in ecdsa mldsa; do
    INT="/root/pqc-pki/$fam/int"
    seq 10000 10998 | awk "{printf \"R\t271214000000Z\t261214000000Z,keyCompromise\t%08X\tunknown\t/CN=crl-bench-%04d.pqc.internal\n\", \$1, \$1}" >> "$INT/index.txt"
    echo "[$fam] index.txt revoked count = $(grep -c "^R" "$INT/index.txt")"
    openssl ca -config "$INT/ca.cnf" -gencrl -out "$INT/crl/crl_1000.pem"
    openssl crl -in "$INT/crl/crl_1000.pem" -outform DER -out "$INT/crl/crl_1000.der"
    cp "$INT/index.txt.1rev" "$INT/index.txt"
  done

  EC1=$(wc -c < /root/pqc-pki/ecdsa/int/crl/crl_1.der)
  ML1=$(wc -c < /root/pqc-pki/mldsa/int/crl/crl_1.der)
  EC1K=$(wc -c < /root/pqc-pki/ecdsa/int/crl/crl_1000.der)
  ML1K=$(wc -c < /root/pqc-pki/mldsa/int/crl/crl_1000.der)

  printf "%-24s %12s %12s %12s\n" "CRL 規模" "ECDSA_DER(B)" "MLDSA65_DER(B)" "差額/倍數"
  awk -v e1="$EC1" -v m1="$ML1" -v e1k="$EC1K" -v m1k="$ML1K" "BEGIN {
    printf \"%-24s %12d %12d %+8d B (%.2fx)\n\", \"1 筆撤銷 CRL\", e1, m1, m1-e1, m1/e1;
    printf \"%-24s %12d %12d %+8d B (%.2fx)\n\", \"1,000 筆撤銷 CRL\", e1k, m1k, m1k-e1k, m1k/e1k;
  }"
'
```

你會在實測結果看見一個極具啟發性的數學規律：
- **1 筆撤銷 CRL**：由於清單內容本身極小，整份檔案幾乎被簽章與發行者欄位主導，`ML-DSA-65` CRL 會直接膨脹 **10 倍以上**。
- **1,000 筆撤銷 CRL**：1,000 筆撤銷清單條目（序號＋撤銷時間＋原因代碼）對兩個演算法來說大小完全一致，因此 `ML-DSA-65` 與 `ECDSA P-256` 的總體積差額**幾乎就等於兩者單一簽章的固定差額（約 +3.2–3.3 KB）**，整體倍數收斂至僅約 **1.1x**！這代表高撤銷量的大型企業若改採「短效期或分段 CRL」，真正需要留意的是「空 CRL / 少筆數 CRL 高頻率輪詢」而非大量條目本身的邊際成本。

### 3.2 OCSP Responder 實測與 `-rmd` 禁區驗證

接著我們實測 **OCSP（線上憑證狀態協定）**，看看每次用戶端詢問「這張憑證還有效嗎？」時，`ML-DSA-65` 帶來的封包膨脹效應。

首先在 `pqc-pki-2604` 進行一項重要的**負向參數驗證**：確認若啟動 `ML-DSA-65` OCSP Responder（或簽發回應）時錯誤傳入古典參數 **`-rmd sha256`**，OpenSSL `3.5.5` 會直接拒絕簽章；正確做法是**不指定 `-rmd`**，讓 `openssl ocsp` 傳入 `NULL` 雜湊而自動使用 `ML-DSA-65` 原生簽章機制。

```bash
# 負向驗證：確認對 ML-DSA-65 OCSP Responder 傳入 -rmd sha256 會導致回應簽章失敗
lxc exec pqc-pki-2604 -- bash -c '
  INT=/root/pqc-pki/mldsa/int
  openssl ocsp -port 18888 -nrequest 1 -index "$INT/index.txt" \
    -CA "$INT/certs/ca-chain.crt" -rsigner "$INT/certs/ocsp.crt" \
    -rkey "$INT/private/ocsp.key" -rmd sha256 >/tmp/ocsp_rmd_fail.log 2>&1 &
  PID=$!
  sleep 1
  openssl ocsp -issuer "$INT/certs/ca.crt" -cert "$INT/certs/server.crt" \
    -url http://127.0.0.1:18888 -CAfile "$INT/certs/ca-chain.crt" 2>&1 || true
  kill $PID 2>/dev/null || true
  cat /tmp/ocsp_rmd_fail.log
'
```

現在我們先把古典與後量子兩組驗證所需的憑證（Issuing CA 憑證、CA Chain、待測 Server 憑證、已撤銷憑證以及 OCSP Responder 憑證）複製到 `pqc-cli-2604` 的 `/tmp/pqc-ocsp-cli/`，模擬外部用戶端跨網路向 `pqc-pki-2604:8888` 發起查詢。

```bash
# 將查詢與驗章所需的公開憑證複製至 pqc-cli-2604（不含任何私鑰）
mkdir -p /tmp/pqc-host-stage/{ecdsa,mldsa}
for fam in ecdsa mldsa; do
  for f in ca.crt ca-chain.crt server.crt revoked-test.crt ocsp.crt; do
    lxc file pull "pqc-pki-2604/root/pqc-pki/$fam/int/certs/$f" "/tmp/pqc-host-stage/$fam/$f"
  done
done
lxc exec pqc-cli-2604 -- mkdir -p /tmp/pqc-ocsp-cli/ecdsa /tmp/pqc-ocsp-cli/mldsa
for fam in ecdsa mldsa; do
  for f in ca.crt ca-chain.crt server.crt revoked-test.crt ocsp.crt; do
    lxc file push "/tmp/pqc-host-stage/$fam/$f" "pqc-cli-2604/tmp/pqc-ocsp-cli/$fam/$f"
  done
done
```

### 3.3 量測 `ECDSA P-256` vs `ML-DSA-65`（預設 vs `-resp_no_certs`）OCSP 回應膨脹倍數

接下來我們依序在 `pqc-pki-2604` 的 `:8888` 啟動三種模式的 OCSP Responder（每種模式處理完驗證請求後隨即優雅切換），由 `pqc-cli-2604` 透過 HTTP 查詢 **`server.crt`（預期 `good`）** 與 **`revoked-test.crt`（預期 `revoked`）**，並將回傳的二進位 OCSP 回應存為 DER 檔案進行精確比較：
1. **基準組**：`ECDSA P-256` OCSP Responder（預設內嵌 Responder 憑證）。
2. **實驗組 1**：`ML-DSA-65` OCSP Responder（**預設**，回應內嵌完整 `ML-DSA-65` Responder 憑證與簽章）。
3. **實驗組 2**：`ML-DSA-65` OCSP Responder（加上 **`-resp_no_certs`**，省去內嵌 Responder 憑證，僅保留簽章與回應主體；用戶端以預先快取的 `-VAfile ocsp.crt` 進行驗章）。

先在 `pqc-pki-2604` 啟動**基準組（`ECDSA P-256`）** Responder，並從 `pqc-cli-2604` 查詢與儲存 `ocsp_ecdsa_default.der`。

```bash
# 1. 啟動 ECDSA P-256 OCSP Responder (:8888) 並從 pqc-cli-2604 查詢與儲存 DER
lxc exec pqc-pki-2604 -- bash -c '
  pkill -x openssl 2>/dev/null || true
  INT=/root/pqc-pki/ecdsa/int
  nohup openssl ocsp -port 8888 -index "$INT/index.txt" \
    -CA "$INT/certs/ca-chain.crt" -rsigner "$INT/certs/ocsp.crt" \
    -rkey "$INT/private/ocsp.key" -nmin 60 </dev/null >/tmp/ocsp_ecdsa.log 2>&1 &
  sleep 1
  ss -tlnp | grep 8888
'
lxc exec pqc-cli-2604 -- bash -c '
  D=/tmp/pqc-ocsp-cli/ecdsa
  openssl ocsp -issuer "$D/ca.crt" -cert "$D/server.crt" -cert "$D/revoked-test.crt" \
    -url http://pki.pqc.internal:8888 -CAfile "$D/ca-chain.crt" \
    -respout /tmp/pqc-ocsp-cli/ocsp_ecdsa_default.der
'
```

接著在 `pqc-pki-2604` 切換為**實驗組 1（`ML-DSA-65` 預設模式，不傳 `-rmd`）**，由 `pqc-cli-2604` 查詢並儲存 `ocsp_mldsa65_default.der`。

```bash
# 2. 切換為 ML-DSA-65 OCSP Responder 預設模式（不傳 -rmd）並從 pqc-cli-2604 查詢
lxc exec pqc-pki-2604 -- bash -c '
  pkill -x openssl 2>/dev/null || true
  INT=/root/pqc-pki/mldsa/int
  nohup openssl ocsp -port 8888 -index "$INT/index.txt" \
    -CA "$INT/certs/ca-chain.crt" -rsigner "$INT/certs/ocsp.crt" \
    -rkey "$INT/private/ocsp.key" -nmin 60 </dev/null >/tmp/ocsp_mldsa_default.log 2>&1 &
  sleep 1
'
lxc exec pqc-cli-2604 -- bash -c '
  D=/tmp/pqc-ocsp-cli/mldsa
  openssl ocsp -issuer "$D/ca.crt" -cert "$D/server.crt" -cert "$D/revoked-test.crt" \
    -url http://pki.pqc.internal:8888 -CAfile "$D/ca-chain.crt" \
    -respout /tmp/pqc-ocsp-cli/ocsp_mldsa65_default.der
'
```

接著切換為**實驗組 2（`ML-DSA-65` 加上 `-resp_no_certs`）**，由 `pqc-cli-2604` 搭配 `-VAfile "$D/ocsp.crt"` 驗章並儲存 `ocsp_mldsa65_nocerts.der`，最後停止測試用的 OCSP Responder 並彙整三者位元組與膨脹倍數。

```bash
# 3. 切換為 ML-DSA-65 (-resp_no_certs) 查詢並彙整 OCSP 回應膨脹比較表
lxc exec pqc-pki-2604 -- bash -c '
  pkill -x openssl 2>/dev/null || true
  INT=/root/pqc-pki/mldsa/int
  nohup openssl ocsp -port 8888 -index "$INT/index.txt" \
    -CA "$INT/certs/ca-chain.crt" -rsigner "$INT/certs/ocsp.crt" \
    -rkey "$INT/private/ocsp.key" -resp_no_certs -nmin 60 </dev/null >/tmp/ocsp_mldsa_nocerts.log 2>&1 &
  sleep 1
'
lxc exec pqc-cli-2604 -- bash -c '
  D=/tmp/pqc-ocsp-cli/mldsa
  openssl ocsp -issuer "$D/ca.crt" -cert "$D/server.crt" -cert "$D/revoked-test.crt" \
    -url http://pki.pqc.internal:8888 -CAfile "$D/ca-chain.crt" -VAfile "$D/ocsp.crt" \
    -respout /tmp/pqc-ocsp-cli/ocsp_mldsa65_nocerts.der

  EC=$(wc -c < /tmp/pqc-ocsp-cli/ocsp_ecdsa_default.der)
  ML_DEF=$(wc -c < /tmp/pqc-ocsp-cli/ocsp_mldsa65_default.der)
  ML_NC=$(wc -c < /tmp/pqc-ocsp-cli/ocsp_mldsa65_nocerts.der)

  printf "\n%-34s %10s %14s\n" "OCSP 回應模式" "DER(B)" "相較 ECDSA 倍數"
  awk -v ec="$EC" -v md="$ML_DEF" -v mn="$ML_NC" "BEGIN {
    printf \"%-34s %10d %13.2fx\n\", \"ECDSA P-256 (預設內嵌憑證)\", ec, 1.0;
    printf \"%-34s %10d %13.2fx\n\", \"ML-DSA-65 (預設內嵌憑證)\", md, md/ec;
    printf \"%-34s %10d %13.2fx\n\", \"ML-DSA-65 (-resp_no_certs)\", mn, mn/ec;
  }"
'
lxc exec pqc-pki-2604 -- bash -c 'pkill -x openssl 2>/dev/null || true'
```

> [!IMPORTANT]
> **從 OCSP 實測看見的系統設計啟示**：  
> 預設模式下的 `ML-DSA-65` OCSP 回應因為同時夾帶了簽章（~3.3 KB）與整張 Responder 憑證（~5.7 KB），即使同時查詢兩筆憑證也高達 **9,272 bytes**（相較 ECDSA 903 bytes 暴增 **10.27 倍**；單查一筆憑證時倍數更可達 15 倍以上），若大量用戶端在 TLS 連線當下同步打向 OCSP Responder，極易造成網路延遲與 TCP 分段。若改用 `-resp_no_certs`（降至 **3,679 bytes**）或由伺服器端執行 **OCSP Stapling（由 Web 伺服器定期快取裝訂在握手中）**，或進一步像組合 A 改用 **短效期（24 小時～數天）憑證取代撤銷檢查**，才能真正消除 OCSP 膨脹衝擊。

---

## 第 4 章：Nginx `1.28.3` 雙根過渡、純後量子 TLS 1.3 與 `pkeyutl` 簽章實測

本章將第 2 章自建的兩套雙層 PKI 部署到 Ubuntu 26.04 `Main` 倉庫的 **Nginx `1.28.3`** 上，驗證兩種企業實際會用到的連線架構，並實測純 `ML-DSA` 檔案簽章的正確 CLI 工具選擇。

### 4.1 安裝 `nginx` `1.28.3`（`Main`）並準備雙根信任庫

先在 `pqc-pki-2604` 安裝 `nginx` 並確認其動態連結至系統 `libssl.so.3`（OpenSSL `3.5.5`）；同時在 `pqc-cli-2604` 準備好只含 `ML-DSA-87` Root CA 的 `mldsa-root.crt` 以及同時包含 `ECDSA` Root ＋ `ML-DSA-87` Root 的雙根信任檔 `dual-roots.crt`。

```bash
# 在 pqc-pki-2604 安裝 nginx (Main) 並複製憑證鏈至 /etc/nginx/ssl-pqc/
lxc exec pqc-pki-2604 -- bash -c '
  DEBIAN_FRONTEND=noninteractive apt-get install -y nginx
  nginx -v
  ldd /usr/sbin/nginx | grep -E "libssl|libcrypto"
  mkdir -p /etc/nginx/ssl-pqc
  cp /root/pqc-pki/mldsa/int/certs/server-fullchain.crt /etc/nginx/ssl-pqc/mldsa65-fullchain.crt
  cp /root/pqc-pki/mldsa/int/private/server.key /etc/nginx/ssl-pqc/mldsa65.key
  cp /root/pqc-pki/ecdsa/int/certs/server-fullchain.crt /etc/nginx/ssl-pqc/ecdsa-fullchain.crt
  cp /root/pqc-pki/ecdsa/int/private/server.key /etc/nginx/ssl-pqc/ecdsa.key
  chmod 600 /etc/nginx/ssl-pqc/*.key
'
```

把兩顆 Root CA 公鑰憑證送往 `pqc-cli-2604` 的 `/tmp/pqc-roots/`，建立純後量子信任檔與雙根並存信任檔。

```bash
# 在 pqc-cli-2604 建立純 ML-DSA 根憑證與雙根並存信任庫
lxc file pull pqc-pki-2604/root/pqc-pki/mldsa/root/certs/ca.crt /tmp/pqc-host-stage/mldsa-root.crt
lxc file pull pqc-pki-2604/root/pqc-pki/ecdsa/root/certs/ca.crt /tmp/pqc-host-stage/ecdsa-root.crt
lxc exec pqc-cli-2604 -- mkdir -p /tmp/pqc-roots
lxc file push /tmp/pqc-host-stage/mldsa-root.crt pqc-cli-2604/tmp/pqc-roots/mldsa-root.crt
lxc file push /tmp/pqc-host-stage/ecdsa-root.crt pqc-cli-2604/tmp/pqc-roots/ecdsa-root.crt
lxc exec pqc-cli-2604 -- bash -c '
  cat /tmp/pqc-roots/mldsa-root.crt /tmp/pqc-roots/ecdsa-root.crt > /tmp/pqc-roots/dual-roots.crt
  ls -lh /tmp/pqc-roots/
'
```

### 4.2 設定 Nginx 雙站台：`:8443` 純後量子站台與 `:443` 雙憑證動態選證

Nginx 自 1.11.0 起搭配 OpenSSL 1.0.2+ 即支援在同一個 `server {}` 區塊內重複撰寫多組 `ssl_certificate` 與 `ssl_certificate_key` 指令，由 OpenSSL 在 TLS 握手期間依據用戶端送出的 `signature_algorithms` 延伸欄位自動選擇對應的憑證鏈。我們在 `pqc-pki-2604` 建立 `/etc/nginx/sites-available/pqc-combo-b.conf`：
- **`:8443`（純後量子專線）**：僅掛載 `ML-DSA-65` 憑證鏈，且 `ssl_ecdh_curve X25519MLKEM768:MLKEM1024;` 只開放純／混合後量子金鑰交換（不接受傳統古典 KEM，適合高合規專網）。
- **`:443`（雙根過渡門戶）**：同時掛載 `ECDSA P-256` 與 `ML-DSA-65` 兩組憑證鏈與私鑰，`ssl_ecdh_curve X25519MLKEM768:MLKEM1024:X25519:prime256v1;` 同時保留對傳統用戶端的相容性。

```bash
# 設定 Nginx :8443 (純 ML-DSA-65) 與 :443 (ECDSA + ML-DSA-65 雙憑證過渡)
lxc exec pqc-pki-2604 -- bash -c '
  rm -f /etc/nginx/sites-enabled/default
  cat > /etc/nginx/sites-available/pqc-combo-b.conf << "EOF"
server {
    listen 8443 ssl;
    listen [::]:8443 ssl;
    server_name pki.pqc.internal;

    ssl_certificate     /etc/nginx/ssl-pqc/mldsa65-fullchain.crt;
    ssl_certificate_key /etc/nginx/ssl-pqc/mldsa65.key;

    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:MLKEM1024;

    location / {
        default_type text/plain;
        return 200 "Ubuntu 26.04 Combo B Pure ML-DSA-65 (:8443) OK\n";
    }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name pki.pqc.internal;

    # 雙憑證並行過渡：同時掛載 ECDSA P-256 與 ML-DSA-65
    ssl_certificate     /etc/nginx/ssl-pqc/ecdsa-fullchain.crt;
    ssl_certificate_key /etc/nginx/ssl-pqc/ecdsa.key;

    ssl_certificate     /etc/nginx/ssl-pqc/mldsa65-fullchain.crt;
    ssl_certificate_key /etc/nginx/ssl-pqc/mldsa65.key;

    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:MLKEM1024:X25519:prime256v1;

    location / {
        default_type text/plain;
        return 200 "Ubuntu 26.04 Combo B Dual-Cert Transition (:443) OK\n";
    }
}
EOF
  ln -sf /etc/nginx/sites-available/pqc-combo-b.conf /etc/nginx/sites-enabled/pqc-combo-b.conf
  nginx -t && systemctl restart nginx
  ss -tlnp | grep -E ":443|:8443"
'
```

### 4.3 從 `pqc-cli-2604` 驗證 `:8443` 純後量子連線與 `:443` 雙根動態選證

現在從 `pqc-cli-2604` 發起三組關鍵實測，並加上 **`-verify_return_error`** 嚴格驗證完整雙層憑證鏈（只要驗證失敗就會直接中斷回傳錯誤碼，絕不寬容自簽或斷鏈）：

1. **測試 A（`:8443` 純後量子驗證）**：以 `-sigalgs mldsa65` 搭配預設混合群組 `X25519MLKEM768` 連線 `:8443`，並再加測一次純後量子 KEM `-groups MLKEM1024`，確認 `:8443` 同時支援混合與純後量子 KEM，且伺服器以 `ML-DSA-65` 驗章（`Verification: OK`）。

```bash
# 測試 A：驗證 :8443 純 ML-DSA-65 + X25519MLKEM768 / MLKEM1024 握手與嚴格驗鏈
lxc exec pqc-cli-2604 -- bash -c '
  echo "=== Test A1 (:8443 X25519MLKEM768 + ML-DSA-65) ==="
  openssl s_client -connect pki.pqc.internal:8443 -tls1_3 \
    -CAfile /tmp/pqc-roots/mldsa-root.crt -verify_return_error \
    -groups X25519MLKEM768 -sigalgs mldsa65 </dev/null 2>&1 \
    | grep -E "subject=|issuer=|Peer signature type|Server Temp Key|Negotiated TLS1.3 group|Verification:"

  echo "=== Test A2 (:8443 Pure MLKEM1024 + ML-DSA-65) ==="
  openssl s_client -connect pki.pqc.internal:8443 -tls1_3 \
    -CAfile /tmp/pqc-roots/mldsa-root.crt -verify_return_error \
    -groups MLKEM1024 -sigalgs mldsa65 </dev/null 2>&1 \
    | grep -E "Peer signature type|Negotiated TLS1.3 group|Verification:"
'
```

2. **測試 B（`:443` 雙根動態選證 — 後量子 vs 古典用戶端）**：指向同一個 `:443` 埠位與同一份雙根信任庫 `dual-roots.crt`，分別以 **`-sigalgs mldsa65`**（模擬新世代 PQC 用戶端）與 **`-sigalgs ecdsa_secp256r1_sha256`**（模擬傳統古典用戶端）發起連線，觀察 Nginx 如何依用戶端能力動態切換頒發的伺服器憑證鏈。

```bash
# 測試 B：驗證 :443 雙根動態選證（PQC 用戶端選 ML-DSA-65；古典用戶端選 ECDSA P-256）
lxc exec pqc-cli-2604 -- bash -c '
  echo "=== Test B1 (:443 -sigalgs mldsa65) ==="
  openssl s_client -connect pki.pqc.internal:443 -tls1_3 \
    -CAfile /tmp/pqc-roots/dual-roots.crt -verify_return_error \
    -sigalgs mldsa65 </dev/null 2>&1 \
    | grep -E "issuer=|Peer signature type|Negotiated TLS1.3 group|Verification:"

  echo "=== Test B2 (:443 -sigalgs ecdsa_secp256r1_sha256) ==="
  openssl s_client -connect pki.pqc.internal:443 -tls1_3 \
    -CAfile /tmp/pqc-roots/dual-roots.crt -verify_return_error \
    -sigalgs ecdsa_secp256r1_sha256 </dev/null 2>&1 \
    | grep -E "issuer=|Peer signature type|Negotiated TLS1.3 group|Verification:"
'
```

### 4.4 實測 `openssl pkeyutl -sign` vs `openssl dgst -sign`

實務撰寫文件簽署或程式內嵌驗證腳本時，許多維運人員會習慣直接套用 `openssl dgst -sha256 -sign` 指令。我們使用剛剛產生的 `ML-DSA-65` 伺服器金鑰實測對比兩者行為：
- **`openssl dgst -sha256 -sign`**：明確失敗（因 `ML-DSA` 拒絕外部前置 SHA-256 雜湊）。
- **`openssl pkeyutl -sign -rawin -in <檔案>`**：單次讀取完整訊息並透過內建 SHAKE256 完成簽章與驗章（OpenSSL 3.5 雖可自動推導 `-rawin`，顯式加上 `-rawin` 與 `-in <檔案>` 具最佳跨版本可讀性）。

```bash
# 在 pqc-pki-2604 實測 ML-DSA-65 必須使用 openssl pkeyutl -sign，而非 dgst -sha256 -sign
lxc exec pqc-pki-2604 -- bash -c '
  printf "Ubuntu 26.04 Combo B Payload Verification\n" > /tmp/combo_b_msg.txt
  KEY=/root/pqc-pki/mldsa/int/private/server.key

  echo "=== 負向實測：openssl dgst -sha256 -sign ==="
  openssl dgst -sha256 -sign "$KEY" -out /tmp/dgst_fail.sig /tmp/combo_b_msg.txt 2>&1 \
    || echo "[預期失敗] dgst -sha256 不適用於純 ML-DSA"

  echo "=== 正向實測：openssl pkeyutl -sign -rawin / -verify ==="
  openssl pkeyutl -sign -rawin -inkey "$KEY" -in /tmp/combo_b_msg.txt -out /tmp/mldsa65.sig
  openssl pkey -in "$KEY" -pubout -out /tmp/mldsa65_pub.pem
  openssl pkeyutl -verify -rawin -pubin -inkey /tmp/mldsa65_pub.pem \
    -sigfile /tmp/mldsa65.sig -in /tmp/combo_b_msg.txt
  ls -lh /tmp/mldsa65.sig
'
```

---

## 第 5 章：PKI 架構選型比較（OpenSSL CLI vs 組合 A OpenBao ACME vs 企業級 PKI）與 2031 雙軌遷移建議

完成實測與數據收集後，企業決策者最關心的問題是：「這套純後量子 PKI 要怎麼從實驗室走進正式生產環境？」本章將三個層級的 PKI 方案放在同一張表上比較，並提出至 2031 年的雙軌遷移路線圖。

### 5.1 三大 PKI 架構對照表

| 評估維度 | OpenSSL CLI 實驗室（組合 B，本篇） | OpenBao Snap PKI ＋ ACME（組合 A，指南 `07`） | 企業級 PKI 平台（如 EJBCA / ADCS / Step-CA 等） |
| :--- | :--- | :--- | :--- |
| **Canonical 軟體來源與授權** | `openssl` `3.5.5`（`Main`，Apache-2.0） | `openbao` Snap `2/stable`（Canonical 發布，MPL-2.0） | 視平台而定（註：**`dogtag-pki` 已自 Ubuntu 26.04 官方倉庫移除**，須改用受支援之上游容器或商業套件） |
| **原生純 `ML-DSA` 支援** | **完整原生支援**（`ML-DSA-44 / 65 / 87` 雙層 CA、CRL、OCSP） | 現階段主要用於自動簽發古典 RSA／ECDSA 短效憑證搭配傳輸層混合 PQC（`X25519MLKEM768`） | 須查驗各產品新版釋出時程與 PKCS#11 3.2 HSM 支援度 |
| **自動化介面（ACME / EST / REST）** | **無**（僅支援本機 CLI 指令與手動／腳本批次） | **完整支援** ACME（RFC 8555 ＋ EAB）與 HTTP REST API | 完整支援（ACME / SCEP / EST / CMPv2 / AD 自動註冊） |
| **高可用（HA）、審批工作流與 HSM 託管** | **無**（平面文字檔 `index.txt`；私鑰預設落於本機檔案） | 支援 Raft HA、Audit Log 與 `seal "pkcs11"` 鎖定主金鑰 | 完整 RBAC 審批、DB 叢集 HA 與實體 HSM 金鑰儀式（Key Ceremony） |
| **核心定位與建議用途** | **實驗室基準、CRL／OCSP 膨脹壓測、雙根過渡 PoC** | **近中期生產環境主力**：微服務 24 小時～數週無感自動換證 | **大型金融／政府根憑證治理**與跨組織長期 PKI 中樞 |

### 5.2 企業邁向 2031 數位簽章全面遷移的雙軌落實建議

依據各國政府（如 NIST / CNSA 2.0 / OMB 規範）對 **2030 KEM 遷移** 與 **2031 數位簽章（DSA）全面遷移** 的時程壓力，建議企業依以下四項策略分階段推進：

1. **現階段先以「組合 A ＋ 邊界混合防護」搶先防堵 HNDL（0–12 個月）**：不要為了等全生態支援純 `ML-DSA` 憑證而延後傳輸層防護。先用 Ubuntu 26.04 Nginx `X25519MLKEM768` 鎖死 HNDL 側錄風險，並用組合 A（OpenBao ACME）把自動化換證管線先跑順。
2. **預先導入「雙根並行過渡」與雙憑證測試（12–24 個月）**：利用本篇第 4 章驗證的 Nginx 雙憑證機制，在 Staging 預先測試 `ML-DSA-65` 與 `ECDSA P-256` 同埠動態選證，逐一盤查企業內部舊式 API Client、Java／Go 函式庫與 WAF／Load Balancer 對 10+ KB 憑證鏈的耐受度。
3. **用「短效憑證 ＋ OCSP Stapling」消滅 CRL／OCSP 膨脹衝擊**：從第 3 章實測可知，純 `ML-DSA-65` 單筆 OCSP 與低筆數 CRL 的位元組膨脹倍數極高。未來正式導入純後量子 PKI 時，**應優先推動極短效憑證（例如 7 天內甚至 24–47 天搭配 ACME 自動輪替）或由邊界代理統一做 OCSP Stapling**，將撤銷檢查對內外網頻寬的影響壓至最低；若必須維持傳統長效憑證與 CRL，則應規劃 **CRL 分片（Partitioned CRL）** 控制單檔大小。
4. **追蹤 HSM 韌體對 PKCS#11 3.2 的支援時程**：目前軟硬體過渡期多數 HSM 仍以 RSA／ECDSA 為主（參閱指南 `06`）。採購新一代實體 HSM 或規劃升級維護合約時，務必將「支援 **PKCS#11 v3.2** 與原生 **`ML-DSA` / `ML-KEM`** 硬體簽章＋FIPS 140-3 認證」列為驗收必備條款。

---

## 第 6 章：實驗後環境清除

完成實機步驟測試並保存好終端機輸出後，回到 **Ubuntu Desktop 宿主機** 刪除暫存目錄 `/tmp/pqc-host-stage`，並強制刪除 `pqc-pki-2604` 與 `pqc-cli-2604` 兩座容器（含其快照與儲存空間），最後以 `lxc list pqc-` 確認環境已完全清空。

```bash
# 清理宿主機暫存憑證、強制刪除雙容器並確認清單已清空
rm -rf /tmp/pqc-host-stage
lxc delete --force pqc-pki-2604 pqc-cli-2604
lxc list pqc-
```

---

## 實機驗證日誌

- **測試日期**：`2026-12-14`
- **宿主機環境**：`demo-ubuntu`（`Ubuntu 26.04.1 LTS` / `LXD 6.10.3 LTS`，使用 `default` Project）
- **測試實例**：`pqc-pki-2604`（`ubuntu:26.04`）與 `pqc-cli-2604`（`ubuntu:26.04`），已完成 `clean-base` 快照還原全章重測並於測後刪除清空。

### 1. 宿主機環境、雙容器建立與內網互通（第 1 章）

```text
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
| pqc-cli-2604 | RUNNING | 10.28.93.128 (eth0) | fd42:e001:314f:f19d:216:3eff:fed4:204d (eth0) | CONTAINER | 1         |
+--------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
| pqc-pki-2604 | RUNNING | 10.28.93.46 (eth0)  | fd42:e001:314f:f19d:216:3eff:feb5:eb79 (eth0) | CONTAINER | 1         |
+--------------+---------+---------------------+-----------------------------------------------+-----------+-----------+
pqc-pki-2604 IPv4 = 10.28.93.46
pqc-cli-2604 IPv4 = 10.28.93.128
PING pki.pqc.internal (10.28.93.46) 56(84) bytes of data.
64 bytes from pki.pqc.internal (10.28.93.46): icmp_seq=1 ttl=64 time=0.148 ms
64 bytes from pki.pqc.internal (10.28.93.46): icmp_seq=2 ttl=64 time=0.095 ms

--- pki.pqc.internal ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1047ms
rtt min/avg/max/mdev = 0.095/0.121/0.148/0.026 ms
PING cli.pqc.internal (10.28.93.128) 56(84) bytes of data.
64 bytes from cli.pqc.internal (10.28.93.128): icmp_seq=1 ttl=64 time=0.052 ms
64 bytes from cli.pqc.internal (10.28.93.128): icmp_seq=2 ttl=64 time=0.052 ms

--- cli.pqc.internal ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1047ms
rtt min/avg/max/mdev = 0.052/0.052/0.052/0.000 ms
OpenSSL 3.5.5 27 Jan 2026 (Library: OpenSSL 3.5.5 27 Jan 2026)
openssl:
  Installed: 3.5.5-1ubuntu3.7
  Candidate: 3.5.5-1ubuntu3.8
  Version table:
     3.5.5-1ubuntu3.8 500
        500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
        500 http://security.ubuntu.com/ubuntu resolute-security/main amd64 Packages
 *** 3.5.5-1ubuntu3.7 100
        100 /var/lib/dpkg/status
     3.5.5-1ubuntu3 500
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
nginx:
  Installed: (none)
  Candidate: 1.28.3-2ubuntu1.14
  Version table:
     1.28.3-2ubuntu1.14 500
        500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
        500 http://security.ubuntu.com/ubuntu resolute-security/main amd64 Packages
     1.28.3-2ubuntu1 500
        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
easy-rsa:
  Installed: (none)
  Candidate: 3.2.5-1
  Version table:
     3.2.5-1 500
        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages
=== Signature Algorithms (ML-DSA) ===
  { 2.16.840.1.101.3.4.3.17, id-ml-dsa-44, ML-DSA-44, MLDSA44 } @ default
  { 2.16.840.1.101.3.4.3.18, id-ml-dsa-65, ML-DSA-65, MLDSA65 } @ default
  { 2.16.840.1.101.3.4.3.19, id-ml-dsa-87, ML-DSA-87, MLDSA87 } @ default
=== TLS Groups (ML-KEM / Hybrid) ===
secp256r1:secp384r1:secp521r1:x25519:x448:brainpoolP256r1tls13:brainpoolP384r1tls13:brainpoolP512r1tls13:ffdhe2048:ffdhe3072:ffdhe4096:ffdhe6144:ffdhe8192:MLKEM512:MLKEM768:MLKEM1024:SecP256r1MLKEM768:X25519MLKEM768:SecP384r1MLKEM1024
```

### 2. 雙層 CA 建置與 DER 位元組量測（第 2 章）

```text
17:default_md        = default
/root/pqc-pki/ecdsa/int/certs/server.crt: OK
/root/pqc-pki/mldsa/int/certs/server.crt: OK
        Signature Algorithm: ML-DSA-65
        Issuer: CN=Ubuntu PQC Lab ML-DSA-65 Issuing CA
        Subject: CN=pki.pqc.internal
            Public Key Algorithm: ML-DSA-65
    Signature Algorithm: ML-DSA-65
項目                      Priv(B)     Pub(B)  Cert_DER(B)   TLS_Chain_DER(B)
ECDSA P-256 (Leaf+Int)          121         91          583               1011
ML-DSA-65 (Leaf/Int)           4098       1974         5716              12594
ML-DSA-87 (Root CA)            4962       2614         7530 N/A (Root offline)
```

### 3. CRL 1 vs 1,000 筆壓測、OCSP `-rmd` 負向驗證與膨脹對照（第 3 章）

```text
Using configuration from /root/pqc-pki/ecdsa/int/ca.cnf
Revoking Certificate 1002.
Database updated
Using configuration from /root/pqc-pki/ecdsa/int/ca.cnf
Using configuration from /root/pqc-pki/mldsa/int/ca.cnf
Revoking Certificate 1002.
Database updated
Using configuration from /root/pqc-pki/mldsa/int/ca.cnf
-rw-r--r-- 1 root root  253 Dec 14 04:22 /root/pqc-pki/ecdsa/int/crl/crl_1.der
-rw-r--r-- 1 root root 3.5K Dec 14 04:22 /root/pqc-pki/mldsa/int/crl/crl_1.der
[ecdsa] index.txt revoked count = 1000
Using configuration from /root/pqc-pki/ecdsa/int/ca.cnf
[mldsa] index.txt revoked count = 1000
Using configuration from /root/pqc-pki/mldsa/int/ca.cnf
CRL 規模               ECDSA_DER(B) MLDSA65_DER(B) 差額/倍數
1 筆撤銷 CRL                         253         3501    +3248 B (13.84x)
1,000 筆撤銷 CRL                   35223        38469    +3246 B (1.09x)

=== 3.2 OCSP -rmd sha256 negative test ===
Responder Error: internalerror (2)
ACCEPT 0.0.0.0:18888 PID=812
ocsp: waiting for OCSP client connections...
ocsp: received request, 1st line: POST / HTTP/1.0
ocsp: sending response, 1st line: HTTP/1.0 200 OK
40D7A16234720000:error:1C80007A:Provider routines:ml_dsa_digest_signverify_init:invalid digest:../providers/implementations/signature/ml_dsa_sig.c:163:Explicit digest not supported for ML-DSA operations
Responder Error: internalerror (2)

=== 3.3 OCSP Benchmark ===
LISTEN 0      4096         0.0.0.0:8888      0.0.0.0:*    users:(("openssl",pid=817,fd=3))
/tmp/pqc-ocsp-cli/ecdsa/server.crt: good
	This Update: Dec 14 04:22:08 2026 GMT
	Next Update: Dec 14 05:22:08 2026 GMT
/tmp/pqc-ocsp-cli/ecdsa/revoked-test.crt: revoked
	This Update: Dec 14 04:22:08 2026 GMT
	Next Update: Dec 14 05:22:08 2026 GMT
	Revocation Time: Dec 14 04:22:04 2026 GMT
Response verify OK
/tmp/pqc-ocsp-cli/mldsa/server.crt: good
	This Update: Dec 14 04:22:09 2026 GMT
	Next Update: Dec 14 05:22:09 2026 GMT
/tmp/pqc-ocsp-cli/mldsa/revoked-test.crt: revoked
	This Update: Dec 14 04:22:09 2026 GMT
	Next Update: Dec 14 05:22:09 2026 GMT
	Revocation Time: Dec 14 04:22:04 2026 GMT
Response verify OK
/tmp/pqc-ocsp-cli/mldsa/server.crt: good
	This Update: Dec 14 04:22:10 2026 GMT
	Next Update: Dec 14 05:22:10 2026 GMT
/tmp/pqc-ocsp-cli/mldsa/revoked-test.crt: revoked
	This Update: Dec 14 04:22:10 2026 GMT
	Next Update: Dec 14 05:22:10 2026 GMT
	Revocation Time: Dec 14 04:22:04 2026 GMT

OCSP 回應模式                      DER(B) 相較 ECDSA 倍數
ECDSA P-256 (預設內嵌憑證)                      901          1.00x
ML-DSA-65 (預設內嵌憑證)                       9272         10.29x
ML-DSA-65 (-resp_no_certs)               3679          4.08x
Response verify OK
```

### 4. Nginx `1.28.3` `:8443`／`:443` 雙根過渡與 `openssl pkeyutl` 簽章實測（第 4 章）

```text
	libssl.so.3 => /usr/lib/x86_64-linux-gnu/libssl.so.3 (0x00007196820ef000)
	libcrypto.so.3 => /usr/lib/x86_64-linux-gnu/libcrypto.so.3 (0x0000719681a00000)
nginx version: nginx/1.28.3 (Ubuntu)
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
LISTEN 0      511          0.0.0.0:443       0.0.0.0:*    users:(("nginx",pid=1139,fd=7),("nginx",pid=1138,fd=7),("nginx",pid=1137,fd=7),("nginx",pid=1136,fd=7),("nginx",pid=1135,fd=7),("nginx",pid=1134,fd=7),("nginx",pid=1133,fd=7),("nginx",pid=1132,fd=7),("nginx",pid=1131,fd=7))
LISTEN 0      511          0.0.0.0:8443      0.0.0.0:*    users:(("nginx",pid=1139,fd=5),("nginx",pid=1138,fd=5),("nginx",pid=1137,fd=5),("nginx",pid=1136,fd=5),("nginx",pid=1135,fd=5),("nginx",pid=1134,fd=5),("nginx",pid=1133,fd=5),("nginx",pid=1132,fd=5),("nginx",pid=1131,fd=5))
LISTEN 0      511             [::]:443          [::]:*    users:(("nginx",pid=1139,fd=8),("nginx",pid=1138,fd=8),("nginx",pid=1137,fd=8),("nginx",pid=1136,fd=8),("nginx",pid=1135,fd=8),("nginx",pid=1134,fd=8),("nginx",pid=1133,fd=8),("nginx",pid=1132,fd=8),("nginx",pid=1131,fd=8))
LISTEN 0      511             [::]:8443         [::]:*    users:(("nginx",pid=1139,fd=6),("nginx",pid=1138,fd=6),("nginx",pid=1137,fd=6),("nginx",pid=1136,fd=6),("nginx",pid=1135,fd=6),("nginx",pid=1134,fd=6),("nginx",pid=1133,fd=6),("nginx",pid=1132,fd=6),("nginx",pid=1131,fd=6))
=== Test A1 (:8443 X25519MLKEM768 + ML-DSA-65) ===
subject=CN=pki.pqc.internal
issuer=CN=Ubuntu PQC Lab ML-DSA-65 Issuing CA
Peer signature type: mldsa65
Negotiated TLS1.3 group: X25519MLKEM768
Verification: OK
=== Test A2 (:8443 Pure MLKEM1024 + ML-DSA-65) ===
Peer signature type: mldsa65
Negotiated TLS1.3 group: MLKEM1024
Verification: OK
=== Test B1 (:443 -sigalgs mldsa65) ===
issuer=CN=Ubuntu PQC Lab ML-DSA-65 Issuing CA
Peer signature type: mldsa65
Negotiated TLS1.3 group: X25519MLKEM768
Verification: OK
=== Test B2 (:443 -sigalgs ecdsa_secp256r1_sha256) ===
issuer=CN=Ubuntu PQC Lab ECDSA Issuing CA
Peer signature type: ecdsa_secp256r1_sha256
Negotiated TLS1.3 group: X25519MLKEM768
Verification: OK
=== 負向實測：openssl dgst -sha256 -sign ===
Error setting context
40B7A3DD0B730000:error:1C80007A:Provider routines:ml_dsa_digest_signverify_init:invalid digest:../providers/implementations/signature/ml_dsa_sig.c:163:Explicit digest not supported for ML-DSA operations
[預期失敗] dgst -sha256 不適用於純 ML-DSA
=== 正向實測：openssl pkeyutl -sign -rawin / -verify ===
Signature Verified Successfully
-rw-r--r-- 1 root root 3.3K Dec 14 04:22 /tmp/mldsa65.sig
```

### 5. 測後環境清除確認（第 6 章）

```text
+------+-------+------+------+------+-----------+
| NAME | STATE | IPV4 | IPV6 | TYPE | SNAPSHOTS |
+------+-------+------+------+------+-----------+
```
