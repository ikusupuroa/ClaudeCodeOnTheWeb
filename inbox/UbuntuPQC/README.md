# UbuntuPQC (Ubuntu 後量子密碼學實機測試與驗證模組)

## 1. 核心定位
本目錄專注於 **Ubuntu 後量子密碼學（PQC, Post-Quantum Cryptography）** 之實機測試、自動化驗證腳本開發與真實終端實測日誌歸檔。
核心驗證範疇涵蓋：
- **NIST 標準後量子演算法**：FIPS 203（`ML-KEM`）、FIPS 204（`ML-DSA`）與 FIPS 205（`SLH-DSA`）。
- **Ubuntu 26.04 LTS 原生 PQC 堆疊**：內建 OpenSSL 3.5+ 原生 PQC 演算法支援與 OpenSSH 正式混合金鑰交換 `mlkem768x25519`。
- **Nginx TLS 1.3 混合金鑰交換**：配置與實測 `X25519MLKEM768`（優先群組 `X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1`）端到端抗量子傳輸通道。
- **Ubuntu 24.04 LTS 過渡方案測試**：OpenSSL 3.0 搭配 Open Quantum Safe（`liboqs` / `oqsprovider`）與 `openssl.cnf` 動態載入驗證，以及 OpenSSH 早期草案 `sntrup761` 相容性對照。

---

## 2. 職責邊界

### 涵蓋範圍
- **環境就緒度檢測**：開發與維護本機／遠端主機 PQC 就緒度自動檢查腳本（`.sh` / `.py`）。
- **混合協商實機驗證**：Nginx TLS 1.3（`X25519MLKEM768`）、OpenSSH KEX（`mlkem768x25519`）與 OpenSSL KEM / 數位簽章實機交涉測試。
- **實測報告與日誌歸檔**：產出編號測試指南（如 `01_...md`），完整收錄使用者實機終端執行輸出與驗證結果。
- **CBOM 盤點實驗**：密碼學軟體材料清單（Cryptographic Bill of Materials）盤點工具與合規基線檢測實驗。

### 排除範圍
- 一般古典 OpenSSL / TLS / SSH 基礎概念說明與系統維運手冊（歸屬 [`../UbuntuServer/README.md`](../UbuntuServer/README.md)）。
- CVE 弱點掃描、分析報告與修補驗證測試（歸屬 [`../UbuntuCVEs/README.md`](../UbuntuCVEs/README.md)）。
- Ubuntu Pro CLI 訂閱授權機制與 ESM / FIPS 服務啟用原理（歸屬 [`../UbuntuProClient/README.md`](../UbuntuProClient/README.md)）。

---

## 3. 關聯設計與背景脈絡
- **關聯前瞻議題**：[`../IDEAS.md`](../IDEAS.md)（章節 `議題探討（2026-12-04）：後量子加密（PQC）於 Ubuntu 系統與傳輸安全之演進` ／ 導覽面板 `情境 10`）。
- **參考簡報素材**：`/Users/chenjunyu/Documents/C_產品 Products/Ubuntu/05_推廣與應用 Enablement/2026-09_B5_Ubuntu 推廣計劃/議題討論/pqc_strategy_and_ubuntu_26_04_briefing.md`。

---

## 4. 主要檔案清單

