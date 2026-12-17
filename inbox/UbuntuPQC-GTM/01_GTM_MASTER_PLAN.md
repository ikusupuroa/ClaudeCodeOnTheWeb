# 01｜UbuntuPQC 商業推廣（GTM）總戰略計畫書

> **文件狀態**：Wave 1 拍板定案版（2026 年 12 月）  
> **適用範圍**：台灣代理商（Distributor）內部決策、Canonical 原廠提案對齊、種子 **系統整合商（SI, System Integrator）** 賦能與陪跑  
> **技術準據來源**：[`../UbuntuPQC/00_UBUNTU_PQC_MASTER_GUIDE.md`](../UbuntuPQC/00_UBUNTU_PQC_MASTER_GUIDE.md) 及指南 `01`～`08`（實測覆蓋率 `8/8 = 100.0%`）  
> **治理決策依據**：[`docs/adr/0001-honest-competitive-positioning.md`](docs/adr/0001-honest-competitive-positioning.md) ｜ [`docs/adr/0002-public-private-asset-separation.md`](docs/adr/0002-public-private-asset-separation.md) ｜ [`GLOSSARY.md`](GLOSSARY.md)

---

## 1. 執行摘要與市場契機（Executive Summary & Market Trigger）

### 1.1 法規拐點：NIST IR 8547 與台灣在地雙重壓力

2026 年 10 月 27 日，美國國家標準暨技術研究院（NIST）正式發布 **NIST IR 8547**（*Transition to Post-Quantum Cryptography Standards*），將後量子密碼學（PQC, Post-Quantum Cryptography）由「技術研究議題」正式推進為「具備不可逆死線的採購與合規硬規範」。搭配美國白宮行政命令 **EO 14412**、**OMB M-26-15** 備忘錄及國安局 **NSA CNSA 2.0** 套件要求，全球企業的加密生命週期治理已出現明確斷代：

| 法規節點 | NIST IR 8547 / 聯邦強制要求 | 對台灣市場與企業 IT 採購之商業衝擊 |
| :--- | :--- | :--- |
| **2026 年 10 月（已生效）** | **NIST IR 8547** 正式定案發布；**OMB M-26-15** 要求啟動 **CBOM（密碼學軟體材料清單）** 盤點 | 歐美半導體、AI 伺服器與雲端品牌大廠開始將 CBOM 盤點與 PQC 遷移路線圖納入台灣供應商年度資安稽核問卷 |
| **2030 年 1 月 2 日** | 聯邦 **HVA（高價值資產）** 強制支援 **TLS 1.3**（混合金鑰交換必要前提） | 仍停留在 TLS 1.2 或無法升級 OpenSSL 之舊型系統與邊界閘道將直接被列為不合規風險 |
| **2030 年 12 月 31 日** | 聯邦 HVA 完成**金鑰建立（Key Establishment / KEM）** PQC 遷移；傳統 RSA / ECC / Ed25519 進入**棄用（Deprecated）**窗口 | 防禦 **HNDL（先竊取後解密）** 的最後緩衝線；金融業與科技供應鏈須完成對外 Web/API/SSH 通道抗量子防護 |
| **2031 年 12 月 31 日** | 聯邦 HVA 完成**數位簽章（Digital Signatures）** PQC 遷移（汰換傳統 RSA / ECDSA 憑證） | 剛好撞上 **Ubuntu 26.04 LTS 免費版五年支援終點（2031 年 5 月）**，形成關鍵商業付費轉換點 |
| **2035 年 12 月 31 日** | 傳統非對稱演算法**全面禁用（Disallowed）** | 沒有 **Ubuntu Pro ESM（至 2036/05）** 與 **Legacy Support（至 2041/05）** 的作業系統將無法支撐至法規終局 |

對台灣市場而言，除了美系跨國供應鏈的直接稽核要求外，**金融監督管理委員會（金管會，FSC）** 持續強化金融資安行動方案與關鍵基礎設施防護韌性，加上金融交易帳務、醫療病歷、電信紀錄與半導體製程機敏資料普遍需保密 10 至 30 年以上，**HNDL 側錄風險使 PQC 盤點與邊界防禦成為「2027 年即須編列預算」的剛性需求**。

