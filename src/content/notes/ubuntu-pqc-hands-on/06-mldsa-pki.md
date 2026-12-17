---
title: 第 6 章：用 OpenSSL 建一套純 ML-DSA 憑證機構，量 CRL 與 OCSP 變大多少
pubDate: 2026-12-17
summary: 在 Ubuntu 26.04 用 OpenSSL 3.5.5 建 ECDSA P-256 與純 ML-DSA（ML-DSA-87 根憑證、ML-DSA-65 簽發憑證）兩套雙層憑證機構，量金鑰、憑證與憑證鏈的位元組，再比較 1 筆與 1,000 筆撤銷的 CRL、OCSP 回應大小，最後讓 Nginx 同時掛 ECDSA 與 ML-DSA 兩組憑證，看用戶端怎麼挑。
tags:
  - Security
  - Ubuntu
  - LXD
  - PQC
  - PKI
  - OpenSSL
environment:
  - 宿主機：Ubuntu 26.04.1 LTS（Ubuntu Desktop）、LXD 6.10.3 LTS
  - Ubuntu 26.04.1 LTS（容器 pqc-pki-2604、pqc-cli-2604）
  - OpenSSL 3.5.5、nginx 1.28.3
references:
  - title: Accelerating Ubuntu’s post-quantum cryptography transition（Canonical Blog）
    url: https://canonical.com/blog/ubuntu-post-quantum-cryptography
  - title: OpenSSL 3.5 文件：openssl-s_client
    url: https://docs.openssl.org/3.5/man1/openssl-s_client/
---

## 前情提要

- **上一章完成了**：把 Nginx 的私鑰放進 SoftHSM2，TLS 1.3 協商出 `X25519MLKEM768`，但憑證的簽章仍是傳統的 ECDSA。
- **這一章要處理**：把憑證的簽章也換成後量子的 ML-DSA。我想知道換了之後，憑證、CRL 和 OCSP 回應各變大多少，以及新舊用戶端能不能在同一台 Nginx 上共存。

## 實作筆記與畫面

### 先講四個觀念

**ML-DSA 是整份訊息直接簽，不先做雜湊。** 傳統的 RSA、ECDSA 是先把文件算成 SHA-256 摘要，再對摘要簽章。ML-DSA 不接受外部先算好的摘要。這會影響三個地方：

- `openssl ca` 的設定檔，`[ CA_default ]` 要寫 `default_md = default`，讓 OpenSSL 依金鑰演算法自己決定。
- 同一份設定檔的 `[ req ]` 區塊不要寫 `default_md`。對 ECDSA 執行 `openssl req` 時，`default` 會被當成演算法名稱而出錯。
- `openssl ocsp -rmd sha256` 和 `openssl dgst -sha256 -sign` 對 ML-DSA 都會失敗，後面的步驟會實測。

**簽章是固定大小。** ECDSA P-256 的簽章只有幾十個位元組，ML-DSA-65 的簽章是 3.3 KB 左右（上一章簽出來的檔案也是 3.3 KB）。內容很少的檔案（例如只撤銷 1 筆的 CRL、單筆 OCSP 回應），體積幾乎都是簽章，所以變大的倍數會很明顯；內容本來就很大的檔案（例如 1,000 筆撤銷的 CRL），多出來的只是固定的簽章差額。

**用 `openssl ca` 建 CA 只適合實驗。** 它用一個文字檔 `index.txt` 當資料庫，沒有 ACME 之類的自動化介面。這一章的目的是量大小、看相容性，不是建一套能拿去用的 PKI。

**雙憑證並行。** 舊用戶端不見得認得 ML-DSA。Nginx 可以在同一個 `server` 區塊掛兩組 `ssl_certificate`，一組 ECDSA、一組 ML-DSA，TLS 握手時依用戶端送出的 `signature_algorithms` 自動挑一組。

### 步驟 1：建立容器，設定名稱解析

指令都在宿主機執行。建立伺服器 `pqc-pki-2604`（放 CA、OCSP 與 Nginx）和用戶端 `pqc-cli-2604`，等 cloud-init 完成再拍快照：

