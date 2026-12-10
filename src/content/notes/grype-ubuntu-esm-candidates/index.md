---
title: 用 Grype 掃 Ubuntu 的套件清單，挑出需要 Ubuntu Pro ESM 的修補（20.04 與 24.04 對照）
pubDate: 2026-12-10
summary: 在 Ubuntu 20.04 與 24.04 各跑一次 Grype，只掃 dpkg 登記的套件，再用修補版本裡的 +esm 標記篩出 ESM 候選。20.04 的 6,538 筆比對紀錄裡有 193 筆是 ESM 候選，24.04 的 129 筆沒有任何 ESM 候選。
tags:
  - Security
  - Ubuntu Pro
  - Grype
  - CVE
environment:
  - Ubuntu 20.04.6 LTS 測試機（弱點掃描報告 report.html）
  - Ubuntu 24.04.5 LTS 測試機（截圖與報告）
  - Grype 0.122.1（腳本固定下載的版本）
  - 腳本用到 curl、sha256sum、tar、dpkg-query、awk、python3
references:
  - title: Canonical 公告：Ubuntu Certified Security Scanner Program
    url: https://canonical.com/blog/canonical-launches-the-ubuntu-certified-security-scanner-program
  - title: Ubuntu 文件：Expanded Security Maintenance（ESM）
    url: https://documentation.ubuntu.com/security/security-updates/esm/
  - title: Ubuntu 發布週期與支援期限
    url: https://ubuntu.com/about/release-cycle
  - title: Grype 0.122.1 原始碼：fix channel 設定（ubuntu-esm）
    url: https://github.com/anchore/grype/blob/v0.122.1/cmd/grype/cli/options/fix_channels.go
  - title: Ubuntu CVE 頁面：CVE-2025-48384（git）
    url: https://ubuntu.com/security/CVE-2025-48384
  - title: Ubuntu CVE 頁面：CVE-2025-32462（sudo）
    url: https://ubuntu.com/security/CVE-2025-32462
  - title: Ubuntu CVE 頁面：CVE-2025-41244（open-vm-tools）
    url: https://ubuntu.com/security/CVE-2025-41244
  - title: Canonical Livepatch：是否需要重開機
    url: https://ubuntu.com/security/livepatch/docs/client/explanation/troubleshooting/do-i-need-to-reboot/
---

## 探討議題

弱點掃描報告常常一打開就是幾千列，看不出哪些是真的要處理、哪些處理方式要付費。我自己的疑問是：**同樣是 Ubuntu 的舊版本，報告裡哪些修補要靠 Ubuntu Pro 的 ESM 才拿得到？**

背景有兩個：

