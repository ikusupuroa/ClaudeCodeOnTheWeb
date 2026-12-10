---
title: Ubuntu 加速後量子密碼學轉換：SSH 與 TLS 預設混合金鑰交換，簽章與 Secure Boot 還在鋪路
pubDate: 2026-12-09
canonicalTitle: Accelerating Ubuntu’s post-quantum cryptography transition
canonicalUrl: https://canonical.com/blog/ubuntu-post-quantum-cryptography
canonicalAuthor: Ijlal Loutfi
canonicalPubDate: 2026-12-08T12:59:56Z
sourceFeed: Canonical Blog
summary: Canonical 說明 Ubuntu 的後量子密碼學（PQC）進度：金鑰交換優先，Ubuntu 26.04 LTS 起 SSH 與 TLS 預設支援 X25519 加 ML-KEM-768 的混合方案；ML-DSA 與 SLH-DSA 簽章可由 OpenSSL 使用；預設的 ca-certificates 還沒有後量子根憑證，APT 的套件庫簽章仍是 RSA-4096，Ubuntu 26.10 可驗證本機建置核心模組的 ML-DSA 簽章，Secure Boot 要等韌體先支援。路線圖分四個階段，完整的 LTS 交付在 Ubuntu 28.04 LTS。
takeaway: 這篇把後量子轉換拆成兩個時程不同的問題：傳輸中的資料（金鑰交換）有「先錄下來、日後解密」的風險，所以先做；簽章與信任錨的壽命長達 10 到 15 年，所以要慢慢鋪。對一般使用者，最實際的是 26.04 LTS 的 SSH 與 TLS 預設已經支援混合金鑰交換；對管理者，要注意韌體、shim、復原媒體這條開機鏈的啟用順序。
tags:
  - Security
  - Ubuntu
---

## ikusupuroa 觀點

### 1. 先懂幾個名詞

- **PQC**（Post-Quantum Cryptography，後量子密碼學）：設計來同時抵抗傳統電腦與量子電腦攻擊的演算法。
- **harvest now, decrypt later**（現在先錄，之後再解）：攻擊者先把加密的連線紀錄下來長期保存，等到有夠強的量子電腦再回頭破解。
- **金鑰交換**（key exchange）：兩端建立共用密鑰的步驟，SSH 與 TLS 連線都有。
- **混合方案**（hybrid）：把傳統演算法（像 X25519）與後量子演算法（像 ML-KEM-768）合在一起，攻擊者要同時破解兩者才能破壞連線。
- **ML-KEM、ML-DSA、SLH-DSA**：NIST 在 2024 年發布的前三個後量子標準。ML-KEM 做金鑰封裝，ML-DSA 是主要的數位簽章標準，SLH-DSA 是保守的雜湊式簽章，多用在韌體與特殊簽章場景。
- **信任錨**（trust anchor）：簽章驗證的起點，像韌體、套件庫與裝置註冊表裡內嵌的根憑證與金鑰。
- **Secure Boot**：開機時逐層檢查簽章，確認載入的是受信任的開機軟體與 kernel。
- **shim、GRUB**：Ubuntu 在 UEFI 系統上開機鏈的元件，韌體驗證 shim，shim 驗證 GRUB，GRUB 再請 shim 驗證 kernel。
- **MOK**（Machine Owner Key）：機器擁有者自己註冊的簽章金鑰，用來簽署本機建置的 kernel 模組。

### 2. 值得注意的地方：兩個問題，兩種時程

原文的出發點是，美國國家安全局（NSA）最近呼籲國家安全系統立即採用後量子密碼學，同時 OpenAI、Anthropic 等 AI 實驗室主導的獨立密碼分析評估，也再次提醒傳統公開金鑰演算法有失效的時間表。原文同時說，目前的發現沒有對已部署的標準造成立即的營運威脅，只是加強了「為將來的量子能力強化基礎設施」的急迫性。

原文把轉換拆成兩個風險與時程完全不同的問題：

| 問題 | 風險 | 原文的結論 |
| --- | --- | --- |
| 傳輸中的資料（金鑰交換） | 今天錄下的敏感通訊可以長期保存，等量子電腦出現再回頭解出密鑰；之後才升級協定，只保護未來的連線，已錄下的無法補救 | 先立刻把混合金鑰交換設為預設 |
| 軟體與身分（簽章與信任錨） | 簽章被破解只在量子電腦運作時才能被利用，但信任錨（韌體、套件庫、裝置註冊表）的生命週期長達 10 到 15 年 | 要鋪較長的路 |

我覺得這個拆法很有用：「後量子」不是一個開關，而是一串各自要處理的環節，所以後面的內容才會分成金鑰交換、簽章與憑證、APT、kernel 模組、Secure Boot 逐項講。

### 3. 金鑰交換：SSH 與 TLS 已經預設

原文說，因為今天送出的敏感資料可能要保密幾十年，所以優先處理金鑰交換。各版本的狀況：