### 1.2 代理商角色定位：SI 賦能引擎與聯合陪跑

本 GTM 戰略不採取代理商直接與 SI 搶單的直銷模式，而是確立清晰的三層通路運作結構：

```mermaid
flowchart LR
    C["Canonical 原廠<br/>MDF 補助 / 顧問站台 / Deal Reg / PoC 授權"] --> D["台灣代理商（Distributor）<br/>技術實證轉譯 / GTM 軍火庫 / 陪跑簡報支援"]
    D --> SI["種子 SI 與合作夥伴（2～3 家先行）<br/>標案打包 / CBOM 健檢 / 邊界卸載部署 / 維運交付"]
    SI --> E1["現客遷移軌<br/>金融業 ＋ 對美科技半導體供應鏈"]
    SI --> E2["新客開發軌<br/>政府 / 國防 / 關鍵基礎設施"]
    D -. "早期陪跑：技術架構簡報與 PoC 壓陣" .-> E1
    D -. "早期陪跑：CNSA 2.0 與合規背書" .-> E2
```

- **代理商核心價值**：把 `UbuntuPQC/` 已驗證的 `01`～`08` 技術深度轉譯為 **可報價、可標案化、可驗收** 的商業武器庫，並在早期關鍵客戶簡報與 PoC 階段為 **種子 SI（Seed SI）** 進行技術陪跑與原廠資源護航。

---

## 2. 雙軌目標市場策略（Dual-Track Market Strategy）

考量台灣企業 IT 基礎設施現況與採購週期差異，本計畫設定兩條**同等重要、資源並重**的推進軌道：

### 軌道一：現客遷移軌（Existing-Customer Migration Track）

| 構面 | 策略定義 |
| :--- | :--- |
| **目標產業** | 1. **金融業**（金控、銀行、證券、保險與支付清算機構）<br>2. **對美科技／半導體與 AI 硬體供應鏈**（IC 設計、晶圓製造、封測、EMS 代工） |
| **鎖定替換對象** | - **RHEL 7/8/9/10**：面臨續約授權費高漲之 **TCO（總持有成本）** 壓力；且 RHEL 9 內建 OpenSSL 3.0.x 無法直接開箱原生 OpenSSL 3.5 PQC。<br>- **CentOS 停服後轉向 Rocky Linux / AlmaLinux 社群版**：當初為省錢改裝社群重建版，如今在供應鏈稽核與金管會檢查下，面臨**無單一原廠合規背書、無原廠 SLA、免費社群版無 FIPS CMVP 認證保證**的困境。 |
| **核心切入戰術** | **邊界卸載木馬切入法（Edge-Offload Trojan Entry）**：不要求客戶第一天就拔掉既有 RHEL/Rocky/AlmaLinux 或重寫 Go/Java/Node.js 舊應用，先以 Ubuntu 26.04 LTS（Nginx `1.28.3` + OpenSSL `3.5.5`）架設前端混合 PQC 反向代理閘道，低風險搶下第一張訂單與合規成績單。 |
| **主推算法規格** | **NIST Level 3** 主流商業標準（`X25519MLKEM768` + `ML-DSA-65`），兼顧主流瀏覽器相容性、封包分段控制與高效能。 |

### 軌道二：新客開發軌（New-Logo Acquisition Track）

