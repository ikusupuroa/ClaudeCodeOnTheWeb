---
title: 第 1 章：用 LXD 開 24.04 與 26.04 兩個容器，比較後量子密碼學的支援
pubDate: 2026-12-17
summary: 在同一台 Ubuntu Desktop 上用 LXD 開 Ubuntu 24.04 與 26.04 兩個容器，先拍好乾淨的快照，再用 openssl 和 ssh 指令，以及一支檢查腳本，看兩個版本對後量子密碼學（PQC）的支援差在哪裡。
tags:
  - Security
  - Ubuntu
  - LXD
  - PQC
environment:
  - 宿主機：Ubuntu 26.04.1 LTS（Ubuntu Desktop）、LXD 6.10.3 LTS
  - Ubuntu 24.04.5 LTS（容器 pqc-2404）：OpenSSL 3.0.13、OpenSSH 9.6p1
  - Ubuntu 26.04.1 LTS（容器 pqc-2604）：OpenSSL 3.5.5、OpenSSH 10.2p1
references:
  - title: Accelerating Ubuntu’s post-quantum cryptography transition（Canonical Blog）
    url: https://canonical.com/blog/ubuntu-post-quantum-cryptography
  - title: OpenSSL 3.5 文件：openssl-s_client
    url: https://docs.openssl.org/3.5/man1/openssl-s_client/
---

> **僅供學習參考、使用風險自負。** 這個系列是我學習後量子密碼學（PQC）時做的實驗，不是 Canonical 的官方教學。所有實驗都在 LXD 容器裡做，不會改到宿主機的系統設定。

## 探討議題

我讀完 Canonical 談 Ubuntu 後量子密碼學轉換的文章（本站導讀：[〈Ubuntu 後量子密碼學轉換〉](../../../articles/ubuntu-post-quantum-cryptography-transition/)），裡面提到 26.04 LTS 起，SSH 與 TLS 預設支援混合式金鑰交換，24.04 LTS 則只有較早的 `sntrup761` 混合交換。我想自己確認：**同一台機器上，這兩個版本到底差在哪？**

這個系列會用同一套環境做六個實驗：

1. 這一章：建好兩個容器和乾淨的快照，比較兩個版本對 PQC 的支援。
2. 盤點系統裡用了哪些加密元件，做出一份 CBOM（密碼學物料清單）。
3. 在 26.04 實測 ML-DSA 簽章、SSH 與 Nginx 的混合式金鑰交換。
4. 在 24.04 自己編譯外掛，看能不能和 26.04 互通。
5. 把 Nginx 的私鑰放進 HSM（硬體安全模組），不放在硬碟上。
6. 建一套純 ML-DSA 的憑證機構，量 CRL 與 OCSP 變大多少。

先把幾個名詞講清楚，後面每一章都會用到：

- **PQC**（Post-Quantum Cryptography，後量子密碼學）：設計來同時抵抗傳統電腦與量子電腦攻擊的演算法。
- **KEM**（Key Encapsulation Mechanism，金鑰封裝機制）：兩端建立共用密鑰的方法。**ML-KEM** 是 NIST 標準化的 KEM（FIPS 203）。
- **混合式**（hybrid）金鑰交換：把傳統演算法（像 X25519）和後量子演算法（像 ML-KEM-768）合在一起，例如 `X25519MLKEM768`。
- **ML-DSA**（FIPS 204）與 **SLH-DSA**（FIPS 205）：NIST 標準化的後量子數位簽章。
- **KEX**（Key Exchange，金鑰交換）：SSH 連線開始時，雙方協商密鑰的步驟。
- **sntrup761**：OpenSSH 較早加入的混合式金鑰交換，不是 NIST 的 ML-KEM。

這一章只做「看」，不改任何服務設定。

## 實作筆記與畫面

### 步驟 1：安裝並初始化 LXD

LXD 是 Ubuntu 的系統容器管理工具，容器裡跑的是完整的 Ubuntu。檢查有沒有裝，沒有就用 snap 安裝：

```bash
snap list lxd || sudo snap install lxd
```

把目前的使用者加進 `lxd` 群組，之後執行 `lxc` 才不用每次加 `sudo`：

```bash
getent group lxd | grep -qwF "$USER" || sudo usermod -aG lxd "$USER"
newgrp lxd
```