| 版本 | 原文的說明 |
| --- | --- |
| Ubuntu 26.04 LTS | 出貨 OpenSSL 3.5 與 OpenSSH 10.2，在雙方相容時，預設支援 X25519 加 ML-KEM-768 的混合金鑰交換 |
| Ubuntu 26.10 | 延續到 OpenSSL 4.0 與 OpenSSH 10.5 |
| Ubuntu 24.04 LTS | OpenSSH 另外支援較早的 sntrup761 混合交換；Canonical 正在把 OpenSSL 3.5 backport 到 24.04 LTS |

本站〈[Ubuntu 26.04 LTS 上架 Amazon WorkSpaces](../ubuntu-26-04-lts-amazon-workspaces/)〉也提到過 OpenSSH 10.2 預設混合式後量子金鑰交換，〈[Ubuntu 26.10 資安總整理](../ubuntu-26-10-security/)〉談 26.10 的 OpenSSL 4.0。

### 4. 簽章與憑證：能用，但信任鏈還沒準備好

- **OpenSSL**：26.04 LTS 與 26.10 已經提供 ML-DSA 與 SLH-DSA，應用程式可以自己建立與驗證簽章。公開的 HTTPS 服務啟用混合金鑰交換時，可以繼續用原本的憑證；自建私有憑證機構、又能管理信任它的用戶端時，雙方都支援的話也可以部署 ML-DSA 憑證。
- **ca-certificates**：Ubuntu 預設的套件裡沒有後量子的根憑證，公開 TLS 的根來自 Mozilla，其政策允許 RSA 與 ECDSA。Mozilla 在 12 月 3 日公布了後量子驗證的計畫，傾向 Merkle Tree Certificates，還沒有公開信任的日期。系統信任存放區的變更會透過 `ca-certificates` 套件的一般更新送到現有版本，不需要升級 Ubuntu；但如果公開網路採用新的憑證格式，驗證憑證的應用程式也要有軟體支援。
- **APT**：Ubuntu 26.10 的主套件庫有 Sequoia，APT 用它的 sqv 工具驗證套件庫簽章，但 Canonical 的套件庫簽章基礎設施仍用 RSA-4096 簽署中繼資料。要換成後量子簽章，還得把驗證支援與信任金鑰送到已部署的機器上，而且是在它們還能用現有信任鏈驗證更新的時候。原文說正在為 Ubuntu 28.04 LTS 以後規劃重大的套件簽章基礎設施更新，以取得更大的密碼學彈性。

### 5. kernel 模組與 Secure Boot

- **kernel 模組**：Ubuntu 26.10 啟用 Linux 7.0 引進的 ML-DSA 模組驗證。在 Secure Boot 開啟時，驅動發行者可以用 ML-DSA 簽署本機建置的模組，把憑證註冊成 MOK，讓執行中的 kernel 在載入時驗證。但 Canonical 預先建置的模組（包含 NVIDIA 的模組）仍然是傳統簽章，Ubuntu 的 kernel 映像檔本身也是傳統簽章。
- **Secure Boot**：第一道檢查在機器的韌體，所以 Canonical 正與硬體夥伴合作，把後量子簽章帶進開機流程。原文舉的例子很直接：如果韌體只能驗傳統簽章，而 Ubuntu 出貨只用後量子金鑰簽署的 shim，韌體會拒絕載入，Ubuntu 就永遠開不了機。

所以啟用順序很重要：先由硬體廠商提供機器現在就能驗證的韌體更新，更新後的韌體要認得新演算法，新的簽章金鑰要註冊為受信任，這時機器才能開機進入只有後量子簽章的 shim。淘汰舊金鑰之前，操作者也要測試復原媒體，因為復原媒體裡可能還是舊的 shim。

評估新機器的人，原文建議問 OEM：出貨的韌體實作了哪些能力，哪些可以靠更新加入。

### 6. 還有哪些疑問

> **待確認**：原文說正在把 OpenSSL 3.5 backport 到 Ubuntu 24.04 LTS，但沒有說明時程，也沒有說明 22.04 LTS 是否有計畫。

> **待確認**：原文說路線圖有四個階段（密碼學清查與狀態透明、工具與套件庫啟用、Ubuntu 28.04 LTS 的完整 LTS 交付、廣泛的生態系採用），但沒有說明各階段的時間與具體交付項目。

> **本站補充**：原文沒有說明怎麼確認連線實際用了混合金鑰交換。TLS 的部分，本站技術筆記〈[在 Ubuntu 26.04 的 Nginx 驗證 TLS 1.3 混合式後量子金鑰交換](../../notes/ubuntu-pqc-nginx-hybrid-key-exchange/)〉用 `openssl s_client` 實測過：混合式連線會顯示 `Negotiated TLS1.3 group: X25519MLKEM768`。SSH 的部分本站沒有驗證。

## 原文精華導讀

### 背景

- 美國 NSA 最近的建議呼籲國家安全系統立即採用後量子密碼學；同時 OpenAI、Anthropic 等 AI 實驗室主導的獨立密碼分析評估，強調傳統公開金鑰演算法面臨明確的失效時間表。目前的發現沒有對已部署標準造成立即的營運威脅，但強化了對未來量子能力加強防護的急迫性。
- Canonical 支持加速遷移到後量子密碼學。從 Ubuntu 26.04 LTS 開始，一路到 26.10，混合後量子金鑰交換已成為系統預設，在網路層、密碼學函式庫與平台驗證機制上建立基礎。