| 構面 | 策略定義 |
| :--- | :--- |
| **目標產業** | 1. **政府機關與國防軍工體系**<br>2. **關鍵基礎設施（CI, Critical Infrastructure）**：能源、電力、水資源、交通運輸與電信骨幹 |
| **鎖定替換對象** | - **RHEL / SLES（SUSE Linux Enterprise Server）**：高機敏與長生命週期專網環境，原本高度依賴傳統商業 Unix/Linux 原廠承諾，但面臨高昂長尾延壽（ELS / LTSS）費用與單一跨國供應鏈鎖定風險。 |
| **核心切入戰術** | **CNSA 2.0 Level 5 合規制高點 ＋ 15 年超長尾週期鎖定**：展示 Ubuntu 26.04 原生支援 `SecP384r1MLKEM1024`、`MLKEM1024`、`ML-DSA-87` 與 `SLH-DSA`，搭配離線環境（Air-gapped）部署能力，並以 **Ubuntu Pro（10 年至 2036/05）＋ Legacy Support（15 年至 2041/05）** 鎖定 2035 年法規終局以後的專案全生命週期。 |
| **主推算法規格** | **NSA CNSA 2.0 Level 5**（`SecP384r1MLKEM1024` / `ML-DSA-87` / `SLH-DSA`）＋ 實體 **HSM（PKCS#11）私鑰不落地**架構。 |

---

## 3. Ubuntu Pro 付費價值錨點設計（Value Anchors）

依據商業共識，推廣 Ubuntu Pro 時嚴格採取 **「主軸 A（生命週期與合規套件覆蓋）為主、輔助 C（原廠 24x7 支援與 SLA）為輔」** 的雙重價值錨點，拒絕將 Ubuntu Pro 簡化為「單純修補 CVE 的訂閱」。

### 3.1 主軸（A）：破除免費版幻覺的四大硬核護城河

1. **戳破「2031 免費版斷層（2031 Free-Tier Cliff）」**：
   - Ubuntu 26.04 LTS 免費版僅維護 **5 年（至 2031 年 5 月）**。這個時間點恰好卡死在 **NIST IR 8547 的 2030 年 KEM 棄用與 2031 年底數位簽章遷移交接期**，更完全無法涵蓋 **2035 年 12 月 31 日全面禁用** 之後的系統維運。
   - 升級 **Ubuntu Pro ESM** 立即取得 **10 年安全維護（至 2036 年 5 月）**；疊加 **Legacy Support** 更延伸至 **15 年（至 2041 年 5 月）**，一次性覆蓋完整法規轉換週期。
2. **`Universe` 倉庫 23,000+ 套件原廠託管（解決 PQC 工具鏈無人負責的痛點）**：
   - 免費版 Ubuntu 僅保障 `Main` 倉庫，但實務導入 PQC 必用的核心工具——包含 **`softhsm2`**、**`pkcs11-provider`**、**`opensc`**、**`certbot`**、**`testssl.sh`**、**`nmap`** 與 **`ansible`**——全數位於 **`Universe`** 倉庫（已在 [`UbuntuPQC/`](../UbuntuPQC/README.md) 實機驗證確認）。
   - 若無 Ubuntu Pro `esm-apps`，企業安全團隊必須自行承擔這批關鍵資安與自動化元件的 CVE 追補責任；相較之下，RHEL/Rocky 生態的 EPEL 套件同樣不在原廠 SLA 內，唯獨 **Ubuntu Pro** 以單一訂閱將 `Main + Universe` 超過 23,000 個套件全面納入 Canonical 原廠修補承諾。
3. **FIPS 140-3 認證模組（誠實揭露 CMVP 時程差）**：
   - 金融、政府與對美高規供應鏈在稽核時需要通過 NIST CMVP 認證的 **FIPS 140-3** 密碼模組，這只有 **Ubuntu Pro** 才能提供。
   - **誠實揭露（ADR-0001）**：Ubuntu LTS 正式上市後，FIPS 140-3 模組通常有 **6 至 18 個月** 的 CMVP 審查時程差；因此企業在 2026–2027 年過渡期間應採「既有合規主機搭配邊界反代分層」，並以 Ubuntu Pro 訂閱銜接正式通過 CMVP 認證後的無痛切換。
4. **Landscape 機群集中合規治理**：
   - 誠實說明 Ubuntu 無類似 RHEL 的單一 `crypto-policies` daemon，但企業實際管理數百至數千台主機時，真正需要的是**跨機群的憑證盤點、修補證明、離線鏡像分發與一致設定下發**。透過 Ubuntu Pro 內附授權的 **Canonical Landscape** 結合 **Ansible**，即可完成合規基線稽核與自動化推播，補齊企業級治理缺口。