第一次使用時，用最小設定初始化，LXD 會自動建好儲存池和虛擬網路橋接器 `lxdbr0`（已經初始化過的機器可以跳過）：

```bash
lxd init --minimal
lxc list pqc-
```

`lxc list pqc-` 只列出名稱開頭是 `pqc-` 的容器。現在還沒建，所以會是空表格，代表 LXD 正常回應。

### 步驟 2：建立兩個容器，拍乾淨快照

如果你的 LXD 有多個 project，建容器前先看目前用的是哪一個（標 `(current)` 的那個），避免建到別的 project：

```bash
lxc project list
```

用官方的 `ubuntu:` 映像檔建兩個容器，24.04 代表現有的主力版本，26.04 代表新版：

```bash
lxc launch ubuntu:24.04 pqc-2404
lxc launch ubuntu:26.04 pqc-2604
```

等兩個容器的 cloud-init（開機時的初始化工作）做完。太早拍快照，之後還原會回到還沒初始化完的狀態：

```bash
lxc exec pqc-2404 -- cloud-init status --wait
lxc exec pqc-2604 -- cloud-init status --wait
```

在改任何設定之前，各拍一張名叫 `clean-base` 的快照。之後每一章做壞了，都可以一行指令還原：

```bash
lxc snapshot pqc-2404 clean-base
lxc snapshot pqc-2604 clean-base
lxc list pqc-
```

`lxc list pqc-` 表格最右邊的 `SNAPSHOTS` 欄位，兩個容器都應該是 `1`。

### 步驟 3：比較 OpenSSL 與 OpenSSH 的 PQC 支援

先看兩個容器的系統版本與 OpenSSL 版本：

```bash
lxc exec pqc-2404 -- bash -c "grep PRETTY_NAME /etc/os-release && openssl version"
lxc exec pqc-2604 -- bash -c "grep PRETTY_NAME /etc/os-release && openssl version"
```

再看 KEM 演算法。我想確認有沒有 ML-KEM，以及混合式群組 `X25519MLKEM768`：

```bash
lxc exec pqc-2404 -- openssl list -kem-algorithms | grep -iE "ML-KEM|MLKEM|X25519MLKEM768" || echo "24.04 未原生支援 ML-KEM"
lxc exec pqc-2604 -- openssl list -kem-algorithms | grep -iE "ML-KEM|MLKEM|X25519MLKEM768"
```

然後看數位簽章演算法，找 ML-DSA 與 SLH-DSA：

```bash
lxc exec pqc-2404 -- openssl list -signature-algorithms | grep -iE "ML-DSA|SLH-DSA" || echo "24.04 未原生支援 ML-DSA / SLH-DSA"
lxc exec pqc-2604 -- openssl list -signature-algorithms | grep -iE "ML-DSA|SLH-DSA"
```

最後看 OpenSSH 用戶端支援的金鑰交換演算法，比較正式標準的 `mlkem768x25519` 和較早的 `sntrup761`：

```bash
lxc exec pqc-2404 -- bash -c "ssh -V; ssh -Q kex | grep -E 'mlkem|sntrup' || true"
lxc exec pqc-2604 -- bash -c "ssh -V; ssh -Q kex | grep -E 'mlkem|sntrup' || true"
```

這幾個指令的輸出合併在下面（24.04 在上、26.04 在下，`=== ... ===` 是分段標記）：