### 量子運算的影響與演算法

- 後量子密碼學的演算法設計目標，是同時抵抗傳統電腦與量子電腦的攻擊。夠強的量子電腦可能破解目前用來保護連線與驗證軟體的許多公開金鑰演算法。
- NIST 在 2024 年發布前三個後量子標準：ML-KEM（FIPS 203，金鑰封裝，TLS 交握增加約 1.1 KB 負擔）、ML-DSA（FIPS 204，主要數位簽章，簽章 2.4 到 4.6 KB，相較 RSA-2048 的 256 位元組）、SLH-DSA（FIPS 205）與 LMS／XMSS（保守的雜湊式簽章，用於韌體與特殊簽章場景）。
- 為降低新標準化演算法的實作風險，Canonical 部署混合方案，結合傳統演算法（X25519）與後量子演算法（ML-KEM-768），攻擊者必須同時破解兩者，過渡期間也符合嚴格的法規框架。

### 各層的進度

| 層面 | 原文的說明 |
| --- | --- |
| SSH 與 TLS 金鑰交換 | 26.04 LTS 有 OpenSSL 3.5 與 OpenSSH 10.2，預設支援 X25519 加 ML-KEM-768；26.10 延續到 OpenSSL 4.0 與 OpenSSH 10.5；24.04 LTS 有 sntrup761 混合交換，正在 backport OpenSSL 3.5 |
| 簽章與憑證 | 26.04 LTS 與 26.10 經 OpenSSL 提供 ML-DSA 與 SLH-DSA；預設 ca-certificates 沒有後量子根憑證；Mozilla 12 月 3 日公布後量子驗證計畫，傾向 Merkle Tree Certificates，尚無公開信任的日期 |
| APT 與套件庫簽章 | 26.10 有 Sequoia（sqv 驗證）；套件庫中繼資料仍用 RSA-4096 簽署；Ubuntu 28.04 LTS 以後規劃更新簽章基礎設施 |
| kernel 模組簽章 | 26.10 啟用 Linux 7.0 的 ML-DSA 模組驗證，本機建置的模組可用 ML-DSA 簽署並註冊 MOK；預先建置的模組（含 NVIDIA）與 kernel 映像檔仍是傳統簽章 |
| Secure Boot | 韌體先驗證 shim，shim 驗證 GRUB，GRUB 請 shim 驗證 kernel；UEFI 2.12 的提案涵蓋韌體如何公告密碼學能力、處理帶多重簽章的映像檔、更新信任資料庫 |

### 關於 Secure Boot 的細節

- 截至 2026 年 12 月，Microsoft 給韌體廠商的指引把 UEFI 2.12 視為即將出現；Microsoft 的指引使用結合 ML-DSA 與傳統演算法的複合簽章，並要求韌體獨立驗證每個簽章。
- 後續階段的 shim 與 GRUB 驗證路徑，原文附了上游 shim 發行頁與 GNU GRUB 2.14 文件。
- 啟用順序：硬體廠商先提供機器現在能驗證的韌體更新 → 更新後的韌體認得新演算法，新簽章金鑰註冊為受信任 → 機器才能開機進入只用後量子簽章的 shim；淘汰舊金鑰前要先測試復原媒體。

### 未來方向

原文說這週的指引為已在進行的工作增添急迫性。Ubuntu 的路線圖分四個階段：密碼學清查與狀態透明、工具與套件庫啟用、Ubuntu 28.04 LTS 的完整 LTS 交付、廣泛的生態系採用。Canonical 把密碼學彈性（crypto-agility）內建到 Ubuntu，讓管理者在密碼學標準持續演進時，能動態調整系統政策。

### 出處

- 原文：[Accelerating Ubuntu’s post-quantum cryptography transition](https://canonical.com/blog/ubuntu-post-quantum-cryptography)（Ijlal Loutfi，Canonical Blog，2026 年 12 月 8 日）
- 原文提到的延伸閱讀：[Ubuntu 26.04 LTS security updates](https://ubuntu.com/blog/ubuntu-26-04-lts-security-updates)、[Ubuntu 26.10 security](https://ubuntu.com/blog/ubuntu-26-10-security)、[Ubuntu 26.04 LTS release notes](https://documentation.ubuntu.com/release-notes/26.04/summary-for-lts-users/)、[OpenSSH PQ](https://www.openssh.com/pq.html)、[Mozilla 的後量子轉換計畫](https://blog.mozilla.org/en/mozilla/post-quantum-transition/)、[Ubuntu 的套件庫驗證](https://documentation.ubuntu.com/security/software-integrity/archive-verification/)、[kernel 模組簽章](https://www.kernel.org/doc/html/latest/admin-guide/module-signing.html)、[Ubuntu 的 Secure Boot](https://documentation.ubuntu.com/security/security-features/platform-protections/secure-boot/)
