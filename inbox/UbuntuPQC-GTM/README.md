# UbuntuPQC-GTM (Ubuntu 後量子加密商業推廣與提案模組)

## 1. 核心定位
本目錄為台灣代理商（Distributor）專屬之 **Go-To-Market（GTM，商業上市與推廣）** 內部機密模組，承接公開技術資產 [`../UbuntuPQC/README.md`](../UbuntuPQC/README.md) 之 `8 / 8（100%）` 實機與潔淨室驗證成果，將技術實證轉化為「SI（System Integrator，系統整合商）賦能、競品 Linux 轉換與 Ubuntu Pro 授權銷售」武器庫。

## 2. 職責邊界與公私資產治理
- **涵蓋範圍**：領域詞彙與策略決策（ADR）、GTM 總戰略計畫、競品攻防卡（Battlecard）、內部跨部門對齊簡報、Canonical 原廠提案簡報、SI 三階段標案化商業母版與產業插頁（HTML 簡報皆嚴格遵循 [`../DESIGN.md`](../DESIGN.md) 規範）。
- **排除範圍**：底層 PQC 技術實作指南（`00`～`08`）與開源自動化檢測腳本，一律歸屬公開倉庫 [`../UbuntuPQC/README.md`](../UbuntuPQC/README.md)。
- **授權存取原則**：本目錄**禁止**推送至公開 GitHub Repo；必要時得獨立建立 **GitHub Private Repo**，依最小權限原則授權予已簽署 NDA 之合格種子 SI 存取。詳見 [`docs/adr/0002-public-private-asset-separation.md`](docs/adr/0002-public-private-asset-separation.md)。

## 3. 主要檔案清單（Wave 1 已完成）

| 檔案路徑 | 類型 | 說明 |
| :--- | :--- | :--- |
| `README.md` | 工作說明 | 本目錄定位、職責邊界、Private Repo 治理與產出清單 |
| [`GLOSSARY.md`](GLOSSARY.md) | 領域詞彙表 | 23 項標準商業、法規與交付術語定義（含禁用詞規範） |
| [`docs/adr/0001-honest-competitive-positioning.md`](docs/adr/0001-honest-competitive-positioning.md) | 策略 ADR | 技術事實零誇大準則（誠實對決 RHEL 10 / Rocky / SLES） |
| [`docs/adr/0002-public-private-asset-separation.md`](docs/adr/0002-public-private-asset-separation.md) | 策略 ADR | 公私資產分離與 GitHub Private Repo 合格 SI 授權治理 |
| [`01_GTM_MASTER_PLAN.md`](01_GTM_MASTER_PLAN.md) | 戰略計畫書 | 雙軌市場、SI 三階段套餐、2026/12→2027/04 倒推里程碑與跨部門 RACI |
| [`02_COMPETITIVE_BATTLECARD.md`](02_COMPETITIVE_BATTLECARD.md) | 競品攻防卡 | 六大平台對照矩陣、實機數據速查與 6 大反對意見應對話術 |
| [`decks/01_INTERNAL_ALIGNMENT_BRIEF.html`](decks/01_INTERNAL_ALIGNMENT_BRIEF.html) | 單一 HTML 簡報（9 頁） | 內部對齊簡報（業務白話去 AI 味版）：供主管、PM、行銷與老闆快速掌握目標、商機與部門分工 |
| [`decks/02_CANONICAL_VENDOR_PROPOSAL_JAN.html`](decks/02_CANONICAL_VENDOR_PROPOSAL_JAN.html) | 單一 HTML 簡報（9 頁） | 2027/01 原廠提案簡報（國際原廠視角、業務白話去 AI 味版）：交付主管向 Canonical 爭取 4 月 MDF、講師站台與 PoC 授權 |
| [`decks/03_SI_PARTNER_COMMERCIAL_DECK.html`](decks/03_SI_PARTNER_COMMERCIAL_DECK.html) | 單一 HTML 簡報（9 頁） | SI 合作夥伴商業母版 ＋ 雙產業即時切換（金融供應鏈／政府國防）＋ SI 聯名客製簡報 |

## 4. 下一階段規劃（Wave 2 進行中｜2027/03 定案前）
- [x] SI 商業賦能母版簡報 ＋ 雙產業可抽換插頁（已完成 `decks/03_SI_PARTNER_COMMERCIAL_DECK.html`）
- [x] 公開庫 `UbuntuPQC/` 補齊 LXD 一鍵驗證／Demo CLI 腳本（`scripts/run_pqc_lab.sh`）＋ 政府／國防斷網機房離線準備指引（`09_OFFLINE_AIRGAP_DEPLOYMENT_GUIDE.md`）
- [ ] 白話版 PQC 指南動態網頁簡報（採用 `open-slide-studio` 製作，供技術賦能與 4 月研討會使用）