| 檔案名稱 | 類型 | 說明 | 驗證狀態 |
| :--- | :--- | :--- | :---: |
| `README.md` | 工作說明 | 本目錄核心定位、職責邊界、關聯脈絡與接手指引 | `0%`（僅文件架構） |
| [`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md) | 商用總指南與索引 | 商業與法規驅動力、FIPS 140-3 紅線、四大落地前提（TCO/RACI/MTU）、六大情境矩陣與 `01 ~ 08` 索引 | `總指南索引（01～08 實測覆蓋率 100.0%）` |
| [`01_LXD_SANDBOX_AND_PQC_READINESS.md`](01_LXD_SANDBOX_AND_PQC_READINESS.md) | 實戰指南（入門） | Ubuntu Desktop + LXD 沙盒建置、快照治理與 Ubuntu 24.04 / 26.04 OS PQC 就緒度基準檢測 | `已實測通過（2026-12-12，含潔淨室盲測）` |
| [`scripts/01_pqc_readiness_check.sh`](scripts/01_pqc_readiness_check.sh) | 自動化檢測腳本 | 僅用 Ubuntu `Main` 內建指令檢測 OS、OpenSSL（`ML-KEM` / `X25519MLKEM768` / `ML-DSA` / `SLH-DSA`）、OpenSSH KEX 與 `nginx` / `openssh-server` `libssl` 連結 | `已實測通過（24.04 & 26.04）` |
| [`02_CBOM_CRYPTOGRAPHIC_INVENTORY_GUIDE.md`](02_CBOM_CRYPTOGRAPHIC_INVENTORY_GUIDE.md) | 實戰指南（基礎） | CBOM 盤點：`testssl.sh` / `nmap`（`Universe`）掃描網路端點，`openssl` / `dpkg-query` / `ldd` / `python3-cryptography`（`Main`）盤點本機與 Go/Java/Node/容器，對齊 OMB M-26-15 | `已實測通過（2026-12-12；2026-12-14 潔淨室盲測）` |
| [`scripts/02_cbom_scan.py`](scripts/02_cbom_scan.py) | 自動化檢測腳本 | Python 3 標準函式庫撰寫之雙層 CBOM 盤點腳本（整合 OS/OpenSSL、`dpkg-query`、`ldd`、憑證/SSH 金鑰與 `ss`/`nmap`/`testssl` 端點探測），產出 `/tmp/cbom_report.json` | `已實測通過（24.04 & 26.04）` |
| [`03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md`](03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md) | 實戰指南（基礎/中階） | Ubuntu 26.04 LTS（`Main`）原生 OpenSSL 3.5+ / OpenSSH / Nginx，含 NIST Level 3 vs CNSA 2.0 Level 5 參數對照 | `已實測通過（2026-12-12，含潔淨室盲測）` |
| [`04_NETWORK_MTU_APP_COMPATIBILITY_BENCHMARK.md`](04_NETWORK_MTU_APP_COMPATIBILITY_BENCHMARK.md) | 實戰指南（中階） | 網路 MTU 1400–1500 分段風險、Go/Java/Python/Docker 相容性、CPS 效能壓測與 26.04 `nginx`（`Main`）反代卸載 | `已實測通過（2026-12-12，含潔淨室盲測）` |
| [`05_UBUNTU_2404_OQS_TRANSITION_GUIDE.md`](05_UBUNTU_2404_OQS_TRANSITION_GUIDE.md) | 實戰指南（中/進階） | Ubuntu 24.04 LTS 查證官方倉庫未收錄 `liboqs-dev`/`oqs-provider`、隔離編譯 `liboqs` ＋ `oqs-provider` 驗證、`sntrup761` 對照與非 FIPS 禁用風險（實務優先改用 26.04 反代卸載） | `已實測通過（2026-12-12，含潔淨室盲測）` |
| [`06_PKCS11_HSM_PRIVATE_KEY_PROTECTION.md`](06_PKCS11_HSM_PRIVATE_KEY_PROTECTION.md) | 實戰指南（進階） | `softhsm2`（`Universe`）＋ `pkcs11-provider`（`Universe`）＋ `p11-kit`（`Main`）保護古典私鑰不落地 ＋ 混合傳輸（註：尚未支援 PKCS#11 3.2 `ML-DSA`）與實體 HSM / DR 規劃 | `已實測通過（2026-12-13，含潔淨室盲測）` |
| [`07_COMBO_A_ACME_AUTO_ROTATION_HYBRID_TLS.md`](07_COMBO_A_ACME_AUTO_ROTATION_HYBRID_TLS.md) | 實戰指南（進階） | 組合 A：`openbao` Snap（MPL-2.0）／Canonical `vault` Snap（BUSL-1.1 (BSL 1.1)）＋ `certbot`（`Universe`）＋ `nginx`（`Main`）＋ `ansible`（`Universe`）自動輪替閉環 | `已實測通過（2026-12-13，含潔淨室盲測）` |
| [`08_COMBO_B_PURE_MLDSA_PKI_AND_CRL_LAB.md`](08_COMBO_B_PURE_MLDSA_PKI_AND_CRL_LAB.md) | 實戰指南（專家/前瞻） | 組合 B：Ubuntu 26.04 原生 `openssl` 3.5+（`Main`）自建純 `ML-DSA-65 / 87` 雙層 CA 與 CRL/OCSP 體積實測（無 ACME/REST 介面；註：`dogtag-pki` 已未收錄於 26.04 官方倉庫，自動化內網 PKI 請採組合 A） | `已實測通過（2026-12-14，含潔淨室盲測）` |

> **嚴格完成度準據**：目前已實測覆蓋 **`8 / 8`（`100.0%`）**（指南 `01` ~ `08` 全數完成 `demo-ubuntu` LXD 容器實機日誌歸檔與潔淨室盲測）。

---

## 5. 適用對象與新對話接手指引
當開啟新對話並進入本目錄執行 PQC 任務時，可依循以下方式接手：
1. **撰寫與執行檢測腳本**：於本目錄下建立 `.sh` 或 `.py` 驗證腳本（例如 Ubuntu 26.04 / 24.04 OpenSSL、OpenSSH、Nginx PQC 就緒度與協商測試腳本）。
2. **歸檔實機測試輸出**：依循 [`00_UBUNTU_PQC_MASTER_GUIDE.md`](00_UBUNTU_PQC_MASTER_GUIDE.md) 之規劃架構，將使用者於 Ubuntu Desktop + LXD 沙盒及目標機（Ubuntu 26.04 LTS / 24.04 LTS）實測回傳之真實終端輸出完整寫入對應編號指南（如 `01_LXD_SANDBOX_AND_PQC_READINESS.md`、`02_CBOM_CRYPTOGRAPHIC_INVENTORY_GUIDE.md`、`03_UBUNTU_2604_NATIVE_PQC_SSH_NGINX.md` 等）。
3. **同步更新面板狀態**：新增實測指南與真實終端輸出後，須同步更新本表與根目錄 [`../index.html`](../index.html) 對應之模組進度與檔案清單。