- Ubuntu 20.04 LTS 的標準支援在 2025 年 5 月結束，Ubuntu Pro 的 ESM 把安全維護延長到 2030 年 5 月；24.04 LTS 的標準支援到 2029 年 5 月（見[發布週期](https://ubuntu.com/about/release-cycle)）。所以同一份掃描流程，在兩個版本上的結果應該會不同。
- Canonical 在 12 月推出 Ubuntu 認證掃描工具計畫，Anchore Grype 是首批通過的弱點掃描工具，評測範圍包含 ESM 提供的修補，本站導讀見〈[Canonical 推出 Ubuntu 資安掃描工具認證計畫](../../articles/ubuntu-certified-security-scanner-program/)〉。

這篇筆記的做法是：用 Grype 掃 dpkg 登記的套件，把有 ESM 修補版本的紀錄獨立出來，產出一份可以排序的 HTML 報告，並在 20.04 與 24.04 各跑一次對照。

## 實作筆記與畫面

### 先講踩到的坑：不要掃整個根目錄

我一開始讓 Grype 掃整個根目錄，它得讀過數萬個檔案，最後 Linux 核心因為記憶體不足把 Grype 終止了。後來改成從 dpkg 取得 Ubuntu 套件清單，只掃 dpkg 登記的 DEB 套件，並降低程序優先權、限制記憶體。下面的腳本就是這個做法。

### 腳本怎麼分工

用一般帳號（不是 root）在測試機開 Bash，從**同一個終端機、同一個目錄**依序貼三段。看到「1/3 準備完成」再貼第 2 段，看到「2/3 掃描成功」再貼第 3 段。

- **第 1 段**：下載 Grype 0.122.1，用發布頁的 SHA-256 清單核對下載檔，再用 `dpkg-query` 把已安裝的套件轉成 purl（package URL，套件的統一識別格式）清單。
- **第 2 段**：把清單交給 Grype，輸出成五欄的 TSV（套件、已安裝版本、CVE、嚴重度、修補版本），檢查每一行都有五欄，再用修補版本裡的 `+esm` 或 `~esm` 加數字篩出 ESM 候選。全部成功才建立 `.scan-ok` 標記。
- **第 3 段**：確認有 `.scan-ok` 之後，產出 `report.html`，上半部是 ESM 候選，下半部是其他紀錄，兩區都能點表頭排序。

幾個設定值得記下來：`GRYPE_FIX_CHANNEL_UBUNTU_ESM_APPLY=always` 讓 Grype 一律參考 Ubuntu ESM 的修補資料（Grype 的 `ubuntu-esm` 設定可以選 `never`、`always`、`auto`，`auto` 會依 SBOM 資料判斷是否套用）；`GOMAXPROCS=1` 限制 Go 只用一個 CPU；`GOMEMLIMIT=896MiB` 是 Go 的記憶體回收目標，不是硬上限；`nice -n 10` 降低優先權。掃描要多久，要看主機和弱點資料庫的下載速度。

### 步驟 1：下載 Grype 並匯出套件清單

```bash
unset WORK OUT BASE_DIR
if [ "$(id -u)" -ne 0 ] && BASE_DIR="$PWD" && WORK=$(mktemp -d "${BASE_DIR}/.grype-tmp.XXXXXX"); then
  VER="0.122.1"; ARCH=$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')
  URL="https://github.com/anchore/grype/releases/download/v${VER}"; TAR="grype_${VER}_linux_${ARCH}.tar.gz"
  if curl -fsSL "$URL/$TAR" -o "$WORK/$TAR" && curl -fsSL "$URL/grype_${VER}_checksums.txt" -o "$WORK/sum.txt" && \
     (cd "$WORK" && grep " $TAR$" sum.txt | sha256sum -c - >/dev/null) && \
     tar -xzf "$WORK/$TAR" -C "$WORK" grype && chmod +x "$WORK/grype" && \
     REL=$(. /etc/os-release && echo "$VERSION_ID") && \
     (set -o pipefail; dpkg-query -W -f='${db:Status-Status}\t${Package}\t${Architecture}\t${Version}\n' | \
      awk -F'\t' -v r="$REL" '$1=="installed"{printf "pkg:deb/ubuntu/%s@%s?arch=%s&distro=ubuntu-%s\n",$2,$4,$3,r}' > "$WORK/purls.txt") && \
     [ -s "$WORK/purls.txt" ]; then
    echo "1/3 準備完成（共 $(wc -l < "$WORK/purls.txt") 個套件），暫存目錄：$WORK"
  else
    [ "$(dirname -- "$WORK")" = "$BASE_DIR" ] && [[ "$(basename -- "$WORK")" == .grype-tmp.?????? ]] && rm -rf -- "$WORK"
    unset WORK; echo "錯誤：下載、雜湊比對或套件匯出失敗，已中止並清理。"
  fi
else
  unset WORK BASE_DIR; echo "錯誤：請用一般帳號執行或暫存目錄建立失敗。"
fi
```

![第 1 段在 24.04 測試機執行完成，匯出 670 個套件](./images/01-stage1-prepare.png)

這輪是 24.04 測試機，共匯出 670 個套件。

```text
1/3 準備完成（共 670 個套件），暫存目錄：/home/user/.grype-tmp.lnKSFA
```

### 步驟 2：掃描弱點並篩選 ESM 候選

```bash
unset OUT
if [ -n "${BASE_DIR:-}" ] && [ "$(dirname -- "${WORK:-}")" = "$BASE_DIR" ] && [[ "$(basename -- "${WORK:-}")" == .grype-tmp.?????? ]] && [ -x "$WORK/grype" ] && [ -s "$WORK/purls.txt" ]; then
  if OUT=$(mktemp -d "${BASE_DIR}/grype-report-$(date +%Y%m%d-%H%M%S).XXXXXX"); then
    if HOME="$WORK" GRYPE_DB_CACHE_DIR="$WORK/db" GRYPE_CHECK_FOR_APP_UPDATE=false \
       GRYPE_FIX_CHANNEL_UBUNTU_ESM_APPLY=always GOMAXPROCS=1 GOMEMLIMIT=896MiB \
       nice -n 10 "$WORK/grype" "purl:$WORK/purls.txt" --by-cve -o template \
       -t <(echo '{{range .Matches}}{{.Artifact.Name}}{{"\t"}}{{.Artifact.Version}}{{"\t"}}{{.Vulnerability.ID}}{{"\t"}}{{.Vulnerability.Severity}}{{"\t"}}{{range .Vulnerability.Fix.Versions}}{{.}},{{end}}{{"\n"}}{{end}}') \
       > "$OUT/all-findings.tsv" && \
       python3 -c 'import re,sys;from pathlib import Path;esm=[];[sys.exit(f"錯誤：all-findings.tsv 第 {i} 行欄位不完整（僅 {len(c)} 欄，預期 5 欄）") if len(c:=l.split("\t"))!=5 else (esm.append(l) if re.search(r"[+~]esm[0-9]",c[4]) else None) for i,l in enumerate(Path(sys.argv[1]).read_text().splitlines(),1) if l];Path(sys.argv[2]).write_text("\n".join(esm)+("\n" if esm else ""))' "$OUT/all-findings.tsv" "$OUT/esm-candidates.tsv" && \
       touch "$OUT/.scan-ok"; then
      echo "2/3 掃描成功！總弱點: $(wc -l < "$OUT/all-findings.tsv") 筆 | ESM 候選: $(wc -l < "$OUT/esm-candidates.tsv") 筆"
    else
      echo "錯誤：Grype 掃描中斷、資料格式異常或候選清單寫入失敗，未建立成功標記。"
    fi
  else
    echo "錯誤：無法建立報告目錄，已跳過掃描。"
  fi
  [ "$(dirname -- "$WORK")" = "$BASE_DIR" ] && [[ "$(basename -- "$WORK")" == .grype-tmp.?????? ]] && [ -d "$WORK" ] && rm -rf -- "$WORK"
  unset WORK
else
  echo "錯誤：找不到有效的第 1 段暫存環境，請重新執行第 1 段。"
fi
```

![第 2 段掃描完成，129 筆比對，ESM 候選 0 筆](./images/02-stage2-scan.png)

```text
 ✔ Vulnerability DB                [updated]
 ✔ Scanned for vulnerabilities     [129 vulnerability matches]
   ├── by severity: 0 critical, 0 high, 111 medium, 14 low, 4 negligible
   └── by status:   0 fixed, 129 not-fixed, 0 ignored
2/3 掃描成功！總弱點: 129 筆 | ESM 候選: 0 筆
```

### 步驟 3：產出互動式 HTML 報告

```bash
if [ -n "${OUT:-}" ] && [ -f "$OUT/.scan-ok" ] && [ -f "$OUT/all-findings.tsv" ]; then
  python3 - "$OUT" <<'PY'
import re, socket, sys
from html import escape
from pathlib import Path

out = Path(sys.argv[1])
host = socket.gethostname()
os_ver = next((l.split("=",1)[1].strip('"') for l in Path("/etc/os-release").read_text().splitlines() if l.startswith("PRETTY_NAME=")), "Ubuntu")
lines = [l.split("\t") for l in (out / "all-findings.tsv").read_text().splitlines() if l]
esm_rows, other_rows = [], []
for r in lines:
    is_esm = len(r) > 4 and bool(re.search(r"[+~]esm[0-9]", r[4]))
    (esm_rows if is_esm else other_rows).append((r, is_esm))

def make_trs(items):
    return "\n".join(f"<tr><td>{escape(r[0])}</td><td>{escape(r[1])}</td><td><a href='https://ubuntu.com/security/{escape(r[2])}' target='_blank'>{escape(r[2])}</a></td><td>{escape(r[3])}</td><td>{escape(r[4].rstrip(','))}</td><td>{'是' if f else '—'}</td></tr>" for r, f in items)

html = f"""<!doctype html><html lang="zh-Hant"><head><meta charset="utf-8"><title>{escape(host)} 弱點盤點報告</title>
<style>body{{font:15px/1.6 system-ui,sans-serif;max-width:96rem;margin:2rem auto;padding:0 1rem;color:#20262c}}.note{{background:#f0f6fc;border-left:4px solid #005172;padding:.8rem 1.2rem;margin:1rem 0;border-radius:4px}}details{{margin:1.5rem 0;border:1px solid #d0d7de;border-radius:6px;background:#fff}}summary{{font-size:1.15rem;font-weight:700;padding:.8rem 1rem;background:#f6f8fa;cursor:pointer;user-select:none}}table{{width:100%;border-collapse:collapse;font-size:.9rem}}th{{background:#1e3242;color:#fff;text-align:left;cursor:pointer;user-select:none}}th:hover{{background:#2c485e}}th,td{{padding:.5rem;border-bottom:1px solid #ddd}}tr:nth-child(even){{background:#f4f6f8}}a{{color:#005172}}</style></head><body>
<h1>{escape(host)} 弱點盤點報告，OS 版本：{escape(os_ver)}</h1>
<p><strong>弱點比對總計：</strong>共 {len(lines)} 筆，其中 <strong>{len(esm_rows)}</strong> 筆標示為 <strong>ESM 候選</strong>（可透過 Ubuntu Pro 修補），其餘為 {len(other_rows)} 筆。</p>
<div class="note"><strong>針對核心套件 (linux-kvm) 之評估說明：</strong>報告中多數非 ESM 弱點集中於虛擬化核心 <code>linux-kvm</code>，係因舊版核心累積大量上游歷史 CVE 所致。部分核心弱點在特定雲端環境下實際影響風險極低；若無法立即升級至較新 LTS 版本，建議透過 Ubuntu Pro 內建的 <strong>Kernel Livepatch（核心熱修補）</strong>與標準核心更新機制，在不重開機的情況下優先修補關鍵高危漏洞。</div>
<details open><summary>上半部：Ubuntu Pro ESM 候選修補清單（共 {len(esm_rows)} 筆，點擊標題可展開/收縮，點擊表頭可排序）</summary>
<table><thead><tr><th onclick="sortTbl(this,0)">套件 ⇅</th><th onclick="sortTbl(this,1)">已安裝版本 ⇅</th><th onclick="sortTbl(this,2)">弱點 (CVE) ⇅</th><th onclick="sortTbl(this,3)">嚴重度 ⇅</th><th onclick="sortTbl(this,4)">ESM 修補版本 ⇅</th><th onclick="sortTbl(this,5)">ESM 候選 ⇅</th></tr></thead><tbody>{make_trs(esm_rows)}</tbody></table></details>
<details><summary>下半部：其他一般與核心弱點清單（共 {len(other_rows)} 筆，預設收縮，點擊展開）</summary>
<table><thead><tr><th onclick="sortTbl(this,0)">套件 ⇅</th><th onclick="sortTbl(this,1)">已安裝版本 ⇅</th><th onclick="sortTbl(this,2)">弱點 (CVE) ⇅</th><th onclick="sortTbl(this,3)">嚴重度 ⇅</th><th onclick="sortTbl(this,4)">修補版本 ⇅</th><th onclick="sortTbl(this,5)">ESM 候選 ⇅</th></tr></thead><tbody>{make_trs(other_rows)}</tbody></table></details>
<script>const sevRank={{Critical:4,High:3,Medium:2,Low:1,Negligible:0}};function sortTbl(th,col){{const tbody=th.closest('table').tBodies[0],rows=Array.from(tbody.rows);const asc=th.dataset.asc!=='1';th.dataset.asc=asc?'1':'0';rows.sort((a,b)=>{{let x=a.cells[col].innerText.trim(),y=b.cells[col].innerText.trim();if(col===3){{x=sevRank[x]??-1;y=sevRank[y]??-1;return asc?x-y:y-x;}}return asc?x.localeCompare(y):y.localeCompare(x);}});rows.forEach(r=>tbody.appendChild(r));}}</script></body></html>"""
(out / "report.html").write_text(html, encoding="utf-8")
print(f"3/3 全部完成！報告位置：{out / 'report.html'}")
PY
else
  echo "錯誤：未偵測到有效的掃描完成標記（.scan-ok），拒絕產出報告。"
fi
```

![第 3 段產出 report.html](./images/03-stage3-report.png)

```text
3/3 全部完成！報告位置：/home/user/grype-report-20261210-083915.DOO5Mh/report.html
```

第 2 段結束時會清掉這次下載的 Grype 和弱點資料庫，報告留在新建的 `grype-report-*` 目錄。打開 `report.html`，預設展開 ESM 候選清單，其他紀錄先收起來。報告標題會帶主機名稱，轉寄前要先看一下能不能公開。

### 步驟 4：兩個版本的結果對照

| 項目 | Ubuntu 20.04.6 LTS | Ubuntu 24.04.5 LTS |
| --- | ---: | ---: |
| 全部弱點比對紀錄 | 6,538 | 129 |
| ESM 候選 | 193 | 0 |
| 其他比對紀錄 | 6,345 | 129 |

20.04 的 193 筆 ESM 候選，嚴重度是 High 13 筆、Medium 138 筆、Low 42 筆，分布在 33 個套件，最多的是 `vim`（34 筆）、`curl`（24 筆）、`openssl`（23 筆）、`libxml2` 與 `python3.8`（各 17 筆）。其他 6,345 筆裡，`linux-kvm` 一個套件就占了 6,022 筆。

24.04 的 129 筆，Grype 的狀態全部是 `not-fixed`，也就是目前沒有已發布的修補版本；報告裡的修補版本欄是空的，所以沒有 ESM 候選。嚴重度是 Medium 111 筆、Low 14 筆、Negligible 4 筆。

報告列數不等於不同 CVE 的數量：同一個 CVE 可以出現在不同套件的紀錄裡，例如 24.04 的 CVE-2026-19411 同時出現在 `secureboot-db` 與 `shim-signed`，所以 129 筆紀錄對應 128 個不同的 CVE。

### 步驟 5：挑三筆，核對 Canonical 的資料

20.04 的 ESM 候選裡，我挑了三筆，沿著報告裡的 CVE 連結去看 Ubuntu 的 CVE 頁面：

| 套件 | 報告中的已安裝版本 | 報告中的 ESM 修補版本 | Canonical 資料 |
| --- | --- | --- | --- |
| git | `1:2.25.1-1ubuntu3.14` | `1:2.25.1-1ubuntu3.14+esm1` | [CVE-2025-48384](https://ubuntu.com/security/CVE-2025-48384) |
| open-vm-tools | `2:11.3.0-2ubuntu0~ubuntu20.04.8` | `2:11.3.0-2ubuntu0~ubuntu20.04.8+esm1` | [CVE-2025-41244](https://ubuntu.com/security/CVE-2025-41244) |
| sudo | `1.8.31-1ubuntu1.5` | `1.8.31-1ubuntu1.5+esm1` | [CVE-2025-32462](https://ubuntu.com/security/CVE-2025-32462) |

三筆在 Canonical 的資料裡，20.04（focal）的修補版本都和報告一致，更新來源是 `esm-infra`，也就是要有 Ubuntu Pro 才拿得到。對照之下，sudo 在 24.04（noble）的修補版本 `1.9.15p5-3ubuntu5.24.04.1` 走的是一般的 `security` 來源。

報告只告訴我「有一個修補版本」，主機現有的更新來源選不選得到那個版本，要另外看：

```bash
apt-cache policy git
```

### 我的觀察

- **報告的一個數字不夠，要拆成「ESM 候選」和「其他」。** 20.04 一整份報告 6,538 筆，屬於 ESM 的是 193 筆，每一筆都有 ESM 修補版本可以對照。
- **ESM 候選是用修補版本的字串判斷的。** 腳本找的是 `+esm` 或 `~esm` 加數字，沒有這個標記就不會被分進 ESM 候選，所以它是一個篩選的方法，不是 Canonical 的正式分類。
- **報告上方那段 `linux-kvm` 的說明是腳本裡寫死的文字**，不是從這次掃描結果得出來的。要知道這台機器的核心弱點集中在哪，要看報告實際列出的套件；Livepatch 能不能修、要不要重開機，則要拿正在跑的核心對 Canonical 的公告（見[Livepatch 說明](https://ubuntu.com/security/livepatch/docs/client/explanation/troubleshooting/do-i-need-to-reboot/)）。
- **24.04 沒有 ESM 候選，不代表沒有弱點。** 它還在標準支援期內，已發布的修補走一般更新；剩下的 129 筆是尚未有修補版本的紀錄。
