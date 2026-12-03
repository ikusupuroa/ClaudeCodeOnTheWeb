---
title: Quectel 加入 Canonical ODM 夥伴計畫：Qualcomm 與 MediaTek 平台上的 Ubuntu 會經過認證，Quectel 也轉售 Ubuntu Pro
pubDate: 2026-12-03
canonicalTitle: Quectel and Canonical partner to accelerate IoT development
canonicalUrl: https://canonical.com/blog/quectel-and-canonical-accelerate-iot-development
canonicalAuthor: Canonical
canonicalPubDate: 2026-11-30T11:00:35Z
sourceFeed: Canonical Blog
summary: 物聯網（IoT）模組大廠 Quectel 加入 Canonical 的 ODM 夥伴計畫。Quectel 為 Qualcomm QCx6490、IQ9075 與 MediaTek Genio Pro 5100、Genio 520、Genio 720 平台開發 Ubuntu 映像檔，由 Canonical 測試並認證 Ubuntu 24.04 LTS 與 26.04 LTS；Quectel 也會轉售 Ubuntu Pro，讓客戶從同一家供應商取得硬體、作業系統與長期安全維護。
takeaway: 這篇是合作公告，重點是「認證」：硬體廠商先做出 Ubuntu 映像檔，Canonical 再測試並認證，裝置製造商拿到的是已驗證過的起點。原文把它和歐盟的 Cyber Resilience Act（網路韌性法案）連在一起，但沒有說明 Ubuntu 認證本身能滿足 CRA 的哪些要求，也沒有給出支援的產品清單與上市時間。
tags:
  - IoT
  - Ubuntu Pro
---

## ikusupuroa 觀點

### 1. 先懂幾個名詞

- **IoT**（Internet of Things，物聯網）：連網的裝置，像是閘道器、感測器、工業與智慧城市設備。
- **模組**（module）：把處理器、記憶體等做成一小塊板子，裝置製造商再接上自己的外殼與周邊。Quectel 的主要產品就是這類模組。
- **ODM**（Original Design Manufacturer，原廠設計製造商）：設計並製造產品，再由其他品牌貼牌販售的廠商。
- **OEM、SI**：OEM 是原廠設備製造商，SI（System Integrator）是系統整合商，原文說 Quectel 的硬體組合讓這兩類客戶可以挑選合適的方案。
- **CRA**（Cyber Resilience Act，歐盟網路韌性法案）：本站〈[補上最後一塊：Zephyr LTS 把最長 15 年支援帶到車用微控制器 ECU](../zephyr-lts-automotive-mcu-ecu/)〉也談過，要求製造商為裝置提供一定期間的安全維護。
- **Ubuntu Pro**：Canonical 的訂閱服務，提供安全維護與支援。

### 2. 值得注意的地方：認證在做什麼

原文的運作方式是：Quectel 針對自家平台開發 Ubuntu 映像檔，再由 Canonical 測試並認證。認證完成後，原文說開發者可以預期它開箱即用，馬上開始開發，還能直接使用 Canonical 的工具與開源應用生態系。

認證涵蓋的平台與版本，原文有明確列出：

| 項目 | 原文的說明 |
| --- | --- |
| Qualcomm 平台 | QCx6490、IQ9075 |
| MediaTek 平台 | Genio Pro 5100、Genio 520、Genio 720 |
| Ubuntu 版本 | Ubuntu 24.04 LTS 與 Ubuntu 26.04 LTS，更多模組會陸續加入 |
| 安全維護 | 認證映像檔享有每個 Ubuntu LTS 標準提供的五年安全修補與維護 |

### 3. 值得注意的地方：硬體、作業系統、維護一家處理

原文說 Quectel 會轉售 Ubuntu Pro。Ubuntu Pro 把安全涵蓋延伸到數千個開源套件，從 LTS 發布日算起 10 年，可以選擇再延伸到 15 年。Quectel 的客戶可以向同一個供應商取得硬體、作業系統與長期安全維護，採購與支援都比較單純。