```text
=== 24.04 MANUAL ===
OpenSSL 3.0.13 30 Jan 2024 (Library: OpenSSL 3.0.13 30 Jan 2024)
  { 1.2.840.113549.1.1.1, 2.5.8.1.1, RSA, rsaEncryption } @ default
sntrup761x25519-sha512@openssh.com
=== 26.04 MANUAL ===
OpenSSL 3.5.5 27 Jan 2026 (Library: OpenSSL 3.5.5 27 Jan 2026)
  { 2.16.840.1.101.3.4.4.1, id-alg-ml-kem-512, ML-KEM-512, MLKEM512 } @ default
  { 2.16.840.1.101.3.4.4.2, id-alg-ml-kem-768, ML-KEM-768, MLKEM768 } @ default
  { 2.16.840.1.101.3.4.4.3, id-alg-ml-kem-1024, ML-KEM-1024, MLKEM1024 } @ default
  X25519MLKEM768 @ default
  X448MLKEM1024 @ default
  SecP256r1MLKEM768 @ default
  SecP384r1MLKEM1024 @ default
  { 2.16.840.1.101.3.4.3.17, id-ml-dsa-44, ML-DSA-44, MLDSA44 } @ default
  { 2.16.840.1.101.3.4.3.18, id-ml-dsa-65, ML-DSA-65, MLDSA65 } @ default
  { 2.16.840.1.101.3.4.3.19, id-ml-dsa-87, ML-DSA-87, MLDSA87 } @ default
  { 2.16.840.1.101.3.4.3.20, id-slh-dsa-sha2-128s, SLH-DSA-SHA2-128s } @ default
  { 2.16.840.1.101.3.4.3.21, id-slh-dsa-sha2-128f, SLH-DSA-SHA2-128f } @ default
  { 2.16.840.1.101.3.4.3.22, id-slh-dsa-sha2-192s, SLH-DSA-SHA2-192s } @ default
  { 2.16.840.1.101.3.4.3.23, id-slh-dsa-sha2-192f, SLH-DSA-SHA2-192f } @ default
  { 2.16.840.1.101.3.4.3.24, id-slh-dsa-sha2-256s, SLH-DSA-SHA2-256s } @ default
  { 2.16.840.1.101.3.4.3.25, id-slh-dsa-sha2-256f, SLH-DSA-SHA2-256f } @ default
  { 2.16.840.1.101.3.4.3.26, id-slh-dsa-shake-128s, SLH-DSA-SHAKE-128s } @ default
sntrup761x25519-sha512
sntrup761x25519-sha512@openssh.com
mlkem768x25519-sha256
```

整理成表格：

| 項目 | Ubuntu 24.04（OpenSSL 3.0.13、OpenSSH 9.6p1） | Ubuntu 26.04（OpenSSL 3.5.5、OpenSSH 10.2p1） |
| --- | --- | --- |
| ML-KEM 與混合式群組 | 沒有 | 有 `ML-KEM-512/768/1024`，以及 `X25519MLKEM768` 等混合式群組 |
| ML-DSA、SLH-DSA 簽章 | 沒有 | 有 |
| OpenSSH 金鑰交換 | 只有 `sntrup761x25519-sha512@openssh.com` | 有 `mlkem768x25519-sha256`，也保留 `sntrup761` |

### 步驟 4：用腳本一次檢查

上面的檢查我也寫成一支腳本，輸出會標成 `[PASS]`、`[WARN]`、`[INFO]`，方便兩台機器對照。腳本只讀資料，不會改系統設定，另外也會順便看有沒有裝 Nginx 或 `openssh-server`，以及它們有沒有動態連結系統的 `libssl`。

- 下載：[01_pqc_readiness_check.sh](../../../downloads/01_pqc_readiness_check.sh)

也可以在容器裡直接下載，再核對 SHA-256 檢查碼，確認檔案沒有被改動：

```bash
lxc exec pqc-2404 -- curl -fsSL https://ikusupuroa.github.io/ClaudeCodeOnTheWeb/downloads/01_pqc_readiness_check.sh -o /tmp/01_pqc_readiness_check.sh
lxc exec pqc-2604 -- curl -fsSL https://ikusupuroa.github.io/ClaudeCodeOnTheWeb/downloads/01_pqc_readiness_check.sh -o /tmp/01_pqc_readiness_check.sh
lxc exec pqc-2404 -- sha256sum /tmp/01_pqc_readiness_check.sh
```

檢查碼應該是：

```text
ac33b2e48e195e1ef817fd458258fcc24f61e35dad60c63446a8644426d84c25
```

先看過內容，再各自執行：

```bash
lxc exec pqc-2404 -- head -n 30 /tmp/01_pqc_readiness_check.sh
lxc exec pqc-2404 -- bash /tmp/01_pqc_readiness_check.sh
lxc exec pqc-2604 -- bash /tmp/01_pqc_readiness_check.sh
```

如果沒辦法連網，也可以在宿主機用 `lxc file push` 把腳本推進容器，再用同樣的方式執行。

下面是兩台容器的輸出，我只留下和 PQC 有關的部分，完整輸出還有作業系統、核心版本與 sshd 連結函式庫的資訊：

