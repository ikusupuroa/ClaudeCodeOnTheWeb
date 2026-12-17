# 02｜Ubuntu Pro PQC 競品攻防卡（Competitive Battlecard）

> **機密等級**：Private GTM Asset（僅限代理商內部與簽署 NDA 之授權種子 SI 使用，嚴禁公開流傳）  
> **核心原則**：嚴格遵守 [`docs/adr/0001-honest-competitive-positioning.md`](docs/adr/0001-honest-competitive-positioning.md)（技術事實零誇大準則）。不貶低競品已具備的技術能力，正面以「2031 免費版斷層 vs 2036/2041 Pro」、「TCO 與 `Universe` 十年原廠修補取代無 SLA 的 EPEL」、「邊界卸載木馬切入法」及「100% 實機驗證數據」定勝負。

---

## 1. 六大作業系統方案完整對照矩陣

下表完整對照企業評估 **NIST IR 8547**（2030 棄用／2035 禁用）遷移時最常比較的六個平台選擇：

| 比較維度 | **RHEL 9** | **RHEL 10** | **CentOS / Rocky / AlmaLinux（社群免費版）** | **SLES 15 / SLES 16** | **Ubuntu 26.04 LTS（免費標準版）** | **Ubuntu Pro 26.04 LTS（+ Legacy / Support）** |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **系統原生 OpenSSL 與 PQC 能力** | **OpenSSL 3.0.x**<br>（上游 3.0 LTS 已於 2026/09 結束上游支援，由 Red Hat 自行回溯修補；無開箱原生 3.5 PQC，需靠更新小版預覽或容器／AppStream） | **OpenSSL 3.5+**<br>原生支援 NIST `ML-KEM`、`ML-DSA`、`SLH-DSA` 與混合群組 | 依對應 RHEL 9/10 衍生版而定（EL9 停在 3.0.x；EL10 具 3.5+），但缺乏原廠單一商業背書 | **SLES 15 (SP6/7)** 為 OpenSSL 3.1/3.2，無原生 3.5 PQC；**SLES 16** 具備 OpenSSL 3.5+ 原生 PQC | **OpenSSL 3.5.5**（實測）<br>OpenSSH `10.2p1`、Nginx `1.28.3` 全數開箱原生支援 PQC（`Main`） | **OpenSSL 3.5.5+** 原生支援 NIST Level 3（`X25519MLKEM768` / `ML-DSA-65`）與 CNSA 2.0 Level 5（`SecP384r1MLKEM1024` / `ML-DSA-87`） |
| **全域密碼策略治理機制** | `crypto-policies`（系統級 daemon） | `crypto-policies`（預設自 10.1 納入混合 PQC，支援 `DEFAULT:NO-PQ`） | 承襲 `crypto-policies`，但**無商業合規報告與統一機群控制台** | SLES 15 SP6+ / SLES 16 整合 `crypto-policies` | **無單一 `crypto-policies` daemon**（須靠各服務設定檔與手工管理） | **無單一 `crypto-policies` daemon**，但透過 **Landscape ＋ Ansible Playbook** 完成機群級設定推播、盤點與稽核舉證 |
| **支援週期與 NIST 2030/2035 對位** | 維護至 **2032/05**（含昂貴 ELCP/LL 才可延壽，無法靠不升版撐過 2035） | 10 年生命週期（至約 **2035 年**，延壽需額外高價 ELS） | 依賴社群同步節奏；**無商業契約保障之 EOL 承諾** | SLES 15 須升版或買高價 **LTSS**；SLES 16 可覆蓋至 2030s 中後期 | **僅 5 年至 2031/05**<br>→ **致命「2031 免費版斷層」**：剛好卡死在 2030/2031 遷移交接期，撐不到 2035 | **10 年 ESM 至 2036/05**；加購 **Legacy Support 達 15 年至 2041/05**（完整跨過 2035 全面禁用終局） |
| **應用與 PQC 週邊套件安全維護** | Red Hat 支援核心倉庫；**EPEL 社群套件（如掃描/自動化工具）不具原廠 SLA** | 同左，核心受支援，**EPEL 無 Red Hat 原廠修補 SLA** | **全部無商業 SLA**；欲取得企業級安全補丁須另購第三方服務（如 CIQ / TuxCare） | 僅核心 SUSE 模組受支援；週邊開源工具涵蓋度與台灣生態系較窄 | **僅限 `Main` 倉庫**；`softhsm2`、`pkcs11-provider`、`certbot`、`testssl.sh`、`nmap`、`ansible` 全在 `Universe`，無原廠修補承諾 | **`Main + Universe` 23,000+ 套件全納入 Canonical ESM 修補**（單一訂閱直接覆蓋完整 PQC 工具鏈） |
| **FIPS 140-3 CMVP 合規背書** | 具 Red Hat FIPS 140-3 認證（需付費訂閱） | 隨 RHEL 10 進程推進 CMVP 認證 | **免費社群版無可用商業 FIPS CMVP 保證**（必須另行付費給 CIQ 或 TuxCare 購買特定 FIPS 鎖定分支） | 具 SUSE FIPS 認證（需付費訂閱） | **無**（免費版嚴禁宣稱 FIPS 合規） | **具備 Ubuntu Pro FIPS 140-3 認證模組**（*誠實註記：LTS 上市後通常有 6–18 個月 CMVP 審查時程差*） |
| **TCO 與導入摩擦力** | 高授權成本 ＋ 面臨升版至 RHEL 10 之大工程 | **高授權 TCO** ＋ 需整機淘汰舊版工作負載 | 表面免費，但金融／供應鏈稽核時**隱性風險與第三方補丁費用高** | 授權結構複雜 ＋ 台灣在地 SI 支援人力稀缺 | 零授權費，但面臨 2031 強迫大改版與 `Universe` 漏洞風險 | **可預測且具競爭力的節點訂閱 TCO** ＋ 支援 **邊界卸載木馬切入**（免動既有後端即可合規） |