### 3.2 輔助（C）：原廠 24x7 企業級支援與 SLA 保障

- 針對核心業務、金融交易閘道與政府專網，推薦搭配 **Ubuntu Pro + Support**（24x7 原廠技術支援與 SLA），讓 **SI** 與 **終端客戶** 在發生 PQC 握手異常、核心模組問題或稽核舉證需求時，具備明確的原廠升級窗口（Escalation Path）。

---

## 4. SI 商業引擎：三階段可標案化套餐與毛利結構

為了解決 SI 「不知如何把 PQC 寫進標書規格、擔心單賣訂閱毛利太薄」的痛點，我們將 `UbuntuPQC/` 的 8 篇實戰指南打包為**三階段可標案化套餐（Three-Stage Tenderable Package）**，讓 SI 透過「高毛利專業服務帶動經常性訂閱」達成健康獲利結構：

```mermaid
flowchart LR
    S1["Stage 1（1～2 週）<br/>CBOM 加密資產盤點健檢<br/>對應指南 01～02"] -->|"交付清冊與風險矩陣<br/>鎖定 HVA 與卸載標的"| S2["Stage 2（2～4 週）<br/>邊界卸載閘道 PoC<br/>對應指南 03～05"]
    S2 -->|"不改動舊系統實測驗收<br/>突破 MTU 與效能疑慮"| S3["Stage 3（正式上線）<br/>HSM＋ACME 自動輪替＋十年合規<br/>對應指南 06～08"]
    S3 -->|"全面納管與長期續約"| R["SI 永續服務合約<br/>＋ Ubuntu Pro / Legacy 訂閱"]
```

### 4.1 三階段標案交付規格對照表

| 階段 | 套餐名稱 | 工期 | 對應技術指南與工具 | SI 交付物與客戶驗收標準 | 商業戰略作用 |
| :---: | :--- | :---: | :--- | :--- | :--- |
| **Stage 1** | **CBOM 加密資產盤點與 PQC 就緒度健檢** | 1～2 週 | 指南 `01`、`02`<br>`01_pqc_readiness_check.sh`<br>`02_cbom_scan.py` | 1. 對齊 OMB M-26-15 之 JSON/報表形式 **CBOM 清冊**<br>2. 區分 `libssl` 免改碼主機與 Go/Java/Node.js/容器獨立加密堆疊清單<br>3. HVA 優先序與分期預算建議書 | **低門檻敲門磚**：無需更動生產系統即可簽約進場，幫 SI 摸清客戶全網資產，為 Stage 2/3 鎖定規格主導權。 |
| **Stage 2** | **Ubuntu 26.04 混合 PQC 反向代理邊界卸載閘道 PoC** | 2～4 週 | 指南 `03`、`04`、`05`<br>Nginx `1.28.3`（`Main`）<br>OpenSSL `3.5.5`（`Main`） | 1. 隔離 LXD 沙盒與 Staging 環境實測報告<br>2. **邊界卸載閘道**（對外 `X25519MLKEM768` / `SecP384r1MLKEM1024`，對內轉發既有系統）<br>3. WAF/LB **MTU 1400–1500** 分段排查與 **CPS** 壓測基準報告 | **木馬切入關鍵**：證明「不換掉舊 RHEL/CentOS/24.04 也能防 HNDL」，建立客戶信心並帶入首批 Ubuntu Pro 測試授權。 |
| **Stage 3** | **企業級十年合規與自動化 PQC 正式上線** | 依規模（4～12 週+） | 指南 `06`、`07`、`08`<br>`softhsm2` / `pkcs11-provider`<br>`openbao` Snap / `certbot` / `ansible`<br>Landscape 集中治理 | 1. **PKCS#11 私鑰不落地**對接實體 HSM 與災難復原（DR）SOP<br>2. 組合 A：`openbao`（MPL-2.0）+ `certbot` + `ansible` 自動換證閉環<br>3. 組合 B：`ML-DSA` 雙軌 PKI 與 CRL/OCSP 膨脹評估報告<br>4. 全機群納管 **Ubuntu Pro ESM（+ Legacy / Support）** 與 Landscape | **鎖定多年期大單**：結合整合建置費、維運合約與 10～15 年期 Ubuntu Pro 授權放量。 |

