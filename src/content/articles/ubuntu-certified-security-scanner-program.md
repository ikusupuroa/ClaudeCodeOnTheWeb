---
title: Canonical 推出 Ubuntu 資安掃描工具認證計畫：Grype、OSV-Scanner 等工具要先通過 Ubuntu 弱點資料的考核
pubDate: 2026-12-10
canonicalTitle: Canonical launches the Ubuntu Certified Security Scanner Program
canonicalUrl: https://canonical.com/blog/canonical-launches-the-ubuntu-certified-security-scanner-program
canonicalAuthor: Canonical
canonicalPubDate: 2026-12-09T09:00:00Z
sourceFeed: Canonical Blog
summary: Canonical 宣布 Ubuntu Certified Security Scanner Program。Canonical 自己跑評測，用公布的 USN 等資料檢查掃描工具有沒有正確辨識 Ubuntu 的套件、弱點與修補版本，包含 Ubuntu Pro 的 ESM 修補。首批通過的有 Anchore Syft、Trivy、OSV-SCALIBR、NetRise Turbine 與 Anchore Grype、Google OSV-Scanner。
takeaway: 弱點掃描報告準不準，一部分取決於工具懂不懂 Ubuntu 的版本字串與 backport 修補。這個認證計畫是 Canonical 把「Ubuntu 的標準答案」拿出來，逐一檢查掃描工具，我讀到的重點是它檢查的項目很具體，不只是掛名合作。
tags:
  - Security
  - Ubuntu Pro
---

## ikusupuroa 觀點

### 1. 先懂幾個名詞

- **SCA**（Software Composition Analysis，軟體組成分析）：找出一個映像檔或系統裡有哪些元件，並產出清單的工具。
- **SBOM**（Software Bill of Materials，軟體物料清單）：SCA 工具產出的元件清單，列出每個套件的名稱、版本與授權。
- **弱點掃描工具**（vulnerability scanner）：拿元件清單去比對，告訴你哪些元件有已知弱點。原文把它和 SCA 分開看待，兩者回答的問題不同。
- **誤報、漏報**（false positive、false negative）：誤報是工具說有弱點，其實已經修掉了；漏報是真的有弱點，工具沒報出來。
- **USN**（Ubuntu Security Notice，Ubuntu 安全公告）、**LSN**（Livepatch Security Notice，Livepatch 安全公告）：Canonical 公布的安全資料。OSV、OpenVEX、OVAL 是三種弱點資料的格式，原文說 Canonical 也用它們提供資料。
- **ESM**（Expanded Security Maintenance，延伸安全維護）：Ubuntu Pro 的一部分，原文說掃描工具要能正確處理透過 ESM 提供的修補。
- **Ubuntu Security Research Alliance**：Canonical 在 2024 年 12 月發起的合作，目的是讓 Ubuntu 的弱點資料在第三方掃描產品裡呈現得更準確。

### 2. 值得注意的地方：Canonical 自己動手評測

原文最明確的一點，是評測由 Canonical 自己執行，不是廠商自我聲明：

- 廠商先加入 Ubuntu Security Research Alliance，定期和 Canonical 開會，了解 Ubuntu 怎麼交付套件與修補。
- Canonical 針對每個支援中的 Ubuntu 版本，在接近真實的條件下測試每個工具，結果交給廠商，由廠商和 Canonical 一起補齊差距。
- 過關的工具會公開列出名單。原文強調評測結果不會依廠商調整，所以認證對每個工具的意義相同。
- Canonical 會定期重跑評測，抓出退步或進步，認證才不會變成一次性的標章。

涵蓋範圍也寫得很明確：

| 項目 | 原文的說明 |
| --- | --- |
| Ubuntu 版本 | Ubuntu LTS 從 14.04 LTS 到 26.04 LTS，以及 Ubuntu Core 16 到 26 |
| 評測對象 | deb 套件與 Ubuntu 映像檔 |
| 標準答案的來源 | Canonical 公布的安全資料：USN、LSN，以及 OSV、OpenVEX、OVAL 格式的資料 |

### 3. 值得注意的地方：兩類工具，檢查的東西不同

這是我覺得原文寫得最具體的一段，也最能看出「Ubuntu 的細節」在哪裡：

| 工具類型 | Canonical 拿什麼比對 | 檢查項目 |
| --- | --- | --- |
| SCA 工具 | 工具產出的 SBOM，對照同一個映像檔的已驗證內容 | 每個套件都找得到，名稱、版本、授權都正確；原文特別點出，要分清楚原始碼套件與二進位套件的名稱，以及帶有 backport 修補的 Ubuntu 版本字串 |
| 弱點掃描工具 | 工具回報的弱點，對照由 USN 建立的已驗證弱點清單 | 每個 CVE 回報在正確的套件上；Ubuntu 已經修掉的弱點沒有被標出來；修補版本正確，包含透過 ESM 提供的修補 |

原文提到的認證結果是：通過認證的工具，在 Ubuntu 上有較少的誤報與漏報，並且會清楚指出修補在哪裡，包含 ESM 提供的修補。

> **本站補充**：掃描報告可能出現這種狀況：版本字串看起來比較舊，其實發行版已經把修補 backport 進去了。原文把這個列為評測重點，代表它是掃描工具容易出錯的地方。這是本站的補充，不是原文的內容。

### 4. 對使用者的意義