---

## 2. 實機驗證數據速查表（來自 `UbuntuPQC/` 潔淨室盲測）

銷售與技術顧問在客戶現場簡報時，所有引用的實證數字皆來自 `demo-ubuntu`（`Ubuntu 26.04.1 LTS` + `LXD 6.10.3 LTS`）實際終端輸出，切勿自行估算或誇大：

| 技術主題 | 實測環境與元件（套件來源） | 實機量測數據（可用於簡報與 PoC 對照） | 對應指南 |
| :--- | :--- | :--- | :---: |
| **原生 PQC 軟體基線** | OpenSSL `3.5.5` (`Main`)<br>OpenSSH `10.2p1` (`Main`)<br>Nginx `1.28.3` (`Main`) | - TLS 1.3 原生協商 `X25519MLKEM768`（Level 3）與 `SecP384r1MLKEM1024`（CNSA 2.0 Level 5）<br>- SSH 原生預設 `mlkem768x25519-sha256` 交涉成功 | [`03`](../UbuntuPQC/03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md) |
| **網路 MTU 分段風險實測** | `iproute2` (`MTU 1400`) ＋ `tcpdump` (`Main`) | - 古典 `X25519` 首個 `ClientHello` payload 僅 **`226 bytes`**；Server 回應 **`813 bytes`**<br>- 混合 `X25519MLKEM768` 首段達 **`1,402 bytes`**、Server 回應 **`1,888 bytes`**，明確跨越多個 TCP 分段，直接印證 WAF/LB 排查必要性 | [`04`](../UbuntuPQC/04_NETWORK_MTU_APP_COMPATIBILITY_BENCHMARK.md) |
| **反代卸載與 CPS 基準** | Nginx `1.28.3` 卸載 Ubuntu 24.04 後端；`openssl s_time -new` ＋ `ab` (`Main`) | - `X25519` 純握手：**`3,450.86` conn/s**<br>- `X25519MLKEM768`（Level 3）純握手：**`2,561.64` conn/s**（維持約 74% 吞吐）<br>- `SecP384r1MLKEM1024`（Level 5）純握手：**`1,192.86` conn/s**<br>- 啟用 HTTP Keep-Alive (`ab -k`) 後，`X25519MLKEM768` 達 **`955.98 req/s`**（無 `-k` 為 `276.62 req/s`），證實長連線可大幅攤提運算成本 | [`04`](../UbuntuPQC/04_NETWORK_MTU_APP_COMPATIBILITY_BENCHMARK.md) |
| **HSM 私鑰不落地** | `softhsm2` (`Universe`) ＋ `pkcs11-provider` (`Universe`) ＋ `p11-kit` (`Main`) ＋ Nginx `1.28.3` | - 成功以 `URI-in-PEM` 鎖定 `never extractable` ECDSA 私鑰，同時於傳輸層執行 `X25519MLKEM768`<br>- *誠實邊界*：`softhsm2` 尚未支援 PKCS#11 3.2 `ML-DSA` 原生金鑰 | [`06`](../UbuntuPQC/06_PKCS11_HSM_PRIVATE_KEY_PROTECTION.md) |
| **自動化 ACME 輪替閉環** | `openbao` Snap `2/stable v2.7.2` (MPL-2.0) ＋ `certbot` (`Universe`) ＋ `ansible` (`Universe`) | - 完整驗證 EAB 綁定、24 小時短效憑證自動續約與零中斷重載；並明確區分 `openbao`（MPL-2.0）與 `vault`（BUSL-1.1 / BSL 1.1）授權差異 | [`07`](../UbuntuPQC/07_COMBO_A_ACME_AUTO_ROTATION_HYBRID_TLS.md) |
| **純後量子 PKI 體積衝擊** | Ubuntu 26.04 原生 `openssl` `3.5.5` (`Main`) | - `ECDSA P-256` 單張憑證 `583 B` / TLS 鏈 `1,011 B`；**`ML-DSA-65`** 單張 **`5,716 B`** / TLS 鏈 **`12,594 B`**（約 12.5 倍）<br>- 1 筆撤銷 CRL：`ECDSA` `253 B` vs **`ML-DSA-65` `3,501 B`（13.84 倍）**<br>- OCSP 回應：`ECDSA` `901 B` vs `ML-DSA-65` `9,272 B`（10.29 倍；加 `-resp_no_certs` 降至 `3,679 B` / 4.08 倍） | [`08`](../UbuntuPQC/08_COMBO_B_PURE_MLDSA_PKI_AND_CRL_LAB.md) |