### 4.2 SI 營收與毛利結構模型

| 收入來源 | 階段歸屬 | 毛利特徵 | 代理商賦能與保護機制 |
| :--- | :---: | :--- | :--- |
| **專業顧問與盤點健檢費** | Stage 1 | **高毛利（純人力與工具鏈服務）** | 代理商免費提供標準化 `CBOM` 腳本、報告範本與簡報母版，大幅壓低 SI 研發與交付工時成本。 |
| **系統整合與 PoC 建置費** | Stage 2 & 3 | **中高毛利（架構整合與自動化部署）** | 代理商提供已驗證之 Nginx/PKCS#11/OpenBao/Ansible 範本與技術專家二線支援，將 SI 試錯風險降至最低。 |
| **Ubuntu Pro / Legacy / Support 授權** | Stage 2 起步<br>Stage 3 放量 | **穩定經常性分潤（Recurring Margin）** | 透過 **Deal Registration（商機報備）** 保護先行投入 Stage 1/2 經營的種子 SI；具體進貨折扣與階梯返利比例依 **2027 年 1 月原廠核定報價政策** 執行（本計畫書不預設未核定折扣數字）。 |
| **年度維運託管服務（MSP / 健檢續約）** | Stage 3 之後 | **長期黏著高續約率** | 搭配 Landscape 機群監控、47 天短效憑證自動化維運與 FIPS 140-3 切換服務，形成多年期 SLA 收入。 |

---

## 5. 2026/12 → 2027/04 倒推里程碑與跨角色分工（RACI）

目前時間為 **2026 年 12 月**，目標在 **2027 年 1 月**完成 Canonical 原廠提案、**2027 年 3 月前**定案整套 SI 賦能工具包、**2027 年 4 月**與 2～3 家種子 SI 聯合舉辦主題研討會。

### 5.1 關鍵里程碑倒推時程表

| 時間窗口 | 關鍵階段（Gate） | 核心產出與驗收條件 | 主導／把關角色 |
| :--- | :--- | :--- | :--- |
| **2026 年 12 月**<br>（Wave 1 完成） | **戰略定錨與領域模型確立** | - 完成 `UbuntuPQC-GTM` Wave 1 六份核心文件（含 `GLOSSARY.md`、ADR-0001/0002、本計畫書與競品攻防卡）<br>- 盤點並選定 **3～5 家候選 SI** 進行初步意願摸底（目標簽入 **2～3 家種子 SI**） | 主管、PM、技術 |
| **2027 年 1 月**<br>（原廠提案月） | **向 Canonical 原廠正式提案** | - 主管偕同 PM／技術提交完整台灣區 PQC GTM 計畫書與 ROI 預估<br>- 取得原廠對 **4 月聯合研討會 MDF**、**原廠講師／技術顧問站台**、**種子 SI Deal Registration** 與 **PoC 測試授權**之原則性核准<br>- 正式啟動 Wave 2 開發 | 主管（Lead）、PM、技術 |
| **2027 年 2 月**<br>（Wave 2 產製） | **SI 賦能工具包開發與實測** | - 產出 `open-slide-studio` 白話導覽簡報<br>- 產出 SI 商業簡報母版（含「金融／半導體」與「政府／CI」雙產業插頁）<br>- 完成 **LXD 一鍵驗證 CLI ＋ 離線環境（Air-gapped）準備指引**（納入測試無誤之規範） | 技術（Lead）、行銷、PM |
| **2027 年 3 月前**<br>（工具包定案與試跑） | **工具包定案與種子 SI 賦能** | - 開放 GitHub Private Repo 權限予簽署 NDA 之 2～3 家種子 SI<br>- 完成 **種子 SI 銷售＋技術工作坊（Enablement Bootcamp）** 與實機模擬演練<br>- 敲定 4 月聯合研討會講題、名單邀約與 Stage 1 預約轉換機制 | PM、技術、行銷、種子 SI |
| **2027 年 4 月**<br>（市場引爆點） | **聯合舉辦「NIST IR 8547 後量子遷移實戰」研討會** | - 代理商 ＋ Canonical 原廠 ＋ 2～3 家種子 SI 聯合登台<br>- 現場展示 LXD PQC 實機/錄影 Demo 與 Stage 1 CBOM 免費／優惠健檢方案<br>- 啟動會後兩週內之陪跑拜訪與 Stage 1 商機報備 | 全體角色（行銷統籌活動、主管/原廠/SI 聯合登台、技術現場 Demo） |