```bash
lxc project list
lxc launch ubuntu:26.04 pqc-pki-2604
lxc launch ubuntu:26.04 pqc-cli-2604
lxc exec pqc-pki-2604 -- cloud-init status --wait
lxc exec pqc-cli-2604 -- cloud-init status --wait
lxc snapshot pqc-pki-2604 clean-base
lxc snapshot pqc-cli-2604 clean-base
```

把兩個容器的 IPv4 存成變數：

```bash
lxc list pqc-
PKI_IP=$(lxc list pqc-pki-2604 -c 4 --format csv | awk '{print $1}')
CLI_IP=$(lxc list pqc-cli-2604 -c 4 --format csv | awk '{print $1}')
echo "pqc-pki-2604 IPv4 = $PKI_IP"
echo "pqc-cli-2604 IPv4 = $CLI_IP"
```

憑證的 SAN 與 OCSP 的網址會用 `pki.example.com`，所以兩個容器的 `/etc/hosts` 都要寫入對應，再用 `ping` 確認：

```bash
for c in pqc-pki-2604 pqc-cli-2604; do
  lxc exec "$c" -- bash -c "
    sed -i '/example\.com/d' /etc/hosts
    printf '%s\tpki.example.com\n%s\tcli.example.com\n' '$PKI_IP' '$CLI_IP' >> /etc/hosts
  "
done
lxc exec pqc-cli-2604 -- ping -c 2 pki.example.com
lxc exec pqc-pki-2604 -- ping -c 2 cli.example.com
```

```text
pqc-pki-2604 IPv4 = 192.0.2.40
pqc-cli-2604 IPv4 = 192.0.2.41
PING pki.example.com (192.0.2.40) 56(84) bytes of data.
64 bytes from pki.example.com (192.0.2.40): icmp_seq=1 ttl=64 time=0.148 ms
64 bytes from pki.example.com (192.0.2.40): icmp_seq=2 ttl=64 time=0.095 ms

--- pki.example.com ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1047ms
rtt min/avg/max/mdev = 0.095/0.121/0.148/0.026 ms
PING cli.example.com (192.0.2.41) 56(84) bytes of data.
64 bytes from cli.example.com (192.0.2.41): icmp_seq=1 ttl=64 time=0.052 ms
64 bytes from cli.example.com (192.0.2.41): icmp_seq=2 ttl=64 time=0.052 ms

--- cli.example.com ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1047ms
rtt min/avg/max/mdev = 0.052/0.052/0.052/0.000 ms
```

確認 `pqc-pki-2604` 的 OpenSSL 版本、`nginx` 的來源，以及支援的 ML-DSA 演算法：

```bash
lxc exec pqc-pki-2604 -- bash -c '
  apt-get update -qq
  openssl version
  apt-cache policy openssl nginx
  openssl list -signature-algorithms | grep -iE "ML-DSA|mldsa"
'
```

OpenSSL 是 3.5.5，`openssl` 和 `nginx`（1.28.3）都來自 `main`，簽章演算法清單有 `ML-DSA-44`、`ML-DSA-65`、`ML-DSA-87`。

### 步驟 2：建目錄，寫 ca.cnf

兩套 PKI（ECDSA 當對照組、ML-DSA 當實驗組）的結構完全一樣，各有 `root` 和 `int`（簽發憑證）兩層。先建目錄和 `openssl ca` 需要的資料庫檔案：

```bash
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

每一層都寫一份 `ca.cnf`。重點是前面提過的：`[ CA_default ]` 設 `default_md = default`，`[ req ]` 不寫 `default_md`。另外定義根憑證、簽發憑證（`pathlen:0`）、伺服器憑證、OCSP 簽署憑證與 CRL 的延伸欄位：

```bash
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
DNS.1 = pki.example.com
IP.1  = $PKI_IP
EOF
  done