原文的訴求是，使用者可以倚賴通過認證的掃描工具，在漏洞被發現與修補的速度因為 AI 而變快的時候，仍然看得到每台系統的準確狀態。背景是原文提到的兩邊動向：研究人員用 AI 更快找出多年前寫下的缺陷，Canonical 也把 AI 放進自己的 backport 與修補框架，讓修補同樣快速送到各個支援中的版本。

如果我在選工具，這份認證名單是一個可以參考的條件，至少知道該工具有被 Canonical 用 Ubuntu 自己的資料檢查過。不過原文沒有說沒通過認證的工具會怎麼樣，也沒有說明認證名單怎麼查（見下方疑問）。

> **本站補充**：台灣企業常把弱掃報告交給稽核或客戶，報告裡的誤報通常要逐筆解釋。工具如果能正確處理 Ubuntu 的版本字串與修補資訊，這部分的說明負擔應該會比較輕。這是本站的推測，原文沒有談到。

### 5. 還有哪些疑問

> **待確認**：原文說通過的工具會「公開列出」，但文中沒有附名單的位置。首批名單以原文提到的六個工具為準，後續怎麼查、多久更新，目前沒有答案。

> **待確認**：原文說認證工具的誤報與漏報較少，但沒有給評分標準，也沒有任何具體數字。

> **待確認**：原文說其他廠商現在就可以加入計畫，沒有說明加入的條件與流程。認證是否綁定工具的版本、版本更新後會不會重新評測，原文也沒有說明。

## 原文精華導讀

### 背景

2026 年 12 月 9 日，Canonical 在倫敦宣布推出 Ubuntu Certified Security Scanner Program。這個計畫認證符合 Canonical 品質標準的 SCA 工具與弱點掃描工具，標準是能正確回報 Ubuntu 的套件、弱點與修補。

### 首批通過的工具

- **SCA 工具**：Anchore Syft、Aqua Security Trivy、Google OSV-SCALIBR、NetRise Turbine。
- **弱點掃描工具**：Anchore Grype、Google OSV-Scanner。

### 認證怎麼做

- Canonical 自己執行評測，把工具的結果和已驗證的預期結果比對評分。
- 通過認證的工具，在 Ubuntu 上展現出較少的誤報與漏報，並指出正確的修補，包含透過 Ubuntu Pro 的 ESM 取得的修補。
- 廠商先加入 Ubuntu Security Research Alliance，與 Canonical 定期交流，了解 Ubuntu 怎麼交付套件與修補。
- 每個支援的 Ubuntu 版本都會測試；廠商收到結果後，和 Canonical 合作補齊差距；過關的工具會公開列出。
- 評測結果不會針對廠商調整，Canonical 也定期重跑評測，讓認證保持有效。
- 涵蓋 Ubuntu LTS 14.04 到 26.04 與 Ubuntu Core 16 到 26，評測 deb 套件與 Ubuntu 映像檔。標準答案來自 USN、LSN，以及 OSV、OpenVEX、OVAL 格式的資料。

### 為什麼要做

- Ubuntu 是使用最廣的 Linux 發行版，從雲端服務到嵌入式裝置都有；原文說 Canonical 為 Ubuntu LTS 提供 15 年維護。
- 掃描工具讓使用者知道哪些弱點影響系統、哪些已經修掉；結果越準，使用者越能放心採取行動。
- AI 同時改變了兩端：研究人員用它更快分析多年前的程式碼並找出缺陷；Canonical 把 AI 用在自己的 backport 與修補框架，讓修補同樣快速送到各個支援的版本。
- 弱點與修補出現得更快，Canonical 與掃描廠商的合作就更重要，這個計畫是把合作制度化，讓每個通過認證的工具對 Ubuntu 的弱點資料有正確的理解。
- 這個計畫延續 2024 年 12 月成立的 Ubuntu Security Research Alliance，後者的目標是讓 Ubuntu 弱點資料在第三方掃描產品中更準確、更可用。

### 兩類工具各怎麼評

- **SCA 工具**：看它產出的 SBOM。Canonical 把 SBOM 和同一個映像檔的已驗證內容比對，檢查每個套件的名稱、版本與授權。原文提醒 Ubuntu 的細節很重要，例如原始碼與二進位套件名稱的差異，以及帶有 backport 修補的版本字串。
- **弱點掃描工具**：看它回報的弱點。Canonical 拿由 USN 建立的已驗證弱點清單比對，檢查每個 CVE 回報在正確的套件上、已修掉的弱點沒有被標出、修補版本正確，其中包含 ESM 的修補。
- 同時具備兩種功能的產品，可以兩種認證都申請。

### 各方的說法

- Anchore 產品長 Neil Levine：掃描的準確度是持續的合作，直接和 Canonical 合作，能讓 Syft 與 Grype 更懂 Ubuntu；兩個工具都是開源，改進會回到社群。
- Aqua Security 營運長 Matt Richards：和 Canonical 合作，能給 Ubuntu 使用者更值得信賴的弱點發現；Canonical 加入了越來越多的 Trivy 夥伴。
- NetRise 共同創辦人暨執行長 Thomas Pace：準確的 SBOM 需要每個生態系都做對，Ubuntu 也不例外；Canonical 的認證確認了 NetRise 做到這點。
- Canonical 產品經理 Hüseyin Can Yüceel：Ubuntu 在同一個基礎上橫跨工作站、伺服器、雲端、裝置、snap 與容器，產出數十萬個開源元件的完整安全資訊；認證證明工具能準確詮讀這份完整範圍，並在資料演進時保持一致。

### 加入計畫

其他開發或營運弱點掃描、SCA 產品的組織，現在可以申請加入認證計畫。