---

## 3. 六大常見客戶／SI 反對意見與實戰應對話術

### 反對意見 1：「RHEL 10 也有 OpenSSL 3.5 跟 `crypto-policies`，Ubuntu 沒有單一 `crypto-policies` daemon，憑什麼贏？」

- **真實心態**：客戶既有的 RHEL 團隊熟悉 `update-crypto-policies`，擔心改用 Ubuntu 後加密設定會散落在各個設定檔而失去統一控管。
- **應對原則（誠實承認 → 轉向治理與 TCO 戰場）**：
  1. **先承認事實**：完全認同 RHEL 10（以及 SLES 16）確實內建 OpenSSL 3.5 原生 PQC 與系統級 `crypto-policies`；Ubuntu 26.04 目前並沒有單一的 `crypto-policies` daemon，這是事實。
  2. **追問真實環境現況**：但企業現網有 80% 主機其實還在 **RHEL 8/9（OpenSSL 3.0.x）**，要吃到 RHEL 10 的原生 PQC 必須面臨跨大版升級與昂貴續約 TCO；而且當企業裡有 **Go、Java、Node.js 或容器服務** 時，RHEL 的 `crypto-policies` 並無法自動幫你盤點或改寫獨立加密庫。
  3. **Ubuntu Pro 勝出點**：Ubuntu 透過 **Ubuntu Pro 內附的 Landscape ＋ 標準化 Ansible Playbook**，不僅同樣能跨數百台主機統一推播 OpenSSL / Nginx / OpenSSH 加密群組策略，還多出 **CBOM 稽核可視性** 與 **`Universe` 23,000+ 套件的 10 年原廠修補（反觀 RHEL 的 EPEL 沒有 Red Hat SLA）**，且整體授權 TCO 顯著更低。