done
grep -n 'default_md' /root/pqc-pki/mldsa/root/ca.cnf
EOS
```

`server_cert` 的 `keyUsage` 只放 `digitalSignature`，不要放 `keyEncipherment`，那是 RSA 加密時代的用途，TLS 1.3 的伺服器憑證只用來簽章。

### 步驟 3：建 ECDSA 對照組

先建 ECDSA P-256 的根憑證和簽發憑證，再由簽發憑證簽出 Nginx 用的伺服器憑證、OCSP 簽署憑證，以及一張之後要撤銷的測試憑證：

```bash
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
    -subj "/CN=pki.example.com" -out "$INT/certs/server.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions server_cert \
    -days 365 -notext -in "$INT/certs/server.csr" -out "$INT/certs/server.crt"
  cat "$INT/certs/server.crt" "$INT/certs/ca.crt" > "$INT/certs/server-fullchain.crt"

  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$INT/private/ocsp.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/ocsp.key" -new \
    -subj "/CN=ocsp-ecdsa.example.com" -out "$INT/certs/ocsp.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions ocsp_cert \
    -days 365 -notext -in "$INT/certs/ocsp.csr" -out "$INT/certs/ocsp.crt"

  # 4. 加發一張待撤銷測試憑證
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$INT/private/revoked-test.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/revoked-test.key" -new \
    -subj "/CN=revoked-ecdsa.example.com" -out "$INT/certs/revoked-test.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions server_cert \
    -days 365 -notext -in "$INT/certs/revoked-test.csr" -out "$INT/certs/revoked-test.crt"

  openssl verify -CAfile "$INT/certs/ca-chain.crt" "$INT/certs/server.crt"
'
```

### 步驟 4：建純 ML-DSA 的憑證機構

流程完全一樣，只是金鑰換成 ML-DSA：根憑證用 `ML-DSA-87`（等級 5），簽發憑證與葉片憑證用 `ML-DSA-65`（等級 3）。這樣配的原因是根憑證壽命長，也比較少在 TLS 握手裡傳送，用最高強度比較划算；簽發憑證和葉片憑證每次握手都要傳，用等級 3 比較省頻寬。`openssl req` 與 `openssl ca` 在 3.5.5 遇到 ML-DSA 會忽略額外指定的 `-sha256`，所以指令裡不需要寫雜湊。

```bash
lxc exec pqc-pki-2604 -- bash -c '
  set -e
  ROOT=/root/pqc-pki/mldsa/root
  INT=/root/pqc-pki/mldsa/int

  # 1. ML-DSA-87 Root CA 金鑰與自簽根憑證
  openssl genpkey -algorithm ML-DSA-87 -out "$ROOT/private/ca.key"
  openssl req -config "$ROOT/ca.cnf" -key "$ROOT/private/ca.key" -new -x509 -days 3650 \
    -extensions v3_ca -subj "/CN=Ubuntu PQC Lab ML-DSA-87 Root CA" -out "$ROOT/certs/ca.crt"

  # 2. ML-DSA-65 Issuing CA (由 ML-DSA-87 Root CA 簽發)
  openssl genpkey -algorithm ML-DSA-65 -out "$INT/private/ca.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/ca.key" -new \
    -subj "/CN=Ubuntu PQC Lab ML-DSA-65 Issuing CA" -out "$INT/certs/int.csr"
  openssl ca -batch -config "$ROOT/ca.cnf" -extensions v3_intermediate_ca \
    -days 1825 -notext -in "$INT/certs/int.csr" -out "$INT/certs/ca.crt"
  cat "$INT/certs/ca.crt" "$ROOT/certs/ca.crt" > "$INT/certs/ca-chain.crt"

  # 3. ML-DSA-65 Server 憑證、OCSP Responder 憑證與待撤銷測試憑證
  openssl genpkey -algorithm ML-DSA-65 -out "$INT/private/server.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/server.key" -new \
    -subj "/CN=pki.example.com" -out "$INT/certs/server.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions server_cert \
    -days 365 -notext -in "$INT/certs/server.csr" -out "$INT/certs/server.crt"
  cat "$INT/certs/server.crt" "$INT/certs/ca.crt" > "$INT/certs/server-fullchain.crt"

  openssl genpkey -algorithm ML-DSA-65 -out "$INT/private/ocsp.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/ocsp.key" -new \
    -subj "/CN=ocsp-mldsa.example.com" -out "$INT/certs/ocsp.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions ocsp_cert \
    -days 365 -notext -in "$INT/certs/ocsp.csr" -out "$INT/certs/ocsp.crt"

  openssl genpkey -algorithm ML-DSA-65 -out "$INT/private/revoked-test.key"
  openssl req -config "$INT/ca.cnf" -key "$INT/private/revoked-test.key" -new \
    -subj "/CN=revoked-mldsa.example.com" -out "$INT/certs/revoked-test.csr"
  openssl ca -batch -config "$INT/ca.cnf" -extensions server_cert \
    -days 365 -notext -in "$INT/certs/revoked-test.csr" -out "$INT/certs/revoked-test.crt"

  openssl verify -CAfile "$INT/certs/ca-chain.crt" "$INT/certs/server.crt"
  openssl x509 -in "$INT/certs/server.crt" -noout -text | grep -E "Issuer:|Subject:|Public Key Algorithm:|Signature Algorithm:"