### 5.2 五大角色分工矩陣（RACI）

> 註：**R** = Responsible（執行者）、**A** = Accountable（最終當責者）、**C** = Consulted（諮詢把關）、**I** = Informed（知會同步）

| 工作項目 | 主管<br>(Mgmt) | PM<br>(產品/方案) | 行銷<br>(Mktg) | 技術<br>(Pre-sales) | 種子 SI<br>(Seed SIs) |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Wave 1 戰略定調與候選 SI 談判簽約** | **A / R** | **R** | **I** | **C** | **C** |
| **2027/01 向 Canonical 原廠提案爭取資源** | **A / R** | **R** | **C** | **C** | **I** |
| **Wave 2 `open-slide-studio` 導覽簡報與雙產業插頁** | **A** | **R** | **R** | **C** | **C** |
| **Wave 2 LXD 一鍵驗證 CLI ＋ 離線準備指引** | **I** | **C** | **I** | **A / R** | **C**（盲測驗收） |
| **GitHub Private Repo 權限發放與 NDA 治理** | **A** | **R** | **I** | **R** | **I** |
| **種子 SI 內部業務與技術賦能工作坊** | **C** | **A** | **I** | **R** | **R**（受訓演練） |
| **2027/04 聯合研討會籌辦、講師協調與名單轉換** | **A** | **C** | **R** | **R**（Demo） | **R**（邀約/聯合講者） |
| **會後終端客戶簡報陪跑與 Stage 1/2 商機報備** | **C** | **A** | **I** | **R**（陪跑壓陣） | **R**（主導報價） |

---

## 6. 2027 年 1 月 Canonical 原廠提案訴求與 KPI 指標框架

### 6.1 向 Canonical 原廠提出的四項明確訴求（Asks）

為確保 2027 年 4 月研討會具備原廠權威背書並降低種子 SI 投入門檻，1 月提案須鎖定以下四項資源：

1. **聯合研討會 MDF（Market Development Funds）補助**：申請專款支持 2027 年 4 月「NIST IR 8547 後量子遷移實戰」線下／線上混合研討會（場地、製作物、精準名單投放與實機 Lab 環境維運）。
2. **原廠技術顧問／講師站台（Canonical Speaker Support）**：協調 Canonical 亞太區技術架構師或產品代表於 4 月研討會擔任專題講者（分享 Ubuntu 26.04 LTS PQC 路線圖、Ubuntu Pro FIPS 140-3 CMVP 時程與 Landscape 治理），為代理商與種子 SI 強化原廠信任背書。
3. **種子 SI Deal Registration（商機報備）專案通道**：針對積極配合 Stage 1 CBOM 健檢與 Stage 2 邊界卸載 PoC 的 2～3 家種子 SI，確認優先報備保護與明確價格保護機制。
4. **PoC 測試與展示授權支援（NFR / Trial Entitlements）**：爭取有限期限或測試用途之 Ubuntu Pro（含 Landscape）PoC 授權額度，供種子 SI 於客戶 Staging 環境建置 Stage 2 邊界卸載閘道與離線測試驗證。

### 6.2 衡量指標與目標 KPI 框架（2027 Q1–Q2）

> [!NOTE]
> 以下量化數字為**向原廠提案之目標管理基準（Target KPI Benchmarks）**，實際承諾門檻須由主管於 2027 年 1 月提案會議中依 MDF 核定規模最終簽核。

