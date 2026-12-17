# 0001: 技術事實零誇大與誠實競品定位準則

面對企業資安與系統架構師評估 RHEL 9/10、SLES 及 Rocky/AlmaLinux 等替代方案時，所有對外簡報、競品攻防卡與技術提案皆必須嚴格陳述已實測或具公開出處之技術事實，嚴禁誇大 Ubuntu 功能或貶抑競品既有能力；我們決定以「2031 免費版斷層對比 2036/2041 Pro 長週期」、「TCO 與 Universe 十年原廠修補取代無 SLA 的 EPEL」、「邊界卸載木馬切入法」及「100% 實機驗證 Lab」四項差異化優勢作為正面對決軸線。

## Considered Options

- **誇大差異化話術（例如宣稱僅 Ubuntu 支援 OpenSSL 3.5 PQC 或宣稱 Ubuntu 內建單一 `crypto-policies`）**：此做法在資深 RHEL/SLES 工程師或 POC 現場查證時會立即破功，摧毀代理商與原廠的技術公信力。
- **誠實揭露邊界並轉化為架構與商業對決（本決策）**：公開承認 RHEL 10（與 SLES 16）同樣內建 OpenSSL 3.5 原生 PQC，且 RHEL 具備系統級 `crypto-policies` daemon，而 Ubuntu 並無對應之單一全域密碼策略常駐程式，改以 Landscape 搭配 Ansible Playbook 達成機群一致治理；將戰場拉回無人能反駁的週期斷層、套件維護權責、無痛切入架構與實測證據。

## Consequences

- 所有面向客戶與種子 SI 的技術說帖必須同步標示真實邊界，例如 Ubuntu 24.04 僅能以非 FIPS 之 OQS 外掛測試過渡、Ubuntu 26.04 剛上市時 FIPS 140-3 CMVP 認證尚有 6 至 18 個月時程差，以及 `softhsm2` 尚未支援 PKCS#11 3.2 `ML-DSA`。
- 銷售與技術顧問團隊必須將競品討論重心由「單一演算法有無」導向「2030/2031→2035 全週期 TCO 與合規歸屬」，避免落入純功能清單比拼。