背景是原文開頭的一句話：在邊緣部署 AI，需要持續的安全維護與長期支援，才能符合像歐盟 CRA 這樣的法規。Quectel 提供嵌入式處理能力，Canonical 提供 IoT 軟體堆疊，兩者合在一起，原文的說法是讓組織能打造、部署並維護合規的邊緣裝置。

> **本站補充**：台灣有不少 IoT 與嵌入式硬體廠商，產品如果要賣進歐洲市場，CRA 會直接影響韌體要維護多久。這是本站的補充，不是原文的內容。

### 4. 還有哪些疑問

> **待確認**：原文最後寫「支援的 Quectel 產品、Ubuntu 版本與上市時間會由雙方另行公布」，所以哪些模組、什麼時候可以拿到認證映像檔，目前沒有答案。

> **待確認**：原文沒有說明 Canonical 認證測試的內容，也沒有說明 Ubuntu 認證能滿足 CRA 的哪些要求。

> **待確認**：原文沒有說明透過 Quectel 購買 Ubuntu Pro 的方式與條件，以及「可延伸到 15 年」是否需要額外的訂閱。

## 原文精華導讀

### 背景

2026 年 11 月 30 日，全球端到端 IoT 解決方案供應商 Quectel Wireless Solutions 宣布加入 Canonical 的 ODM 夥伴計畫。透過這個計畫，Canonical 會在選定的 Quectel 平台上認證 Ubuntu，讓裝置製造商有經過驗證的 Ubuntu 基礎，簡化開發，加快產品上市。

### 合作內容

- **為什麼需要**：在邊緣部署 AI，需要持續的安全維護與長期支援，才能符合歐盟 CRA 等法規。
- **分工**：Quectel 提供嵌入式處理能力，Canonical 提供 IoT 軟體堆疊，讓組織建置、部署並維護合規的邊緣裝置。
- **映像檔流程**：由 Quectel 開發 Ubuntu 映像檔，再由 Canonical 測試並認證。
- **涵蓋平台**：Qualcomm QCx6490 與 IQ9075，MediaTek Genio Pro 5100、Genio 520 與 Genio 720；認證 Ubuntu 24.04 LTS 與 26.04 LTS，更多模組會陸續加入。
- **認證的好處**：開發者可以預期開箱即用，馬上開始開發，可直接使用 Canonical 的工具與開源應用生態系；認證映像檔享有 Canonical 為每個 Ubuntu LTS 提供的五年標準安全修補與維護。

### 轉售 Ubuntu Pro

- Quectel 會向客戶轉售 Ubuntu Pro，涵蓋安全、支援與合規。
- Ubuntu Pro 把安全涵蓋延伸到數千個開源套件，從 LTS 發布日起 10 年，可選擇再延伸到 15 年。
- 客戶可以從同一個供應商取得硬體、作業系統與長期安全維護，簡化整個產品生命週期的採購與支援。

### 雙方的說法

- Quectel 智慧模組產品負責人 Raymond Wang：客戶越來越想簡化開發，同時確保產品能長期維護與支援；和 Canonical 合作，結合了雙方在硬體與軟體生態系的專長，幫助客戶降低開發複雜度、加快上市。
- Canonical 物聯網與裝置全球銷售副總裁 Joe Dulin：這次合作把 Ubuntu 的好處擴大到更多種 IoT 裝置，讓開發者有一致、可信賴的軟體環境。

### 後續

原文最後說明，支援的 Quectel 產品、Ubuntu 版本與上市時間，雙方會另行公布。

### 出處

- 原文：[Quectel and Canonical partner to accelerate IoT development](https://canonical.com/blog/quectel-and-canonical-accelerate-iot-development)（Canonical，Canonical Blog，2026 年 11 月 30 日）