| 構面 | 衡量指標（KPI） | 目標值（2027 Q1–Q2 基準） | 驗收與追蹤方式 |
| :--- | :--- | :--- | :--- |
| **通路賦能** | 正式納入計畫並完成 Bootcamp 演練之 **種子 SI** 家數 | **2～3 家**（涵蓋雙軌產業） | NDA 簽署紀錄、Private Repo 授權與 LXD 盲測通關紀錄 |
| **活動擴散** | 2027/04 聯合研討會精準目標企業報名／出席數 | 報名 **100+ 人**／有效企業出席 **60+ 位**（IT 主管／資安長／架構師） | 行銷活動系統簽到與產業屬性分類報表 |
| **近期漏斗** | 會後 60 天內啟動之 **Stage 1 CBOM 健檢** 專案數 | **6～10 件**（每家種子 SI 推進 2～4 件） | 代理商陪跑紀錄與 CBOM 報告交付件數 |
| **商業轉化** | 2027 Q2 底前進入 **Stage 2 邊界卸載 PoC** 與 Deal Reg 案件數 | **3～5 件**高潛力商機（含現客遷移與新客開發雙軌） | Canonical Deal Registration 系統正式登錄案號 |
| **訂閱產出** | 2027 下半年預計轉化之 **Ubuntu Pro（+ Legacy / Support）** 節點規模 | 依 PoC 轉正式架構規模追蹤（鎖定每案邊界閘道＋核心機群擴展） | 原廠授權出貨紀錄與續約管道追蹤表 |

---

## 7. Wave 1 & Wave 2 交付清單總覽

### Wave 1：領域模型、核心戰略與競品軍火庫（2026/12 — 本次完成）

- [x] [`UbuntuPQC-GTM/README.md`](README.md) — 模組定位、公私邊界與 Private Repo 治理規範
- [x] [`UbuntuPQC-GTM/GLOSSARY.md`](GLOSSARY.md) — 純領域詞彙表（統一口徑語言）
- [x] [`UbuntuPQC-GTM/docs/adr/0001-honest-competitive-positioning.md`](docs/adr/0001-honest-competitive-positioning.md) — ADR-0001 技術事實零誇大準則
- [x] [`UbuntuPQC-GTM/docs/adr/0002-public-private-asset-separation.md`](docs/adr/0002-public-private-asset-separation.md) — ADR-0002 公私資產分離與授權治理
- [x] [`UbuntuPQC-GTM/01_GTM_MASTER_PLAN.md`](01_GTM_MASTER_PLAN.md) — GTM 總戰略計畫書（本文件）
- [x] [`UbuntuPQC-GTM/02_COMPETITIVE_BATTLECARD.md`](02_COMPETITIVE_BATTLECARD.md) — 競品攻防卡與 6 大反對意見應對話術

### Wave 2：SI 賦能工具包與市場展示資產（預計 2027/02～2027/03 完成）

- [ ] **白話導覽簡報（`open-slide-studio` 單檔 HTML）**：以非技術主管與資安管理層聽得懂的視覺故事，解釋 HNDL、NIST IR 8547 與 2031 免費版斷層。
- [ ] **SI 商業母版與雙產業插頁**：包含「Stage 1～3 標案報價結構」母版，以及「金融／對美科技供應鏈（現客遷移軌）」與「政府／國防／關鍵基礎設施（新客開發軌）」兩套客製化插頁。
- [ ] **LXD 一鍵驗證 CLI ＋ 離線環境（Air-gapped）準備指引**：封裝 `UbuntuPQC/` 實測指令為現場 Demo 與 SI 實作專用腳本，並補齊高機敏內網離線部署前置步驟（銜接 [`../UbuntuProClient/02_UBUNTU_PRO_AIRGAPPED_ENVIRONMENT_GUIDE.md`](../UbuntuProClient/02_UBUNTU_PRO_AIRGAPPED_ENVIRONMENT_GUIDE.md)）。