'
```

兩條憑證鏈都通過 `openssl verify`，ML-DSA 的伺服器憑證內容如下（我只留下相關的幾行）：

```text
/root/pqc-pki/ecdsa/int/certs/server.crt: OK
/root/pqc-pki/mldsa/int/certs/server.crt: OK
        Signature Algorithm: ML-DSA-65
        Issuer: CN=Ubuntu PQC Lab ML-DSA-65 Issuing CA
        Subject: CN=pki.example.com
            Public Key Algorithm: ML-DSA-65
    Signature Algorithm: ML-DSA-65
```

### 步驟 5：量金鑰、憑證與憑證鏈的大小

PEM 檔經過 Base64 編碼，會比原始大小多出約三分之一，會影響比較。所以我把金鑰和憑證都轉成 DER（二進位）格式再量。「TLS 憑證鏈」是伺服器在握手時實際傳送的內容，也就是葉片憑證加簽發憑證（根憑證由用戶端預先信任，不用傳）：

```bash
lxc exec pqc-pki-2604 -- bash -c '
  mkdir -p /tmp/pqc-size-bench
  cd /tmp/pqc-size-bench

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

```text
項目                      Priv(B)     Pub(B)  Cert_DER(B)   TLS_Chain_DER(B)
ECDSA P-256 (Leaf+Int)          121         91          583               1011
ML-DSA-65 (Leaf/Int)           4098       1974         5716              12594
ML-DSA-87 (Root CA)            4962       2614         7530 N/A (Root offline)
```

單張葉片憑證從 583 bytes 變成 5,716 bytes，約 9.8 倍；伺服器握手要傳的憑證鏈從 1,011 bytes 變成 12,594 bytes，約 12.5 倍。乙太網路一般的單一封包 MTU 是 1,500 bytes，扣掉標頭後承載約 1,460 bytes，我用這個數字估算，12,594 bytes 的憑證鏈要分成大約 9 個 TCP 封包。這是算出來的，我沒有抓封包。沿途的防火牆與負載平衡器能不能處理這麼大的 `Certificate` 訊息，要自己測。

### 步驟 6：CRL 變大多少，1 筆與 1,000 筆撤銷

**CRL**（Certificate Revocation List，憑證撤銷清單）是 CA 簽章過的一份清單，列出被撤銷的憑證序號。

先在兩套簽發憑證機構各撤銷 1 筆測試憑證，產生 CRL，並把 `index.txt` 備份成 `index.txt.1rev`，等一下做完 1,000 筆的測試可以還原：

```bash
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

再來是 1,000 筆撤銷。保留剛才那 1 筆真的撤銷，另外在 `index.txt` 寫入 999 筆格式正確的撤銷紀錄，湊成 1,000 筆，各自產生 CRL 後，把 `index.txt` 還原：

```bash
lxc exec pqc-pki-2604 -- bash -c '
  set -e
  for fam in ecdsa mldsa; do
    INT="/root/pqc-pki/$fam/int"
    seq 10000 10998 | awk "{printf \"R\t271214000000Z\t261214000000Z,keyCompromise\t%08X\tunknown\t/CN=crl-bench-%04d.example.com\n\", \$1, \$1}" >> "$INT/index.txt"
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