### 反對意見 2：「我們現在用免費的 Rocky / AlmaLinux 省授權費，為什麼要付錢買 Ubuntu Pro？」

- **真實心態**：從 CentOS 跳槽到 Rocky/AlmaLinux 的客戶習慣「OS 零授權費」，認為能跑就行。
- **應對原則（區分『沒出事的穩定』與『稽核背書的合規』）**：
  1. **點破合規盲區**：對一般測試機而言 Rocky/AlmaLinux 免費版沒問題；但面對 **NIST IR 8547、金管會資安檢查或歐美科技供應鏈稽核** 時，稽核員問的是「這套系統的 CVE 修補 SLA 誰簽字？FIPS 140-3 CMVP 證書編號在哪裡？」
  2. **揭露隱藏帳單**：Rocky/AlmaLinux 的免費社群分支**沒有原廠商業 SLA，也沒有可用的商業 FIPS 140-3 合規保證**。企業若事後為了過稽核去向第三方廠商（如 CIQ 或 TuxCare）加購企業支援與 FIPS 鎖定分支，不僅多頭採購，總價未必比較便宜，且 EPEL 套件依然切割治理。
  3. **Ubuntu Pro 的解法**：先透過 **Stage 1 CBOM 健檢**幫客戶找出「哪些少數節點屬於 **HVA（高價值資產）** 與對外邊界」，不必全公司盲目買單，只需將高風險邊界反代與合規節點導入 **Ubuntu Pro**，用最小預算取得 Canonical 單一原廠 10～15 年 ESM 與 FIPS 合規背書。

### 反對意見 3：「Ubuntu 26.04 免費版也有 OpenSSL 3.5 原生 PQC，自己 `apt install` 不就好了？」

- **真實心態**：技術團隊看到 `UbuntuPQC/` 指南 `03` 都用 `Main` 倉庫就跑通了，誤以為免費版就能撐完企業 PQC 遷移。
- **應對原則（算給客戶看「2031 免費版斷層」與「工具鏈維運責任」）**：
  1. **2031 斷層陷阱**：Ubuntu 26.04 LTS 免費版只支援到 **2031 年 5 月**。NIST IR 8547 規定 2030 年底完成 HVA 金鑰交換遷移、2031 年底完成數位簽章遷移、2035 年底全面禁用傳統演算法。**用免費版，代表系統剛好在數位簽章全面切換的關鍵年份斷保**，屆時工程師只能被迫在最高風險期整批重灌或升版。
  2. **`Universe` 關鍵拼圖缺口**：真正要上線企業級 PQC，不能只靠 Nginx 單機設定——你需要 **`softhsm2` / `pkcs11-provider`（HSM 對接）、`certbot`（ACME 自動輪替）、`testssl.sh` / `nmap`（持續稽核）與 `ansible`（批次派送）**，這些元件全部都在 **`Universe`** 倉庫！免費版不對 `Universe` 提供原廠安全維護承諾，唯有 **Ubuntu Pro** 才提供 10 年（至 2036/05）乃至 Legacy Support 15 年（至 2041/05）的全倉庫修補與 FIPS 140-3 支援。

### 反對意見 4：「我們舊系統跑在 RHEL 8/9、CentOS、Ubuntu 24.04 或 Go/Java 上，不可能為了 PQC 全部重寫或整台換 OS！」