```text
=== 24.04 SCRIPT ===
=== 2. OpenSSL 版本與後量子 KEM 支援 ===
[INFO] OpenSSL 版本：OpenSSL 3.0.13 30 Jan 2024 (Library: OpenSSL 3.0.13 30 Jan 2024)
[WARN] openssl list -kem-algorithms 未包含 ML-KEM
[WARN] openssl list -kem-algorithms（與 -tls-groups）均未包含 X25519MLKEM768

=== 3. OpenSSL 後量子數位簽章支援 ===
[WARN] openssl list -signature-algorithms 未包含 ML-DSA
[WARN] openssl list -signature-algorithms 未包含 SLH-DSA

=== 4. OpenSSH 金鑰交換（KEX）支援 ===
[INFO] OpenSSH 用戶端版本：OpenSSH_9.6p1 Ubuntu-3ubuntu13.20, OpenSSL 3.0.13 30 Jan 2024
[WARN] ssh -Q kex 未包含正式標準 mlkem768x25519
[INFO] ssh -Q kex 包含早期草案混合 KEX：sntrup761x25519-sha512@openssh.com

=== 檢測摘要 ===
PASS: 0 | WARN: 5 | INFO: 8
整體判定：部分或全部 NIST 原生 PQC 能力尚未就緒（常見於 Ubuntu 24.04 LTS 基準環境，請依上方 [WARN] 項目對照升級或過渡方案）。
```

```text
=== 26.04 SCRIPT ===
=== 2. OpenSSL 版本與後量子 KEM 支援 ===
[INFO] OpenSSL 版本：OpenSSL 3.5.5 27 Jan 2026 (Library: OpenSSL 3.5.5 27 Jan 2026)
[PASS] openssl list -kem-algorithms 支援 X25519MLKEM768

=== 3. OpenSSL 後量子數位簽章支援 ===
[PASS] openssl list -signature-algorithms 支援 SLH-DSA（共偵測到 12 筆變體）

=== 4. OpenSSH 金鑰交換（KEX）支援 ===
[INFO] OpenSSH 用戶端版本：OpenSSH_10.2p1 Ubuntu-2ubuntu3.8, OpenSSL 3.5.5 27 Jan 2026
[PASS] ssh -Q kex 支援 NIST 正式標準混合 KEX：mlkem768x25519-sha256

=== 檢測摘要 ===
PASS: 5 | WARN: 0 | INFO: 8
整體判定：原生 PQC 核心演算法就緒（符合 Ubuntu 26.04 LTS / OpenSSL 3.5+ 與 OpenSSH mlkem768x25519 基線）。
```

24.04 是 5 個 `WARN`，26.04 是 5 個 `PASS`，和手動檢查的結果一致。

### 步驟 5：還原快照、停止容器

實驗中如果在容器裡裝了別的東西，用 `lxc restore` 一秒回到 `clean-base`：

```bash
lxc restore pqc-2404 clean-base
lxc restore pqc-2604 clean-base
```

這一輪還原後，我確認腳本檔 `/tmp/01_pqc_readiness_check.sh` 不見了，代表容器真的回到快照的狀態。暫時不用時，先把容器停掉，釋放宿主機的記憶體與 CPU：

```bash
lxc stop pqc-2404 pqc-2604
lxc list pqc-
```

```text
+----------+---------+------+------+-----------+-----------+
|   NAME   |  STATE  | IPV4 | IPV6 |   TYPE    | SNAPSHOTS |
+----------+---------+------+------+-----------+-----------+
| pqc-2404 | STOPPED |      |      | CONTAINER | 1         |
+----------+---------+------+------+-----------+-----------+
| pqc-2604 | STOPPED |      |      | CONTAINER | 1         |
+----------+---------+------+------+-----------+-----------+
```

### 這一章的小結

- 兩個容器各有一張 `clean-base` 快照，後面幾章可以反覆還原重用。
- 24.04 的 OpenSSL 3.0.13 沒有 ML-KEM、ML-DSA、SLH-DSA，OpenSSH 9.6p1 只有 `sntrup761` 混合式金鑰交換。
- 26.04 的 OpenSSL 3.5.5 有 ML-KEM、ML-DSA、SLH-DSA 和混合式群組，OpenSSH 10.2p1 支援 `mlkem768x25519-sha256`。
- 這一章只確認「系統支援哪些演算法」，還沒有確認服務連線時實際用了哪一個。這會在第 3 章驗證。

下一章要回答另一個問題：一台機器上，到底有哪些程式用了系統的 OpenSSL、哪些自己帶一套加密？