```text
[ecdsa] index.txt revoked count = 1000
[mldsa] index.txt revoked count = 1000
CRL 規模               ECDSA_DER(B) MLDSA65_DER(B) 差額/倍數
1 筆撤銷 CRL                         253         3501    +3248 B (13.84x)
1,000 筆撤銷 CRL                   35223        38469    +3246 B (1.09x)
```

| CRL | ECDSA P-256 | ML-DSA-65 | 差額 |
| --- | --- | --- | --- |
| 1 筆撤銷 | 253 bytes | 3,501 bytes | +3,248 bytes（約 13.8 倍） |
| 1,000 筆撤銷 | 35,223 bytes | 38,469 bytes | +3,246 bytes（約 1.09 倍） |

兩個差額幾乎一樣，都是約 3.2 KB，就是 ML-DSA-65 和 ECDSA 兩個簽章的大小差。所以撤銷筆數很少時，CRL 變大的倍數看起來很嚇人；筆數多的時候，多出來的只是同一份簽章差額。

### 步驟 7：OCSP 回應變大多少

**OCSP**（Online Certificate Status Protocol，線上憑證狀態協定）讓用戶端問 CA「這張憑證現在還有效嗎」，每次回應都有簽章，回應裡預設還會附上 OCSP 簽署憑證。

先試一個錯誤的參數。在 ML-DSA 的 OCSP responder 加上 `-rmd sha256`，確認會失敗：

```bash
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

```text
Responder Error: internalerror (2)
ACCEPT 0.0.0.0:18888 PID=812
ocsp: waiting for OCSP client connections...
ocsp: received request, 1st line: POST / HTTP/1.0
ocsp: sending response, 1st line: HTTP/1.0 200 OK
40D7A16234720000:error:1C80007A:Provider routines:ml_dsa_digest_signverify_init:invalid digest:../providers/implementations/signature/ml_dsa_sig.c:163:Explicit digest not supported for ML-DSA operatio
Responder Error: internalerror (2)
```

`Explicit digest not supported for ML-DSA operations`：不能對 ML-DSA 指定外部的雜湊。正確做法是不傳 `-rmd`。

把查詢要用的公開憑證送到用戶端。只送公開的憑證，不送私鑰：

```bash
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

依序量三種回應。我在 `pqc-pki-2604` 的 8888 埠依序啟動三種 OCSP responder，讓用戶端同時問 `server.crt`（預期 `good`）和 `revoked-test.crt`（預期 `revoked`），把回應存成 DER 檔再量大小：

1. ECDSA P-256，預設（回應內附完整的 OCSP 簽署憑證）。
2. ML-DSA-65，預設（內附 ML-DSA-65 的簽署憑證）。
3. ML-DSA-65 加 `-resp_no_certs`（回應不附簽署憑證，用戶端事先拿到憑證，用 `-VAfile` 驗章）。

第一種，ECDSA：

```bash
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
    -url http://pki.example.com:8888 -CAfile "$D/ca-chain.crt" \
    -respout /tmp/pqc-ocsp-cli/ocsp_ecdsa_default.der
'
```

第二種，ML-DSA-65 預設：

```bash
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
    -url http://pki.example.com:8888 -CAfile "$D/ca-chain.crt" \
    -respout /tmp/pqc-ocsp-cli/ocsp_mldsa65_default.der
'
```

第三種，加 `-resp_no_certs`，最後彙整大小，再停掉 responder：

```bash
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
    -url http://pki.example.com:8888 -CAfile "$D/ca-chain.crt" -VAfile "$D/ocsp.crt" \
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

三種模式，查詢結果都是 `server.crt` 為 `good`、`revoked-test.crt` 為 `revoked`，`Response verify OK`。我只保留 ECDSA 與 ML-DSA 預設模式的結果各一段，並接著放大小比較表：

```text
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