- **真實心態**：業務系統不能停機，研發資源有限，客戶一聽到「換 OS」就想直接拒絕會議。
- **應對原則（亮出「邊界卸載木馬切入法」王牌）**：
  1. **完全同意不要亂動核心**：這正是我們最核心的架構建議——**千萬不要在生產中的 Ubuntu 24.04 或 RHEL 9 主機上硬編譯 OQS 外掛（不僅不在 FIPS 邊界內，還會破壞原廠維護）**，也不要逼研發重寫老舊 Java/Go 服務。
  2. **展示 Stage 2 解法**：只要在既有系統前端部署一台（或一對 HA）**Ubuntu 26.04 LTS Nginx 反向代理閘道**，由前端統一執行 `X25519MLKEM768`（或 Level 5 `SecP384r1MLKEM1024`）抗量子握手，後端維持既有協定轉發。我們已在 LXD 沙盒實測驗證：後端維持 Ubuntu 24.04 完全免改碼，即可在前端即時阻斷 HNDL 側錄，同時順手完成 WAF/Load Balancer 的 **MTU 1400–1500** 封包排查。

### 反對意見 5：「2030/2031 年還早吧？客戶現在不會編預算做 PQC 遷移。」

- **真實心態**：面對還有 4～5 年的聯邦死線，業務與客戶都容易產生拖延心理。
- **應對原則（把「未來死線」轉成「今年就會撞上的三件事」）**：
  1. **HNDL 是「現在進行式」**：金融交易、個人資料與半導體／IC 設計機密只要需要保密 5 年以上，**2026 年底被側錄的流量，等到 2031 年就能被解開**——等 2030 年才換鎖，2026～2029 年送出去的機密早已暴露。
  2. **2027 年採購問卷與稽核要求**：OMB M-26-15 與歐美品牌大廠已經要求供應商在 2026–2027 年交出 **CBOM 清冊與 PQC 遷移路線圖**；沒有這份清冊，明年就可能卡在供應鏈資安複評。
  3. **硬體與網路改造成本前置期長**：從我們實測數據看到，混合金鑰交換會讓 `ClientHello` 從 `226 B` 暴增到 `1,402 B`，純 `ML-DSA-65` 憑證鏈更是 ECDSA 的 **12.5 倍（`12,594 B`）**、CRL 高達 **13.84 倍**——舊版 WAF、防火牆 SSL 檢測與實體 HSM 汰換動輒需要 12～24 個月預算與採購週期，**現在做 Stage 1 健檢（1～2 週）正是為了避免明年預算編錯方向**。

### 反對意見 6：「SI 做這個案子能賺什麼？單賣 Ubuntu Pro 訂閱毛利有限，為什麼要花工程師時間推？」

- **真實心態**：種子 SI 老闆與業務主管最在乎資源投入產出比（ROI）。
- **應對原則（用「三階段標案拆解」算給 SI 看）**：
  1. **這不是純賣軟體授權，而是高毛利資安顧問＋系統整合大門**：我們把整個專案切分為 **Stage 1（1～2 週 CBOM 健檢）→ Stage 2（2～4 週邊界卸載 PoC）→ Stage 3（HSM＋ACME 自動化＋十年合規上線）**。前面兩個階段都是 **SI 獨享的高毛利專業服務費**，而且代理商免費提供已經實測通過的檢測腳本與 LXD 一鍵驗證工具，讓 SI 幾乎不用自己燒研發工時。
  2. **邊界卸載是搶佔競爭對手地盤的最佳木馬**：原本客戶機房全跑 RHEL 或 Rocky，SI 很難切進去；透過 Stage 2 的「Ubuntu 26.04 邊界卸載閘道」，SI 不必挑戰客戶原本維運團隊就能先拿下一塊合法預算，進而在 Stage 3 把週邊代理節點、PKI 自動化（OpenBao/Certbot/Ansible）與多年期 **Ubuntu Pro** 續約生態鎖在自己手上。
  3. **原廠與代理商雙重護航**：參與 2027 年 4 月聯合研討會的 **2～3 家種子 SI**，將享有優先 **Deal Registration（商機報備）**、MDF 聯合獲客名單，以及代理商技術顧問的早期陪跑支援。