OCSP 回應模式                      DER(B) 相較 ECDSA 倍數
ECDSA P-256 (預設內嵌憑證)                      901          1.00x
ML-DSA-65 (預設內嵌憑證)                       9272         10.29x
ML-DSA-65 (-resp_no_certs)                     3679          4.08x
Response verify OK
```

同時查兩張憑證時，ML-DSA-65 的 OCSP 回應預設是 9,272 bytes，ECDSA 是 901 bytes，約 10.3 倍。加上 `-resp_no_certs` 之後降到 3,679 bytes，約 4.1 倍。少掉的 5,593 bytes（9,272 − 3,679）就是原本附在回應裡的 OCSP 簽署憑證。

### 步驟 8：Nginx 同時掛 ECDSA 與 ML-DSA 兩組憑證

在 `pqc-pki-2604` 安裝 Nginx，把兩套 PKI 的伺服器憑證鏈和私鑰複製到 `/etc/nginx/ssl-pqc/`：

```bash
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

把兩個根憑證送到用戶端，做一個只有 ML-DSA 根憑證的信任檔，和一個 ECDSA 加 ML-DSA 雙根的信任檔：

```bash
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

設定兩個站台：

- **8443**：只掛 ML-DSA-65 憑證，`ssl_ecdh_curve X25519MLKEM768:MLKEM1024;`，只接受混合式或純後量子的金鑰交換。
- **443**：同時掛 ECDSA 與 ML-DSA-65 兩組憑證，金鑰交換再加上 `X25519` 和 `prime256v1`，讓傳統用戶端也能連。

```bash
lxc exec pqc-pki-2604 -- bash -c '
  rm -f /etc/nginx/sites-enabled/default
  cat > /etc/nginx/sites-available/pqc-combo-b.conf << "EOF"
server {
    listen 8443 ssl;
    listen [::]:8443 ssl;
    server_name pki.example.com;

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
    server_name pki.example.com;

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

從用戶端測試。`-verify_return_error` 讓驗證失敗就直接中斷，不會放過斷掉的憑證鏈。測試 A 連 8443，用 `-sigalgs mldsa65`，分別指定混合式的 `X25519MLKEM768` 和純後量子的 `MLKEM1024`：

```bash
lxc exec pqc-cli-2604 -- bash -c '
  echo "=== Test A1 (:8443 X25519MLKEM768 + ML-DSA-65) ==="
  openssl s_client -connect pki.example.com:8443 -tls1_3 \
    -CAfile /tmp/pqc-roots/mldsa-root.crt -verify_return_error \
    -groups X25519MLKEM768 -sigalgs mldsa65 </dev/null 2>&1 \
    | grep -E "subject=|issuer=|Peer signature type|Server Temp Key|Negotiated TLS1.3 group|Verification:"

  echo "=== Test A2 (:8443 Pure MLKEM1024 + ML-DSA-65) ==="
  openssl s_client -connect pki.example.com:8443 -tls1_3 \
    -CAfile /tmp/pqc-roots/mldsa-root.crt -verify_return_error \
    -groups MLKEM1024 -sigalgs mldsa65 </dev/null 2>&1 \
    | grep -E "Peer signature type|Negotiated TLS1.3 group|Verification:"
'
```

測試 B 連 443，分別用 `-sigalgs mldsa65`（模擬支援後量子簽章的用戶端）和 `-sigalgs ecdsa_secp256r1_sha256`（模擬只認傳統簽章的用戶端），看 Nginx 會給哪一組憑證：

```bash
lxc exec pqc-cli-2604 -- bash -c '
  echo "=== Test B1 (:443 -sigalgs mldsa65) ==="
  openssl s_client -connect pki.example.com:443 -tls1_3 \
    -CAfile /tmp/pqc-roots/dual-roots.crt -verify_return_error \
    -sigalgs mldsa65 </dev/null 2>&1 \
    | grep -E "issuer=|Peer signature type|Negotiated TLS1.3 group|Verification:"

  echo "=== Test B2 (:443 -sigalgs ecdsa_secp256r1_sha256) ==="
  openssl s_client -connect pki.example.com:443 -tls1_3 \
    -CAfile /tmp/pqc-roots/dual-roots.crt -verify_return_error \
    -sigalgs ecdsa_secp256r1_sha256 </dev/null 2>&1 \
    | grep -E "issuer=|Peer signature type|Negotiated TLS1.3 group|Verification:"
'
```

```text
=== Test A1 (:8443 X25519MLKEM768 + ML-DSA-65) ===
subject=CN=pki.example.com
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
```

8443 同時接受混合式和純後量子的金鑰交換，憑證簽章是 `mldsa65`，驗證通過。443 依用戶端能接受的簽章演算法給不同的憑證鏈：要 `mldsa65` 就拿到 ML-DSA-65，要 ECDSA 就拿到 ECDSA，兩種都通過驗證。

### 步驟 9：ML-DSA 檔案簽章，要用 pkeyutl，不是 dgst

最後回到一個日常會遇到的問題：用 `openssl dgst -sha256 -sign` 對檔案簽章是很多人的習慣。對 ML-DSA 會怎樣？我用剛才的 ML-DSA-65 伺服器金鑰試：

```bash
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

```text
=== 負向實測：openssl dgst -sha256 -sign ===
Error setting context
40B7A3DD0B730000:error:1C80007A:Provider routines:ml_dsa_digest_signverify_init:invalid digest:../providers/implementations/signature/ml_dsa_sig.c:163:Explicit digest not supported for ML-DSA operatio
[預期失敗] dgst -sha256 不適用於純 ML-DSA
=== 正向實測：openssl pkeyutl -sign -rawin / -verify ===
Signature Verified Successfully
-rw-r--r-- 1 root root 3.3K Dec 14 04:22 /tmp/mldsa65.sig
```

`dgst -sha256 -sign` 失敗，錯誤訊息和 OCSP 的 `-rmd sha256` 一樣；`pkeyutl -sign -rawin` 簽章與驗章都成功。

### 步驟 10：清除環境

```bash
rm -rf /tmp/pqc-host-stage
lxc delete --force pqc-pki-2604 pqc-cli-2604
lxc list pqc-
```

### 系列小結

六章做下來，我自己整理了幾個想記住的點：

- 看系統支援什麼，和看連線實際用了什麼，是兩件事。 第 1 章看 `openssl list` 與 `ssh -Q kex`，第 3 章要用 `ssh -vv` 和 `openssl s_client` 才看得到協商的結果。
- 26.04 開箱就有 ML-KEM、ML-DSA，SSH 與 Nginx 的混合式金鑰交換不用裝外掛。 24.04 要靠自己編譯的外掛，而且只有吃 `OPENSSL_CONF` 的 OpenSSL 程式受益，OpenSSH 不會因此改變。
- 金鑰交換和憑證簽章可以分開換。 第 3、5 章金鑰交換已經是混合式，憑證仍是 ECDSA；第 6 章才把簽章換成 ML-DSA。
- 後量子的簽章讓憑證相關的檔案明顯變大。 憑證鏈從 1,011 bytes 變成 12,594 bytes；少筆 CRL 是 13.8 倍，1,000 筆時只剩 1.09 倍；OCSP 回應約 10.3 倍，不附簽署憑證後約 4.1 倍。
- 工具的用法也會變。 ML-DSA 不能指定外部雜湊，`openssl dgst -sha256 -sign`、`openssl ocsp -rmd sha256` 都會失敗，要改用 `pkeyutl -rawin` 和不傳 `-rmd`。
- 私鑰可以不放硬碟。 第 5 章的做法需要處理 `www-data` 權限和 `systemd` 環境變數，這兩個都是實際會卡住的地方。

這個系列都是實驗室環境：用的是自簽憑證、SoftHSM2 和 `openssl ca`，沒有涵蓋正式 PKI 需要的自動化、高可用和審批流程，網路相容性也只在同一台機器的容器之間測過，沒有測沿途真實的防火牆與負載平衡器。
