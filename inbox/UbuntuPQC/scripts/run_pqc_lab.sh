#!/usr/bin/env bash
# ==============================================================================
# Ubuntu PQC Lab One-Command Verification & Demo Runner (run_pqc_lab.sh)
# 適用環境：已安裝 LXD 且當前使用者具備 lxd 操作權限之 Ubuntu Desktop / Server
# 涵蓋指南：01 ~ 08 全系列實戰自動化驗證與現場 Demo 部署
# 安全守則：所有受控容器一律以 pqc-lab- 命名；清理與刪除嚴格限定 ^pqc-lab- 前綴，
#           絕不觸碰宿主機任何其他既有 LXD 容器或虛擬機。
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GITHUB_RAW_BASE="https://raw.githubusercontent.com/ikusupuroaj/ubuntu-pqc-lab/main/scripts"
CONTAINER_PREFIX="pqc-lab-"

# 預設參數
GUIDE=""
MODE="verify"
DO_CLEANUP=false
OFFLINE_DIR=""

# 執行期狀態追蹤
HOST_STAGE_DIR=""
PASS_COUNT=0
FAIL_COUNT=0
declare -a REPORT_LINES=()
declare -a DEMO_GUIDES_DEPLOYED=()

# 終端色彩設定（非 TTY 或 NO_COLOR 時自動退回純文字）
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_GREEN='\033[0;32m'
    C_RED='\033[0;31m'
    C_YELLOW='\033[0;33m'
    C_BLUE='\033[0;34m'
    C_BOLD='\033[1m'
    C_RESET='\033[0m'
else
    C_GREEN=''
    C_RED=''
    C_YELLOW=''
    C_BLUE=''
    C_BOLD=''
    C_RESET=''
fi

# ------------------------------------------------------------------------------
# 基礎日誌與報表函式
# ------------------------------------------------------------------------------
log_info() {
    printf "${C_BLUE}[INFO]${C_RESET} %s\n" "$1"
}

log_warn() {
    printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$1"
}

log_step() {
    printf "\n${C_BOLD}=== %s ===${C_RESET}\n" "$1"
}

record_pass() {
    local guide="$1"
    local check_name="$2"
    local detail="${3:-}"
    PASS_COUNT=$((PASS_COUNT + 1))
    local line
    if [ -n "${detail}" ]; then
        line="[PASS] [Guide ${guide}] ${check_name} (${detail})"
    else
        line="[PASS] [Guide ${guide}] ${check_name}"
    fi
    REPORT_LINES+=("${line}")
    printf "${C_GREEN}[PASS]${C_RESET} [Guide %s] %s%s\n" "${guide}" "${check_name}" "${detail:+ (${detail})}"
}

record_fail() {
    local guide="$1"
    local check_name="$2"
    local detail="${3:-}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    local line
    if [ -n "${detail}" ]; then
        line="[FAIL] [Guide ${guide}] ${check_name} (${detail})"
    else
        line="[FAIL] [Guide ${guide}] ${check_name}"
    fi
    REPORT_LINES+=("${line}")
    printf "${C_RED}[FAIL]${C_RESET} [Guide %s] %s%s\n" "${guide}" "${check_name}" "${detail:+ (${detail})}" >&2
}

usage() {
    cat <<'EOF'
用法：
  ./run_pqc_lab.sh [選項]

選項：
  --guide <01..08|all>   指定要驗證或展示的指南編號（不帶參數且於互動終端執行時進入選單）
  --mode <verify|demo>   執行模式：
                           verify（預設）：執行自動驗證、印出紅綠燈總結並清空 pqc-lab-* 容器
                           demo  ：完成部署與驗證後保留 pqc-lab-* 容器，並印出現場 Demo 指引
  --cleanup              僅執行安全清理：刪除所有名稱以 pqc-lab- 開頭的容器後結束
  --offline-dir <path>   指定離線媒體包目錄（匯入本地 LXD Image、APT 套件庫、Snap 與腳本）
  -h, --help             顯示此說明訊息

範例：
  ./run_pqc_lab.sh --guide 01 --mode verify
  ./run_pqc_lab.sh --guide 03 --mode demo
  ./run_pqc_lab.sh --guide all --mode verify
  ./run_pqc_lab.sh --offline-dir /mnt/usb/ubuntu-pqc-offline --guide 07 --mode verify
  ./run_pqc_lab.sh --cleanup
EOF
}

# ------------------------------------------------------------------------------
# 容器命名守衛與安全清理（嚴格限定 ^pqc-lab- 前綴）
# ------------------------------------------------------------------------------
assert_lab_container_name() {
    local cname="$1"
    case "${cname}" in
        pqc-lab-*)
            return 0
            ;;
        *)
            printf "${C_RED}[FATAL]${C_RESET} 拒絕操作非 %s 前綴容器：%s\n" "${CONTAINER_PREFIX}" "${cname}" >&2
            exit 1
            ;;
    esac
}

list_lab_containers() {
    lxc list "${CONTAINER_PREFIX}" -c n --format csv </dev/null 2>/dev/null | grep -E '^pqc-lab-' || true
}

cleanup_pqc_lab_containers() {
    local containers
    containers="$(list_lab_containers)"
    if [ -z "${containers}" ]; then
        log_info "目前無殘留的 ${CONTAINER_PREFIX}* 容器。"
        return 0
    fi

    local c
    while IFS= read -r c; do
        [ -z "${c}" ] && continue
        assert_lab_container_name "${c}"
        log_info "正在刪除臨時實驗容器：${c}"
        lxc delete --force "${c}" </dev/null >/dev/null 2>&1 || true
    done <<< "${containers}"
}

on_exit() {
    local rc=$?
    if [ -n "${HOST_STAGE_DIR}" ] && [ -d "${HOST_STAGE_DIR}" ]; then
        rm -rf "${HOST_STAGE_DIR}"
    fi
    if [ "${MODE}" = "verify" ] && [ "${DO_CLEANUP}" = false ]; then
        log_info "執行 verify 模式退出清理（僅移除 ${CONTAINER_PREFIX}* 容器）..."
        cleanup_pqc_lab_containers
    fi
    exit "${rc}"
}

# ------------------------------------------------------------------------------
# LXD 與離線環境輔助函式
# ------------------------------------------------------------------------------
require_host_tools() {
    local missing=()
    local cmd
    for cmd in lxc awk grep sed mktemp; do
        if ! command -v "${cmd}" >/dev/null 2>&1; then
            missing+=("${cmd}")
        fi
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        printf "${C_RED}[ERROR]${C_RESET} 宿主機缺少必要工具：%s\n" "${missing[*]}" >&2
        exit 1
    fi
    if ! lxc info </dev/null >/dev/null 2>&1; then
        printf "${C_RED}[ERROR]${C_RESET} 無法連線 LXD daemon，請確認 lxd 已初始化且當前使用者具備 lxd 群組權限。\n" >&2
        exit 1
    fi
}

ensure_stage_dir() {
    if [ -z "${HOST_STAGE_DIR}" ] || [ ! -d "${HOST_STAGE_DIR}" ]; then
        HOST_STAGE_DIR="$(mktemp -d /tmp/pqc-lab-stage.XXXXXX)"
    fi
}

resolve_repo_script() {
    local filename="$1"
    ensure_stage_dir
    local dest="${HOST_STAGE_DIR}/${filename}"

    local candidate
    for candidate in \
        "${SCRIPT_DIR}/${filename}" \
        "${OFFLINE_DIR:+${OFFLINE_DIR}/repo/scripts/${filename}}" \
        "${OFFLINE_DIR:+${OFFLINE_DIR}/scripts/${filename}}"; do
        if [ -n "${candidate}" ] && [ -f "${candidate}" ]; then
            cp "${candidate}" "${dest}"
            chmod +x "${dest}"
            printf '%s\n' "${dest}"
            return 0
        fi
    done

    if [ -n "${OFFLINE_DIR}" ]; then
        printf "${C_RED}[ERROR]${C_RESET} 離線目錄 %s 中找不到必要腳本：%s\n" "${OFFLINE_DIR}" "${filename}" >&2
        return 1
    fi

    if ! command -v curl >/dev/null 2>&1; then
        printf "${C_RED}[ERROR]${C_RESET} 本機找不到 %s，且宿主機缺少 curl 無法 fallback 下載。\n" "${filename}" >&2
        return 1
    fi

    log_info "本機未偵測到 ${filename}，改從 GitHub Raw 下載至暫存區..." >&2
    if curl -fsSL "${GITHUB_RAW_BASE}/${filename}" -o "${dest}"; then
        chmod +x "${dest}"
        printf '%s\n' "${dest}"
        return 0
    fi

    printf "${C_RED}[ERROR]${C_RESET} 無法下載 ${GITHUB_RAW_BASE}/${filename}\n" >&2
    return 1
}

import_offline_image_if_present() {
    local ver="$1"
    local alias_name="pqc-offline-${ver//./}"
    if lxc image info "${alias_name}" </dev/null >/dev/null 2>&1; then
        return 0
    fi

    local img_dir="${OFFLINE_DIR}/images"
    [ -d "${img_dir}" ] || return 1

    # 1) 檢查拆分類 LXD 匯出檔（meta tarball + .root / .squashfs）
    local meta_file="" root_file=""
    meta_file="$(find "${img_dir}" -maxdepth 1 -type f \( -name "*${ver}*.tar.gz" -o -name "*${ver}*.tar.xz" -o -name "meta-*${ver}*" \) ! -name "*.root" | sort | head -n 1 || true)"
    if [ -n "${meta_file}" ]; then
        if [ -f "${meta_file}.root" ]; then
            root_file="${meta_file}.root"
        else
            root_file="$(find "${img_dir}" -maxdepth 1 -type f \( -name "*${ver}*.squashfs" -o -name "*${ver}*.img" \) | sort | head -n 1 || true)"
        fi
        log_info "從離線目錄匯入 LXD Image (${ver})：${meta_file}${root_file:+ + ${root_file}}"
        if [ -n "${root_file}" ]; then
            lxc image import "${meta_file}" "${root_file}" --alias "${alias_name}" </dev/null >/dev/null
        else
            lxc image import "${meta_file}" --alias "${alias_name}" </dev/null >/dev/null
        fi
        return 0
    fi
    return 1
}

get_image_ref() {
    local ver="$1"
    local offline_alias="pqc-offline-${ver//./}"
    if [ -n "${OFFLINE_DIR}" ]; then
        if import_offline_image_if_present "${ver}"; then
            printf '%s\n' "${offline_alias}"
            return 0
        fi
        if lxc image info "ubuntu:${ver}" </dev/null >/dev/null 2>&1; then
            printf 'ubuntu:%s\n' "${ver}"
            return 0
        fi
        printf "${C_RED}[ERROR]${C_RESET} 離線目錄 %s/images/ 找不到 Ubuntu %s Image，且本機亦無快取。\n" "${OFFLINE_DIR}" "${ver}" >&2
        return 1
    fi
    printf 'ubuntu:%s\n' "${ver}"
}

configure_container_offline_apt() {
    local cname="$1"
    local ver="$2"
    [ -n "${OFFLINE_DIR}" ] || return 0

    local apt_src="${OFFLINE_DIR}/apt/${ver}"
    if [ ! -d "${apt_src}" ]; then
        log_warn "離線目錄未提供 apt/${ver}（${apt_src}），容器將維持既有套件來源。"
        return 0
    fi

    log_info "設定 ${cname} 離線本地 APT 套件庫（apt/${ver}）..."
    lxc exec "${cname}" -- mkdir -p /opt/pqc-offline-apt </dev/null
    # 使用 tar 串流推送整包 .deb 與 Packages.gz（相容所有 LXD 版本）
    tar -C "${apt_src}" -cf - . | lxc exec "${cname}" -- tar -xf - -C /opt/pqc-offline-apt
    lxc exec "${cname}" -- bash -c '
      set -e
      if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
        mv /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list.d/ubuntu.sources.disabled
      fi
      if [ -f /etc/apt/sources.list ]; then
        mv /etc/apt/sources.list /etc/apt/sources.list.disabled
      fi
      echo "deb [trusted=yes] file:/opt/pqc-offline-apt ./" > /etc/apt/sources.list.d/pqc-offline.list
      apt-get update -qq
    ' </dev/null
}

get_container_ipv4() {
    local cname="$1"
    lxc list "^${cname}$" -c 4 --format csv </dev/null 2>/dev/null | awk '{print $1}' | head -n 1
}

launch_container() {
    local ver="$1"
    local cname="$2"
    assert_lab_container_name "${cname}"

    local image_ref
    image_ref="$(get_image_ref "${ver}")"

    if lxc info "${cname}" </dev/null >/dev/null 2>&1; then
        log_info "重建既有實驗容器：${cname}"
        lxc delete --force "${cname}" </dev/null >/dev/null
    fi

    log_info "啟動容器 ${cname}（映像：${image_ref}）..."
    lxc launch "${image_ref}" "${cname}" </dev/null >/dev/null

    local ip=""
    local i
    for i in $(seq 1 30); do
        ip="$(get_container_ipv4 "${cname}")"
        if [ -n "${ip}" ]; then
            break
        fi
        sleep 1
    done

    if [ -z "${ip}" ]; then
        log_warn "容器 ${cname} 等待 30s 仍未取得 IPv4（請檢查 lxdbr0 或 ufw）。"
    else
        log_info "容器 ${cname} 已取得 IPv4：${ip}"
    fi

    log_info "等待 ${cname} cloud-init 初始化完成..."
    lxc exec "${cname}" -- cloud-init status --wait </dev/null >/dev/null 2>&1 || true

    configure_container_offline_apt "${cname}" "${ver}"
}

apt_install_in_container() {
    local cname="$1"
    shift
    local pkgs="$*"
    lxc exec "${cname}" -- bash -c "
      set -e
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      apt-get install -y -qq ${pkgs}
    " </dev/null
}

push_file_to_root() {
    local local_path="$1"
    local cname="$2"
    local remote_name="$3"
    assert_lab_container_name "${cname}"
    lxc file push "${local_path}" "${cname}/root/${remote_name}" </dev/null >/dev/null
}

# ------------------------------------------------------------------------------
# Guide 01：LXD 沙盒與 24.04 / 26.04 PQC 就緒度基準檢測
# ------------------------------------------------------------------------------
run_guide_01() {
    log_step "Guide 01：Ubuntu 24.04 vs 26.04 原生 PQC 就緒度基準檢測"
    local c24="pqc-lab-2404"
    local c26="pqc-lab-2604"

    launch_container "24.04" "${c24}"
    launch_container "26.04" "${c26}"

    local readiness_script
    readiness_script="$(resolve_repo_script "01_pqc_readiness_check.sh")"
    push_file_to_root "${readiness_script}" "${c24}" "01_pqc_readiness_check.sh"
    push_file_to_root "${readiness_script}" "${c26}" "01_pqc_readiness_check.sh"

    # 1.1 驗證 24.04 為 OpenSSL 3.0.x 且無原生 ML-KEM/ML-DSA
    local ossl24
    ossl24="$(lxc exec "${c24}" -- openssl version </dev/null 2>&1 || true)"
    if printf '%s' "${ossl24}" | grep -q 'OpenSSL 3\.0\.'; then
        record_pass "01" "pqc-lab-2404 OpenSSL 基線版本" "${ossl24}"
    else
        record_fail "01" "pqc-lab-2404 OpenSSL 基線版本" "取得：${ossl24}"
    fi

    # 1.2 驗證 26.04 OpenSSL 3.5.x 原生支援 ML-KEM 與 ML-DSA
    local ossl26 kem26 dsa26 kex26
    ossl26="$(lxc exec "${c26}" -- openssl version </dev/null 2>&1 || true)"
    kem26="$(lxc exec "${c26}" -- openssl list -kem-algorithms </dev/null 2>&1 || true)"
    dsa26="$(lxc exec "${c26}" -- openssl list -signature-algorithms </dev/null 2>&1 || true)"
    kex26="$(lxc exec "${c26}" -- ssh -Q kex </dev/null 2>&1 || true)"

    if printf '%s' "${ossl26}" | grep -qE 'OpenSSL 3\.([5-9]|[1-9][0-9])\.'; then
        record_pass "01" "pqc-lab-2604 OpenSSL 3.5+ 版本" "${ossl26}"
    else
        record_fail "01" "pqc-lab-2604 OpenSSL 3.5+ 版本" "取得：${ossl26}"
    fi

    if printf '%s' "${kem26}" | grep -qi 'ML-KEM' && printf '%s' "${kem26}" | grep -qi 'X25519MLKEM768'; then
        record_pass "01" "pqc-lab-2604 原生 ML-KEM / X25519MLKEM768"
    else
        record_fail "01" "pqc-lab-2604 原生 ML-KEM / X25519MLKEM768"
    fi

    if printf '%s' "${dsa26}" | grep -qi 'ML-DSA-65' && printf '%s' "${dsa26}" | grep -qi 'ML-DSA-87'; then
        record_pass "01" "pqc-lab-2604 原生 ML-DSA-65 / ML-DSA-87"
    else
        record_fail "01" "pqc-lab-2604 原生 ML-DSA-65 / ML-DSA-87"
    fi

    if printf '%s' "${kex26}" | grep -qi 'mlkem768x25519-sha256'; then
        record_pass "01" "pqc-lab-2604 OpenSSH mlkem768x25519-sha256"
    else
        record_fail "01" "pqc-lab-2604 OpenSSH mlkem768x25519-sha256"
    fi

    # 1.3 執行 01_pqc_readiness_check.sh 並檢查摘要
    local out24 out26
    out24="$(lxc exec "${c24}" -- bash /root/01_pqc_readiness_check.sh </dev/null 2>&1 || true)"
    out26="$(lxc exec "${c26}" -- bash /root/01_pqc_readiness_check.sh </dev/null 2>&1 || true)"

    if printf '%s\n' "${out24}" | grep -q 'WARN:' && printf '%s\n' "${out26}" | grep -q 'WARN: 0'; then
        record_pass "01" "01_pqc_readiness_check.sh 雙代對比執行" "26.04 WARN=0"
    else
        record_fail "01" "01_pqc_readiness_check.sh 雙代對比執行"
    fi

    DEMO_GUIDES_DEPLOYED+=("01")
    if [ "${MODE}" = "verify" ] && [ "${GUIDE}" = "all" ]; then
        cleanup_pqc_lab_containers
    fi
}

# ------------------------------------------------------------------------------
# Guide 02：CBOM 密碼學材料清單盤點（nmap / testssl.sh / 02_cbom_scan.py）
# ------------------------------------------------------------------------------
run_guide_02() {
    log_step "Guide 02：CBOM 密碼學資產盤點與 TLS 端點掃描"
    local c26="pqc-lab-2604"

    launch_container "26.04" "${c26}"
    apt_install_in_container "${c26}" "testssl.sh nmap"

    local cbom_script
    cbom_script="$(resolve_repo_script "02_cbom_scan.py")"
    push_file_to_root "${cbom_script}" "${c26}" "02_cbom_scan.py"

    # 驗證套件安裝狀態（使用 awk '$3 == "ii"' 過濾殘留 rc 套件）
    local installed_tools
    installed_tools="$(lxc exec "${c26}" -- bash -c 'dpkg-query -W -f="${Package}\t${Version}\t${db:Status-Abbrev}\n" testssl.sh nmap 2>/dev/null | awk "\$3 == \"ii\" {print \$1}"' </dev/null || true)"
    if printf '%s\n' "${installed_tools}" | grep -qx 'nmap' && printf '%s\n' "${installed_tools}" | grep -qx 'testssl.sh'; then
        record_pass "02" "安裝 Universe 工具 nmap 與 testssl.sh"
    else
        record_fail "02" "安裝 Universe 工具 nmap 與 testssl.sh"
    fi

    # 啟動臨時本機 TLS 端點（127.0.0.1:8443）供掃描
    lxc exec "${c26}" -- bash -c '
      set -e
      openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout /root/cbom-test.key -out /root/cbom-test.crt -days 7 \
        -subj "/CN=cbom-lab.local" 2>/dev/null
      nohup openssl s_server -accept 127.0.0.1:8443 \
        -cert /root/cbom-test.crt -key /root/cbom-test.key -www >/tmp/s_server.log 2>&1 &
      sleep 1
      ss -tlnp | grep -q ":8443"
    ' </dev/null

    # 先清理舊報告再執行 02_cbom_scan.py（避免 /tmp sticky bit 問題）
    lxc exec "${c26}" -- rm -f /tmp/cbom_report.json </dev/null
    local cbom_out
    cbom_out="$(lxc exec "${c26}" -- python3 /root/02_cbom_scan.py --scan-local-tls 8443 -o /tmp/cbom_report.json </dev/null 2>&1 || true)"

    # 用 pkill -x 安全停止臨時 openssl s_server
    lxc exec "${c26}" -- pkill -x openssl </dev/null >/dev/null 2>&1 || true

    # 驗證 JSON CBOM 報告欄位
    local json_check
    json_check="$(lxc exec "${c26}" -- python3 -c '
import json, sys
with open("/tmp/cbom_report.json", "r", encoding="utf-8") as f:
    d = json.load(f)
assert d["metadata"]["schema"] == "ubuntu-pqc-cbom/v1"
assert d["system_baseline"]["pqc_support"]["ml_kem"] is True
assert d["system_baseline"]["pqc_support"]["x25519_mlkem768"] is True
assert d["packages"]["count"] > 0
assert len(d["binaries_and_runtimes"]) > 0
assert "ssh_host_keys" in d["certificates"]
probe = d["network_endpoints"]["tls_probe"]
assert probe["testssl_installed"] is True
assert probe["nmap_installed"] is True
assert 8443 in probe["scanned_ports"]
assert len(probe["results"]) == 1
r0 = probe["results"][0]
assert r0["nmap"]["executed"] is True
assert r0["testssl"]["executed"] is True
assert "recommendations" in d["summary"]
print("CBOM_JSON_VALID")
' </dev/null 2>&1 || true)"

    if printf '%s' "${json_check}" | grep -q 'CBOM_JSON_VALID'; then
        record_pass "02" "02_cbom_scan.py 產出與 JSON 欄位驗證" "/tmp/cbom_report.json"
    else
        record_fail "02" "02_cbom_scan.py 產出與 JSON 欄位驗證" "${json_check}"
    fi

    DEMO_GUIDES_DEPLOYED+=("02")
    if [ "${MODE}" = "verify" ] && [ "${GUIDE}" = "all" ]; then
        cleanup_pqc_lab_containers
    fi
}

# ------------------------------------------------------------------------------
# Guide 03：Ubuntu 26.04 原生 ML-DSA-65 / OpenSSH KEX / Nginx X25519MLKEM768
# ------------------------------------------------------------------------------
run_guide_03() {
    log_step "Guide 03：Ubuntu 26.04 原生 ML-DSA-65、OpenSSH KEX 與 Nginx TLS 1.3"
    local srv="pqc-lab-srv-2604"
    local cli="pqc-lab-cli-2604"

    launch_container "26.04" "${srv}"
    launch_container "26.04" "${cli}"

    local srv_ip
    srv_ip="$(get_container_ipv4 "${srv}")"
    if [ -z "${srv_ip}" ]; then
        record_fail "03" "取得 pqc-lab-srv-2604 IPv4"
        return 1
    fi

    # 3.1 原生 ML-DSA-65 金鑰、簽章、正向驗章與負向竄改測試
    local mldsa_res
    mldsa_res="$(lxc exec "${srv}" -- bash -c '
      set -e
      mkdir -p /root/mldsa-lab
      cd /root/mldsa-lab
      openssl genpkey -algorithm ML-DSA-65 -out mldsa65_priv.pem
      openssl pkey -in mldsa65_priv.pem -pubout -out mldsa65_pub.pem
      printf "Ubuntu 26.04 LTS Native PQC ML-DSA Test Payload\n" > message.txt
      openssl pkeyutl -sign -inkey mldsa65_priv.pem -in message.txt -out message_65.sig
      verify_ok=$(openssl pkeyutl -verify -pubin -inkey mldsa65_pub.pem -sigfile message_65.sig -in message.txt 2>&1 || true)
      printf "Ubuntu 26.04 LTS Native PQC ML-DSA Test PayloAd\n" > message_tampered.txt
      if openssl pkeyutl -verify -pubin -inkey mldsa65_pub.pem -sigfile message_65.sig -in message_tampered.txt >/dev/null 2>&1; then
        echo "TAMPER_SHOULD_FAIL"
        exit 1
      fi
      echo "$verify_ok"
    ' </dev/null 2>&1 || true)"

    if printf '%s' "${mldsa_res}" | grep -q 'Signature Verified Successfully'; then
        record_pass "03" "原生 ML-DSA-65 簽章與正負向驗章"
    else
        record_fail "03" "原生 ML-DSA-65 簽章與正負向驗章" "${mldsa_res}"
    fi

    # 3.2 OpenSSH mlkem768x25519-sha256 跨容器端到端交涉
    local sshd_kex ssh_neg
    sshd_kex="$(lxc exec "${srv}" -- sshd -T </dev/null 2>/dev/null | grep -i '^kexalgorithms' || true)"
    lxc exec "${cli}" -- su - ubuntu -c '
      mkdir -p ~/.ssh && chmod 700 ~/.ssh
      rm -f ~/.ssh/id_pqc_test ~/.ssh/id_pqc_test.pub
      ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_pqc_test -C "pqc-lab-cli" >/dev/null
    ' </dev/null
    local pubkey
    pubkey="$(lxc exec "${cli}" -- cat /home/ubuntu/.ssh/id_pqc_test.pub </dev/null)"
    lxc exec "${srv}" -- bash -c "
      mkdir -p /home/ubuntu/.ssh
      printf '%s\n' '${pubkey}' > /home/ubuntu/.ssh/authorized_keys
      chmod 700 /home/ubuntu/.ssh
      chmod 600 /home/ubuntu/.ssh/authorized_keys
      chown -R ubuntu:ubuntu /home/ubuntu/.ssh
      systemctl is-active ssh >/dev/null || systemctl enable --now ssh
    " </dev/null

    ssh_neg="$(lxc exec "${cli}" -- su - ubuntu -c "
      ssh -vv -o BatchMode=yes -o StrictHostKeyChecking=accept-new -i ~/.ssh/id_pqc_test ubuntu@${srv_ip} 'hostname' 2>&1
    " </dev/null || true)"

    if printf '%s\n' "${sshd_kex}" | grep -qi 'mlkem768x25519-sha256' && \
       printf '%s\n' "${ssh_neg}" | grep -q 'kex: algorithm: mlkem768x25519-sha256'; then
        record_pass "03" "OpenSSH mlkem768x25519-sha256 跨容器交涉"
    else
        record_fail "03" "OpenSSH mlkem768x25519-sha256 跨容器交涉"
    fi

    # 3.3 Nginx TLS 1.3 X25519MLKEM768 & SecP384r1MLKEM1024
    apt_install_in_container "${srv}" "nginx"
    apt_install_in_container "${cli}" "curl"
    lxc exec "${srv}" -- bash -c "
      set -e
      mkdir -p /etc/nginx/ssl
      openssl req -x509 -nodes -days 365 \
        -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout /etc/nginx/ssl/pqc-srv.key \
        -out /etc/nginx/ssl/pqc-srv.crt \
        -subj '/CN=pqc-lab-srv-2604' \
        -addext 'subjectAltName=DNS:pqc-lab-srv-2604,IP:${srv_ip}' 2>/dev/null
      chmod 600 /etc/nginx/ssl/pqc-srv.key
      cat > /etc/nginx/sites-available/pqc-tls.conf << 'EOF'
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name pqc-lab-srv-2604 _;

    ssl_certificate     /etc/nginx/ssl/pqc-srv.crt;
    ssl_certificate_key /etc/nginx/ssl/pqc-srv.key;

    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;

    location / {
        default_type text/plain;
        return 200 \"Ubuntu 26.04 Nginx PQC TLS 1.3 OK\n\";
    }
}
EOF
      rm -f /etc/nginx/sites-enabled/default
      ln -sf /etc/nginx/sites-available/pqc-tls.conf /etc/nginx/sites-enabled/pqc-tls.conf
      nginx -t >/dev/null 2>&1
      systemctl restart nginx
    " </dev/null

    local tls_l3 tls_l5 curl_body
    tls_l3="$(lxc exec "${cli}" -- openssl s_client -connect "${srv_ip}:443" -tls1_3 -groups X25519MLKEM768 </dev/null 2>&1 || true)"
    tls_l5="$(lxc exec "${cli}" -- openssl s_client -connect "${srv_ip}:443" -tls1_3 -groups SecP384r1MLKEM1024 </dev/null 2>&1 || true)"
    curl_body="$(lxc exec "${cli}" -- curl -sk --tlsv1.3 "https://${srv_ip}/" </dev/null 2>&1 || true)"

    if printf '%s\n' "${tls_l3}" | grep -q 'Negotiated TLS1.3 group: X25519MLKEM768' && \
       printf '%s\n' "${curl_body}" | grep -q 'Ubuntu 26.04 Nginx PQC TLS 1.3 OK'; then
        record_pass "03" "Nginx TLS 1.3 X25519MLKEM768 握手"
    else
        record_fail "03" "Nginx TLS 1.3 X25519MLKEM768 握手"
    fi

    if printf '%s\n' "${tls_l5}" | grep -q 'Negotiated TLS1.3 group: SecP384r1MLKEM1024'; then
        record_pass "03" "Nginx TLS 1.3 SecP384r1MLKEM1024 (CNSA 2.0) 握手"
    else
        record_fail "03" "Nginx TLS 1.3 SecP384r1MLKEM1024 (CNSA 2.0) 握手"
    fi

    DEMO_GUIDES_DEPLOYED+=("03")
    if [ "${MODE}" = "verify" ] && [ "${GUIDE}" = "all" ]; then
        cleanup_pqc_lab_containers
    fi
}

# ------------------------------------------------------------------------------
# Guide 04：openssl s_time 混合 PQC vs 古典 ECDHE 基準與 Python/Go 就緒檢查
# ------------------------------------------------------------------------------
run_guide_04() {
    log_step "Guide 04：TLS 握手基準測試 (s_time) 與 Python / Go 系統就緒驗證"
    local c26="pqc-lab-2604"

    launch_container "26.04" "${c26}"
    apt_install_in_container "${c26}" "nginx golang-go"

    # 配置本機 Nginx TLS 1.3 端點供基準與語言堆疊實測
    lxc exec "${c26}" -- bash -c '
      set -e
      mkdir -p /etc/nginx/ssl
      openssl req -x509 -nodes -days 30 \
        -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout /etc/nginx/ssl/bench.key -out /etc/nginx/ssl/bench.crt \
        -subj "/CN=pqc-lab-2604" -addext "subjectAltName=DNS:pqc-lab-2604,IP:127.0.0.1" 2>/dev/null
      cat > /etc/nginx/sites-available/pqc-bench.conf << "EOF"
server {
    listen 443 ssl;
    server_name pqc-lab-2604 _;
    ssl_certificate     /etc/nginx/ssl/bench.crt;
    ssl_certificate_key /etc/nginx/ssl/bench.key;
    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;
    location / {
        add_header X-TLS-Group $ssl_curve always;
        default_type text/plain;
        return 200 "BENCH OK ($ssl_curve)\n";
    }
}
EOF
      rm -f /etc/nginx/sites-enabled/default
      ln -sf /etc/nginx/sites-available/pqc-bench.conf /etc/nginx/sites-enabled/pqc-bench.conf
      nginx -t >/dev/null 2>&1
      systemctl restart nginx
    ' </dev/null

    # 4.1 openssl s_time -new (X25519 vs X25519MLKEM768)
    local stime_out
    stime_out="$(lxc exec "${c26}" -- bash -c '
      set -e
      for pair in "x25519:X25519" "mlkem768:X25519MLKEM768"; do
        key="${pair%%:*}"
        grp="${pair##*:}"
        cat > "/root/ossl_${key}.cnf" << EOF
openssl_conf = default_conf
[ default_conf ]
ssl_conf = ssl_sect
[ ssl_sect ]
system_default = system_default_sect
[ system_default_sect ]
MinProtocol = TLSv1.3
MaxProtocol = TLSv1.3
Groups = ${grp}
EOF
      done
      echo "=== X25519 ==="
      OPENSSL_CONF=/root/ossl_x25519.cnf openssl s_time -connect 127.0.0.1:443 -new -tls1_3 -time 2 2>&1 | grep -E "connections in|connections/user sec"
      echo "=== X25519MLKEM768 ==="
      OPENSSL_CONF=/root/ossl_mlkem768.cnf openssl s_time -connect 127.0.0.1:443 -new -tls1_3 -time 2 2>&1 | grep -E "connections in|connections/user sec"
    ' </dev/null 2>&1 || true)"

    if printf '%s\n' "${stime_out}" | grep -q 'X25519MLKEM768' && \
       [ "$(printf '%s\n' "${stime_out}" | grep -c 'connections/user sec')" -ge 2 ]; then
        record_pass "04" "openssl s_time -new (X25519 vs X25519MLKEM768)"
    else
        record_fail "04" "openssl s_time -new (X25519 vs X25519MLKEM768)" "${stime_out}"
    fi

    # 4.2 Python 3 動態連結系統 libssl.so.3 並預設協商 X25519MLKEM768
    local py_out
    py_out="$(lxc exec "${c26}" -- python3 -c '
import _ssl, ssl, subprocess, urllib.request
ldd_out = subprocess.check_output(["ldd", _ssl.__file__], text=True)
assert "libssl.so.3" in ldd_out, "missing libssl.so.3"
ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
with urllib.request.urlopen("https://127.0.0.1/", context=ctx, timeout=5) as r:
    grp = r.headers.get("X-TLS-Group")
    print("PY_GROUP=" + str(grp))
    assert grp == "X25519MLKEM768", f"unexpected group {grp}"
' </dev/null 2>&1 || true)"

    if printf '%s\n' "${py_out}" | grep -q 'PY_GROUP=X25519MLKEM768'; then
        record_pass "04" "Python 3 系統 libssl.so.3 自動協商 X25519MLKEM768"
    else
        record_fail "04" "Python 3 系統 libssl.so.3 自動協商 X25519MLKEM768" "${py_out}"
    fi

    # 4.3 Go 獨立 crypto/tls（不連 libssl.so.3，原生 Go 1.24+ vs GODEBUG=tlsmlkem=0）
    local go_out
    go_out="$(lxc exec "${c26}" -- bash -c '
      set -e
      cat > /root/pqc_probe.go << "EOF"
package main
import (
	"crypto/tls"
	"fmt"
	"net/http"
	"os"
	"runtime"
)
func main() {
	c := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}}}
	r, err := c.Get(os.Args[1])
	if err != nil { fmt.Println("ERR:", err); os.Exit(1) }
	defer r.Body.Close()
	fmt.Printf("GO_VER=%s CURVE=%v HEADER=%s\n", runtime.Version(), r.TLS.CurveID, r.Header.Get("X-TLS-Group"))
}
EOF
      go build -o /root/pqc_probe /root/pqc_probe.go
      if ldd /root/pqc_probe 2>&1 | grep -q "libssl"; then
        echo "GO_UNEXPECTED_LIBSSL"
        exit 1
      fi
      echo "DEF: $(/root/pqc_probe https://127.0.0.1/)"
      echo "OLD: $(GODEBUG=tlsmlkem=0 /root/pqc_probe https://127.0.0.1/)"
    ' </dev/null 2>&1 || true)"

    if printf '%s\n' "${go_out}" | grep -q 'DEF:.*X25519MLKEM768' && \
       printf '%s\n' "${go_out}" | grep -q 'OLD:.*HEADER=X25519'; then
        record_pass "04" "Go 獨立 crypto/tls 就緒與 GODEBUG=tlsmlkem=0 對照"
    else
        record_fail "04" "Go 獨立 crypto/tls 就緒與 GODEBUG=tlsmlkem=0 對照" "${go_out}"
    fi

    DEMO_GUIDES_DEPLOYED+=("04")
    if [ "${MODE}" = "verify" ] && [ "${GUIDE}" = "all" ]; then
        cleanup_pqc_lab_containers
    fi
}

# ------------------------------------------------------------------------------
# Guide 05：26.04 Nginx 邊界反代卸載 → 24.04 零改碼後端
# ------------------------------------------------------------------------------
run_guide_05() {
    log_step "Guide 05：26.04 Nginx 邊界反代卸載 → 24.04 零改碼後端"
    local app24="pqc-lab-app-2404"
    local proxy26="pqc-lab-proxy-2604"

    launch_container "24.04" "${app24}"
    launch_container "26.04" "${proxy26}"

    local app_ip proxy_ip
    app_ip="$(get_container_ipv4 "${app24}")"
    proxy_ip="$(get_container_ipv4 "${proxy26}")"

    # 5.1 在 24.04 啟動零改碼 HTTP :8080 舊後端服務
    lxc exec "${app24}" -- bash -c '
      set -e
      cat > /root/legacy_app.py << "EOF"
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        proto = self.headers.get("X-TLS-Protocol", "none")
        grp = self.headers.get("X-TLS-Group", "none")
        body = f"Backend: pqc-lab-app-2404\nProxied-TLS-Protocol: {proto}\nProxied-TLS-Group: {grp}\n".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args): pass
ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
EOF
      nohup python3 /root/legacy_app.py >/var/log/legacy_app.log 2>&1 &
      sleep 1
      ss -tlnp | grep -q ":8080"
    ' </dev/null

    # 5.2 在 26.04 部署 Nginx PQC 反向代理
    apt_install_in_container "${proxy26}" "nginx curl"
    lxc exec "${proxy26}" -- bash -c "
      set -e
      mkdir -p /etc/nginx/ssl
      openssl req -x509 -nodes -days 365 \
        -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout /etc/nginx/ssl/pqc-proxy.key -out /etc/nginx/ssl/pqc-proxy.crt \
        -subj '/CN=pqc-lab-proxy-2604' -addext 'subjectAltName=DNS:pqc-lab-proxy-2604,IP:${proxy_ip}' 2>/dev/null
      cat > /etc/nginx/sites-available/pqc-proxy.conf << 'EOF'
server {
    listen 443 ssl;
    server_name pqc-lab-proxy-2604 _;
    ssl_certificate     /etc/nginx/ssl/pqc-proxy.crt;
    ssl_certificate_key /etc/nginx/ssl/pqc-proxy.key;
    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;
    location / {
        proxy_pass http://${app_ip}:8080;
        proxy_set_header Host \$host;
        proxy_set_header X-TLS-Protocol \$ssl_protocol;
        proxy_set_header X-TLS-Group \$ssl_curve;
        add_header X-TLS-Protocol \$ssl_protocol always;
        add_header X-TLS-Group \$ssl_curve always;
    }
}
EOF
      rm -f /etc/nginx/sites-enabled/default
      ln -sf /etc/nginx/sites-available/pqc-proxy.conf /etc/nginx/sites-enabled/pqc-proxy.conf
      nginx -t >/dev/null 2>&1
      systemctl restart nginx
    " </dev/null

    # 5.3 驗證透過 26.04 邊界代理對 24.04 後端取得 X25519MLKEM768 保護
    local curl_res sclient_res
    curl_res="$(lxc exec "${proxy26}" -- curl -sk --tlsv1.3 "https://${proxy_ip}/" </dev/null 2>&1 || true)"
    sclient_res="$(lxc exec "${proxy26}" -- openssl s_client -connect "${proxy_ip}:443" -tls1_3 -groups X25519MLKEM768 </dev/null 2>&1 || true)"

    if printf '%s\n' "${curl_res}" | grep -q 'Backend: pqc-lab-app-2404' && \
       printf '%s\n' "${curl_res}" | grep -q 'Proxied-TLS-Group: X25519MLKEM768' && \
       printf '%s\n' "${sclient_res}" | grep -q 'Negotiated TLS1.3 group: X25519MLKEM768'; then
        record_pass "05" "26.04 Nginx 邊界反代卸載至 24.04 零改碼後端 (X25519MLKEM768)"
    else
        record_fail "05" "26.04 Nginx 邊界反代卸載至 24.04 零改碼後端" "${curl_res}"
    fi

    DEMO_GUIDES_DEPLOYED+=("05")
    if [ "${MODE}" = "verify" ] && [ "${GUIDE}" = "all" ]; then
        cleanup_pqc_lab_containers
    fi
}

# ------------------------------------------------------------------------------
# Guide 06：SoftHSM2 + pkcs11-provider (no-deinit) + URI-in-PEM + Nginx PQC
# ------------------------------------------------------------------------------
run_guide_06() {
    log_step "Guide 06：PKCS#11 SoftHSM2 + no-deinit + URI-in-PEM + Nginx X25519MLKEM768"
    local hsm="pqc-lab-hsm-2604"

    launch_container "26.04" "${hsm}"
    apt_install_in_container "${hsm}" "nginx openssl curl p11-kit softhsm2 pkcs11-provider opensc"

    local hsm_ip
    hsm_ip="$(get_container_ipv4 "${hsm}")"

    local setup_res
    setup_res="$(lxc exec "${hsm}" -- bash -c "
      set -e
      mkdir -p /etc/nginx/ssl
      printf '123456' > /etc/nginx/ssl/pin.txt

      softhsm2-util --init-token --free --label 'pqc-nginx-token' --so-pin 654321 --pin 123456 >/dev/null
      pkcs11-tool --module /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so \
        --token-label 'pqc-nginx-token' --login --pin 123456 \
        --keypairgen --key-type EC:prime256v1 --id 01 --label 'pqc-nginx-ecdsa' >/dev/null

      # 確認私鑰不可被強行讀出
      if pkcs11-tool --module /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so \
        --token-label 'pqc-nginx-token' --login --pin 123456 \
        --read-object --type privkey --label 'pqc-nginx-ecdsa' >/dev/null 2>&1; then
        echo 'PRIVKEY_LEAKED'
        exit 1
      fi

      usermod -aG softhsm www-data
      chgrp -R softhsm /var/lib/softhsm/tokens
      chmod -R 2770 /var/lib/softhsm/tokens
      chown root:www-data /etc/nginx/ssl/pin.txt
      chmod 0640 /etc/nginx/ssl/pin.txt

      cat > /etc/ssl/openssl-pkcs11.cnf << 'EOF'
openssl_conf = openssl_init
config_diagnostics = 1

[openssl_init]
providers = provider_sect

[provider_sect]
default = default_sect
pkcs11 = pkcs11_sect

[default_sect]
activate = 1

[pkcs11_sect]
module = /usr/lib/x86_64-linux-gnu/ossl-modules/pkcs11.so
pkcs11-module-path = /usr/lib/x86_64-linux-gnu/p11-kit-proxy.so
pkcs11-module-token-pin = file:/etc/nginx/ssl/pin.txt
pkcs11-module-encode-provider-uri-to-pem = true
pkcs11-module-quirks = no-deinit
activate = 1
EOF
      chmod 0644 /etc/ssl/openssl-pkcs11.cnf

      # 產出 URI-in-PEM（no-deinit 確保 exit code 0 無 Segfault 139）
      OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf openssl pkey \
        -in 'pkcs11:token=pqc-nginx-token;object=pqc-nginx-ecdsa;type=private' \
        -out /etc/nginx/ssl/pqc-hsm-key.pem
      chown root:www-data /etc/nginx/ssl/pqc-hsm-key.pem
      chmod 0640 /etc/nginx/ssl/pqc-hsm-key.pem

      # 驗證無 pkcs11-provider 無法解析 URI-in-PEM
      if openssl pkey -in /etc/nginx/ssl/pqc-hsm-key.pem -noout >/dev/null 2>&1; then
        echo 'URI_PEM_SHOULD_NOT_PARSE_WITHOUT_PROVIDER'
        exit 1
      fi

      # 使用 Token 內私鑰自簽伺服器憑證
      OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf openssl req -new -x509 -days 30 \
        -key /etc/nginx/ssl/pqc-hsm-key.pem \
        -out /etc/nginx/ssl/pqc-hsm-cert.pem \
        -subj '/CN=pqc-lab-hsm-2604' \
        -addext 'subjectAltName=DNS:pqc-lab-hsm-2604,IP:${hsm_ip},IP:127.0.0.1'

      cat > /etc/nginx/sites-available/pqc-hsm << 'EOF'
server {
    listen 443 ssl;
    server_name pqc-lab-hsm-2604 _;
    ssl_certificate     /etc/nginx/ssl/pqc-hsm-cert.pem;
    ssl_certificate_key /etc/nginx/ssl/pqc-hsm-key.pem;
    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;
    location / {
        default_type text/plain;
        return 200 \"Ubuntu 26.04 Nginx + PKCS#11 HSM + X25519MLKEM768 OK\n\";
    }
}
EOF
      rm -f /etc/nginx/sites-enabled/default
      ln -sf /etc/nginx/sites-available/pqc-hsm /etc/nginx/sites-enabled/pqc-hsm

      mkdir -p /etc/systemd/system/nginx.service.d
      cat > /etc/systemd/system/nginx.service.d/pkcs11.conf << 'EOF'
[Service]
Environment=\"OPENSSL_CONF=/etc/ssl/openssl-pkcs11.cnf\"
Environment=\"SOFTHSM2_CONF=/etc/softhsm/softhsm2.conf\"
EOF
      systemctl daemon-reload
      systemctl restart nginx
      systemctl is-active nginx
    " </dev/null 2>&1 || true)"

    if printf '%s\n' "${setup_res}" | grep -qx 'active'; then
        record_pass "06" "SoftHSM2 + no-deinit + URI-in-PEM + systemd Drop-in 啟動 Nginx"
    else
        record_fail "06" "SoftHSM2 + no-deinit + URI-in-PEM + systemd Drop-in 啟動 Nginx" "${setup_res}"
        return 1
    fi

    # 驗證 URI-in-PEM 內容與 TLS 1.3 X25519MLKEM768 握手
    local uri_hdr tls_out curl_out
    uri_hdr="$(lxc exec "${hsm}" -- head -n 1 /etc/nginx/ssl/pqc-hsm-key.pem </dev/null 2>&1 || true)"
    curl_out="$(lxc exec "${hsm}" -- curl -ks "https://${hsm_ip}/" </dev/null 2>&1 || true)"
    tls_out="$(lxc exec "${hsm}" -- openssl s_client -connect "${hsm_ip}:443" -tls1_3 -groups X25519MLKEM768 </dev/null 2>&1 || true)"

    if printf '%s' "${uri_hdr}" | grep -q 'BEGIN PKCS#11 PROVIDER URI' && \
       printf '%s' "${curl_out}" | grep -q 'PKCS#11 HSM + X25519MLKEM768 OK' && \
       printf '%s\n' "${tls_out}" | grep -q 'Negotiated TLS1.3 group: X25519MLKEM768'; then
        record_pass "06" "URI-in-PEM 私鑰不落地與 X25519MLKEM768 握手"
    else
        record_fail "06" "URI-in-PEM 私鑰不落地與 X25519MLKEM768 握手"
    fi

    DEMO_GUIDES_DEPLOYED+=("06")
    if [ "${MODE}" = "verify" ] && [ "${GUIDE}" = "all" ]; then
        cleanup_pqc_lab_containers
    fi
}

# ------------------------------------------------------------------------------
# Guide 07：OpenBao Snap (2/stable) PKI ACME + Certbot 自動領證與續約 + PQC TLS
# ------------------------------------------------------------------------------
run_guide_07() {
    log_step "Guide 07：OpenBao Snap PKI ACME + Certbot 自動核發與續約 (--no-random-sleep-on-renew)"
    local bao="pqc-lab-bao-2604"
    local web="pqc-lab-web-2604"

    launch_container "26.04" "${bao}"
    launch_container "26.04" "${web}"

    local bao_ip web_ip
    bao_ip="$(get_container_ipv4 "${bao}")"
    web_ip="$(get_container_ipv4 "${web}")"

    for c in "${bao}" "${web}"; do
        lxc exec "${c}" -- bash -c "
          sed -i '/bao\.pqc\.internal\|web1\.pqc\.internal/d' /etc/hosts
          printf '%s bao.pqc.internal\n%s web1.pqc.internal\n' '${bao_ip}' '${web_ip}' >> /etc/hosts
        " </dev/null
    done

    apt_install_in_container "${bao}" "jq curl openssl"
    apt_install_in_container "${web}" "nginx openssl curl certbot python3-certbot-nginx"

    # 安裝 openbao Snap（支援離線 .assert + .snap 或線上 2/stable）
    if [ -n "${OFFLINE_DIR}" ] && [ -d "${OFFLINE_DIR}/snaps" ]; then
        local assert_file snap_file
        assert_file="$(find "${OFFLINE_DIR}/snaps" -maxdepth 1 -type f -name "openbao*.assert" | head -n 1 || true)"
        snap_file="$(find "${OFFLINE_DIR}/snaps" -maxdepth 1 -type f -name "openbao*.snap" | head -n 1 || true)"
        if [ -n "${assert_file}" ] && [ -n "${snap_file}" ]; then
            log_info "從離線目錄安裝 openbao Snap..."
            push_file_to_root "${assert_file}" "${bao}" "openbao.assert"
            push_file_to_root "${snap_file}" "${bao}" "openbao.snap"
            lxc exec "${bao}" -- bash -c '
              set -e
              snap ack /root/openbao.assert
              snap install /root/openbao.snap
            ' </dev/null
        else
            record_fail "07" "離線目錄找不到 openbao*.assert / openbao*.snap"
            return 1
        fi
    else
        lxc exec "${bao}" -- snap install openbao --channel=2/stable </dev/null
    fi

    # 在 pqc-lab-bao-2604 部署 OpenBao HTTPS、Root CA、Intermediate CA 與 ACME + EAB
    # 注意 Strict Snap 規則：輸出重導向一律用 | cat >，不使用 @/tmp/...
    local bao_ready
    bao_ready="$(lxc exec "${bao}" -- bash -c "
      set -e
      mkdir -p /var/snap/openbao/common/data /var/snap/openbao/common/tls
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -nodes -days 30 \
        -keyout /var/snap/openbao/common/tls/bao.key \
        -out /var/snap/openbao/common/tls/bao.crt \
        -subj '/CN=bao.pqc.internal' \
        -addext 'subjectAltName=DNS:bao.pqc.internal,IP:${bao_ip},IP:127.0.0.1' 2>/dev/null
      chmod 0640 /var/snap/openbao/common/tls/bao.key

      cat > /var/snap/openbao/common/openbao.hcl << 'EOF'
ui           = true
cluster_addr = \"https://bao.pqc.internal:8201\"
api_addr     = \"https://bao.pqc.internal:8200\"

storage \"raft\" {
  path    = \"/var/snap/openbao/common/data\"
  node_id = \"bao-node-1\"
}

listener \"tcp\" {
  address       = \"0.0.0.0:8200\"
  tls_cert_file = \"/var/snap/openbao/common/tls/bao.crt\"
  tls_key_file  = \"/var/snap/openbao/common/tls/bao.key\"
}
EOF

      BAO_BIN=\$(command -v bao || command -v openbao.bao || echo /snap/bin/bao)
      if snap services openbao 2>/dev/null | grep -q '^openbao\.'; then
        ln -sf /var/snap/openbao/common/openbao.hcl /var/snap/openbao/common/openbao-config.hcl 2>/dev/null || true
        snap start --enable openbao || snap restart openbao
      else
        cat > /etc/systemd/system/openbao.service << EOF
[Unit]
Description=OpenBao Secrets & PKI Server (Snap)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=\${BAO_BIN} server -config=/var/snap/openbao/common/openbao.hcl
ExecReload=/bin/kill -HUP \\\$MAINPID
Restart=on-failure
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now openbao.service
      fi

      for i in \$(seq 1 15); do
        if ss -tlnp | grep -q ':8200'; then break; fi
        sleep 1
      done

      export BAO_ADDR='https://bao.pqc.internal:8200'
      export BAO_CACERT='/var/snap/openbao/common/tls/bao.crt'

      bao operator init -key-shares=1 -key-threshold=1 -format=json | cat > /root/bao-init.json
      chmod 0600 /root/bao-init.json
      UNSEAL_KEY=\$(jq -r '.unseal_keys_b64[0]' /root/bao-init.json)
      ROOT_TOKEN=\$(jq -r '.root_token' /root/bao-init.json)

      bao operator unseal \"\$UNSEAL_KEY\" >/dev/null
      bao login \"\$ROOT_TOKEN\" >/dev/null

      bao secrets enable pki >/dev/null
      bao secrets tune -max-lease-ttl=87600h pki >/dev/null
      bao write -field=certificate pki/root/generate/internal \
        common_name='Ubuntu PQC Lab Root CA' issuer_name='root-2026' \
        ttl=87600h key_type='ec' key_bits=256 | cat > /var/snap/openbao/common/tls/openbao-root-ca.crt
      bao write pki/config/urls \
        issuing_certificates='https://bao.pqc.internal:8200/v1/pki/ca' \
        crl_distribution_points='https://bao.pqc.internal:8200/v1/pki/crl' >/dev/null

      bao secrets enable -path=pki_int pki >/dev/null
      bao secrets tune -max-lease-ttl=43800h pki_int >/dev/null
      bao secrets tune \
        -allowed-response-headers=Last-Modified \
        -allowed-response-headers=Location \
        -allowed-response-headers=Replay-Nonce \
        -allowed-response-headers=Link \
        pki_int >/dev/null

      bao write -format=json pki_int/intermediate/generate/internal \
        common_name='Ubuntu PQC Lab Intermediate CA' issuer_name='pqc-int-2026' \
        key_type='ec' key_bits=256 | jq -r '.data.csr' > /tmp/pki_int.csr
      bao write -format=json pki/root/sign-intermediate \
        issuer_ref='root-2026' csr=\"\$(cat /tmp/pki_int.csr)\" \
        format=pem_bundle ttl='43800h' | jq -r '.data.certificate' > /tmp/pki_int.cert.pem
      bao write pki_int/intermediate/set-signed certificate=\"\$(cat /tmp/pki_int.cert.pem)\" >/dev/null

      bao write pki_int/config/cluster \
        path='https://bao.pqc.internal:8200/v1/pki_int' \
        aia_path='https://bao.pqc.internal:8200/v1/pki_int' >/dev/null
      bao write pki_int/config/urls \
        issuing_certificates='{{cluster_aia_path}}/issuer/{{issuer_id}}/der' \
        crl_distribution_points='{{cluster_aia_path}}/issuer/{{issuer_id}}/crl/der' \
        ocsp_servers='{{cluster_path}}/ocsp' enable_templating=true >/dev/null
      bao write pki_int/roles/web-acme \
        allowed_domains='pqc.internal' allow_subdomains=true allow_ip_sans=true \
        key_type='ec' key_bits=256 ttl='24h' max_ttl='720h' no_store=false >/dev/null

      bao write -format=json pki_int/issue/web-acme \
        common_name='bao.pqc.internal' alt_names='bao.pqc.internal' \
        ip_sans='${bao_ip},127.0.0.1' ttl='720h' | cat > /tmp/bao-tls.json
      jq -r '.data.certificate + \"\n\" + .data.issuing_ca' /tmp/bao-tls.json > /var/snap/openbao/common/tls/bao.crt
      jq -r '.data.private_key' /tmp/bao-tls.json > /var/snap/openbao/common/tls/bao.key
      chmod 0640 /var/snap/openbao/common/tls/bao.key

      systemctl reload snap.openbao.server.service 2>/dev/null || systemctl reload openbao.service
      sleep 1

      export BAO_CACERT='/var/snap/openbao/common/tls/openbao-root-ca.crt'
      bao write pki_int/config/acme \
        enabled=true eab_policy='new-account-required' \
        allowed_roles='web-acme' default_directory_policy='role:web-acme' >/dev/null
      bao write -format=json -f pki_int/roles/web-acme/acme/new-eab | cat > /root/web1-eab.json
      chmod 0600 /root/web1-eab.json

      curl --cacert /var/snap/openbao/common/tls/openbao-root-ca.crt -sSf \
        https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/directory | jq -r '.newNonce' >/dev/null
      echo 'BAO_ACME_READY'
    " </dev/null 2>&1 || true)"

    if printf '%s\n' "${bao_ready}" | grep -q 'BAO_ACME_READY'; then
        record_pass "07" "OpenBao Snap (2/stable) PKI 雙層 CA 與 ACME + EAB 就緒"
    else
        record_fail "07" "OpenBao Snap (2/stable) PKI 雙層 CA 與 ACME + EAB 就緒" "${bao_ready}"
        return 1
    fi

    # 傳遞 Root CA 與 EAB 至 pqc-lab-web-2604 並以 Certbot 首次領證
    ensure_stage_dir
    lxc file pull "${bao}/var/snap/openbao/common/tls/openbao-root-ca.crt" "${HOST_STAGE_DIR}/openbao-root-ca.crt" </dev/null
    lxc file push "${HOST_STAGE_DIR}/openbao-root-ca.crt" "${web}/usr/local/share/ca-certificates/openbao-root-ca.crt" </dev/null

    local eab_kid eab_key
    eab_kid="$(lxc exec "${bao}" -- jq -r '.data.id' /root/web1-eab.json </dev/null)"
    eab_key="$(lxc exec "${bao}" -- jq -r '.data.key' /root/web1-eab.json </dev/null)"

    lxc exec "${web}" -- bash -c "
      set -e
      update-ca-certificates >/dev/null
      cat > /etc/nginx/sites-available/web1.pqc.internal << 'EOF'
server {
    listen 80;
    server_name web1.pqc.internal;
    location / { return 200 \"Ubuntu 26.04 ACME HTTP-01 Ready\n\"; }
}
EOF
      rm -f /etc/nginx/sites-enabled/default
      ln -sf /etc/nginx/sites-available/web1.pqc.internal /etc/nginx/sites-enabled/web1.pqc.internal
      nginx -t >/dev/null 2>&1
      systemctl restart nginx

      REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt \
        certbot certonly --nginx \
          --non-interactive --agree-tos --email pqc-admin@pqc.internal \
          --server https://bao.pqc.internal:8200/v1/pki_int/roles/web-acme/acme/directory \
          --eab-kid '${eab_kid}' --eab-hmac-key '${eab_key}' \
          --key-type ecdsa --elliptic-curve secp256r1 \
          -d web1.pqc.internal >/dev/null
    " </dev/null

    local before_serial
    before_serial="$(lxc exec "${web}" -- openssl x509 -in /etc/letsencrypt/live/web1.pqc.internal/cert.pem -noout -serial </dev/null 2>&1 || true)"
    if printf '%s' "${before_serial}" | grep -q 'serial='; then
        record_pass "07" "Certbot HTTP-01 首次 ACME 領證" "${before_serial}"
    else
        record_fail "07" "Certbot HTTP-01 首次 ACME 領證"
        return 1
    fi

    # 套用 Nginx 443 TLS 1.3 + X25519MLKEM768 + deploy hook + systemd drop-in
    lxc exec "${web}" -- bash -c "
      set -e
      cat > /etc/nginx/sites-available/web1.pqc.internal << 'EOF'
server {
    listen 80;
    server_name web1.pqc.internal;
    location / { return 301 https://\$host\$request_uri; }
}
server {
    listen 443 ssl;
    server_name web1.pqc.internal;
    ssl_certificate     /etc/letsencrypt/live/web1.pqc.internal/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/web1.pqc.internal/privkey.pem;
    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:X25519:prime256v1;
    ssl_prefer_server_ciphers off;
    location / { return 200 \"Ubuntu 26.04 Combo A: OpenBao ACME + Nginx TLS 1.3 X25519MLKEM768 OK\n\"; }
}
EOF
      nginx -t >/dev/null 2>&1
      systemctl reload nginx

      cat > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh << 'EOF'
#!/bin/sh
set -eu
nginx -t
systemctl reload nginx
EOF
      chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh

      mkdir -p /etc/systemd/system/certbot.service.d
      cat > /etc/systemd/system/certbot.service.d/ca-bundle.conf << 'EOF'
[Service]
Environment=\"REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt\"
EOF
      systemctl daemon-reload
    " </dev/null

    # 實測強制續約 (--no-random-sleep-on-renew) 與熱重載後跨容器 TLS 1.3 X25519MLKEM768 驗證
    lxc exec "${web}" -- env REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt \
      certbot renew --force-renewal --no-random-sleep-on-renew </dev/null >/dev/null
    local after_serial
    after_serial="$(lxc exec "${web}" -- openssl x509 -in /etc/letsencrypt/live/web1.pqc.internal/cert.pem -noout -serial </dev/null 2>&1 || true)"

    local live_tls
    live_tls="$(lxc exec "${bao}" -- bash -c "
      openssl s_client -connect web1.pqc.internal:443 -servername web1.pqc.internal \
        -CAfile /var/snap/openbao/common/tls/openbao-root-ca.crt -verify_return_error \
        </dev/null 2>&1
    " </dev/null || true)"

    if [ -n "${after_serial}" ] && [ "${before_serial}" != "${after_serial}" ] && \
       printf '%s\n' "${live_tls}" | grep -q 'Negotiated TLS1.3 group: X25519MLKEM768'; then
        record_pass "07" "Certbot --no-random-sleep-on-renew 強制續約與熱重載 X25519MLKEM768" "${before_serial} -> ${after_serial}"
    else
        record_fail "07" "Certbot --no-random-sleep-on-renew 強制續約與熱重載 X25519MLKEM768"
    fi

    DEMO_GUIDES_DEPLOYED+=("07")
    if [ "${MODE}" = "verify" ] && [ "${GUIDE}" = "all" ]; then
        cleanup_pqc_lab_containers
    fi
}

# ------------------------------------------------------------------------------
# Guide 08：原生 ML-DSA-87 → ML-DSA-65 雙層 CA、CRL 膨脹量測與 rawin 驗簽
# ------------------------------------------------------------------------------
run_guide_08() {
    log_step "Guide 08：原生 ML-DSA-87 → ML-DSA-65 雙層 CA、CRL 膨脹量測與 rawin 驗簽"
    local pki="pqc-lab-pki-2604"

    launch_container "26.04" "${pki}"
    local pki_ip
    pki_ip="$(get_container_ipv4 "${pki}")"

    # 8.1 建立 ECDSA P-256 與 ML-DSA-87 -> ML-DSA-65 對稱雙層 CA（[ CA_default ] default_md = default，[ req ] 不設）
    local pki_res
    pki_res="$(lxc exec "${pki}" -- bash -c "
      set -e
      rm -rf /root/pqc-pki
      for fam in ecdsa mldsa; do
        for tier in root int; do
          BASE=\"/root/pqc-pki/\$fam/\$tier\"
          mkdir -p \"\$BASE\"/{certs,crl,newcerts,private}
          chmod 700 \"\$BASE/private\"
          : > \"\$BASE/index.txt\"
          echo 'unique_subject = no' > \"\$BASE/index.txt.attr\"
          echo '1000' > \"\$BASE/serial\"
          echo '1000' > \"\$BASE/crlnumber\"
          cat > \"\$BASE/ca.cnf\" << EOF
[ ca ]
default_ca = CA_default

[ CA_default ]
dir               = \$BASE
certs             = \\\$dir/certs
crl_dir           = \\\$dir/crl
new_certs_dir     = \\\$dir/newcerts
database          = \\\$dir/index.txt
serial            = \\\$dir/serial
crlnumber         = \\\$dir/crlnumber
crl               = \\\$dir/crl/ca.crl.pem
private_key       = \\\$dir/private/ca.key
certificate       = \\\$dir/certs/ca.crt
default_days      = 365
default_crl_days  = 30
default_md        = default
preserve          = no
policy            = policy_loose
crl_extensions    = crl_ext

[ policy_loose ]
countryName             = optional
stateOrProvinceName     = optional
localityName            = optional
organizationName        = optional
organizationalUnitName  = optional
commonName              = supplied
emailAddress            = optional

[ req ]
distinguished_name  = req_distinguished_name
string_mask         = utf8only
x509_extensions     = v3_ca

[ req_distinguished_name ]
commonName          = Common Name

[ v3_ca ]
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid:always,issuer
basicConstraints       = critical, CA:true
keyUsage               = critical, digitalSignature, cRLSign, keyCertSign

[ v3_intermediate_ca ]
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid:always,issuer
basicConstraints       = critical, CA:true, pathlen:0
keyUsage               = critical, digitalSignature, cRLSign, keyCertSign

[ server_cert ]
basicConstraints       = CA:FALSE
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid,issuer:always
keyUsage               = critical, digitalSignature
extendedKeyUsage       = serverAuth
subjectAltName         = @alt_names_pki

[ crl_ext ]
authorityKeyIdentifier = keyid:always

[ alt_names_pki ]
DNS.1 = pki.pqc.internal
IP.1  = ${pki_ip}
EOF
        done
      done

      # ECDSA P-256 雙層 CA
      ROOT=/root/pqc-pki/ecdsa/root
      INT=/root/pqc-pki/ecdsa/int
      openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out \"\$ROOT/private/ca.key\"
      openssl req -config \"\$ROOT/ca.cnf\" -key \"\$ROOT/private/ca.key\" -new -x509 -days 3650 \
        -extensions v3_ca -subj '/CN=Ubuntu PQC Lab ECDSA Root CA' -out \"\$ROOT/certs/ca.crt\"
      openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out \"\$INT/private/ca.key\"
      openssl req -config \"\$INT/ca.cnf\" -key \"\$INT/private/ca.key\" -new \
        -subj '/CN=Ubuntu PQC Lab ECDSA Issuing CA' -out \"\$INT/certs/int.csr\"
      openssl ca -batch -config \"\$ROOT/ca.cnf\" -extensions v3_intermediate_ca \
        -days 1825 -notext -in \"\$INT/certs/int.csr\" -out \"\$INT/certs/ca.crt\" 2>/dev/null
      cat \"\$INT/certs/ca.crt\" \"\$ROOT/certs/ca.crt\" > \"\$INT/certs/ca-chain.crt\"

      openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out \"\$INT/private/server.key\"
      openssl req -config \"\$INT/ca.cnf\" -key \"\$INT/private/server.key\" -new \
        -subj '/CN=pki.pqc.internal' -out \"\$INT/certs/server.csr\"
      openssl ca -batch -config \"\$INT/ca.cnf\" -extensions server_cert \
        -days 365 -notext -in \"\$INT/certs/server.csr\" -out \"\$INT/certs/server.crt\" 2>/dev/null

      openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out \"\$INT/private/revoked-test.key\"
      openssl req -config \"\$INT/ca.cnf\" -key \"\$INT/private/revoked-test.key\" -new \
        -subj '/CN=revoked-ecdsa.pqc.internal' -out \"\$INT/certs/revoked-test.csr\"
      openssl ca -batch -config \"\$INT/ca.cnf\" -extensions server_cert \
        -days 365 -notext -in \"\$INT/certs/revoked-test.csr\" -out \"\$INT/certs/revoked-test.crt\" 2>/dev/null

      # ML-DSA-87 Root -> ML-DSA-65 Issuing 雙層 CA
      ROOT=/root/pqc-pki/mldsa/root
      INT=/root/pqc-pki/mldsa/int
      openssl genpkey -algorithm ML-DSA-87 -out \"\$ROOT/private/ca.key\"
      openssl req -config \"\$ROOT/ca.cnf\" -key \"\$ROOT/private/ca.key\" -new -x509 -days 3650 \
        -extensions v3_ca -subj '/CN=Ubuntu PQC Lab ML-DSA-87 Root CA' -out \"\$ROOT/certs/ca.crt\"
      openssl genpkey -algorithm ML-DSA-65 -out \"\$INT/private/ca.key\"
      openssl req -config \"\$INT/ca.cnf\" -key \"\$INT/private/ca.key\" -new \
        -subj '/CN=Ubuntu PQC Lab ML-DSA-65 Issuing CA' -out \"\$INT/certs/int.csr\"
      openssl ca -batch -config \"\$ROOT/ca.cnf\" -extensions v3_intermediate_ca \
        -days 1825 -notext -in \"\$INT/certs/int.csr\" -out \"\$INT/certs/ca.crt\" 2>/dev/null
      cat \"\$INT/certs/ca.crt\" \"\$ROOT/certs/ca.crt\" > \"\$INT/certs/ca-chain.crt\"

      openssl genpkey -algorithm ML-DSA-65 -out \"\$INT/private/server.key\"
      openssl req -config \"\$INT/ca.cnf\" -key \"\$INT/private/server.key\" -new \
        -subj '/CN=pki.pqc.internal' -out \"\$INT/certs/server.csr\"
      openssl ca -batch -config \"\$INT/ca.cnf\" -extensions server_cert \
        -days 365 -notext -in \"\$INT/certs/server.csr\" -out \"\$INT/certs/server.crt\" 2>/dev/null

      openssl genpkey -algorithm ML-DSA-65 -out \"\$INT/private/revoked-test.key\"
      openssl req -config \"\$INT/ca.cnf\" -key \"\$INT/private/revoked-test.key\" -new \
        -subj '/CN=revoked-mldsa.pqc.internal' -out \"\$INT/certs/revoked-test.csr\"
      openssl ca -batch -config \"\$INT/ca.cnf\" -extensions server_cert \
        -days 365 -notext -in \"\$INT/certs/revoked-test.csr\" -out \"\$INT/certs/revoked-test.crt\" 2>/dev/null

      openssl verify -CAfile /root/pqc-pki/ecdsa/int/certs/ca-chain.crt /root/pqc-pki/ecdsa/int/certs/server.crt
      openssl verify -CAfile /root/pqc-pki/mldsa/int/certs/ca-chain.crt /root/pqc-pki/mldsa/int/certs/server.crt
    " </dev/null 2>&1 || true)"

    if [ "$(printf '%s\n' "${pki_res}" | grep -c ': OK$')" -eq 2 ]; then
        record_pass "08" "ML-DSA-87 → ML-DSA-65 雙層 CA 與 ECDSA 對照組建置及鏈驗證"
    else
        record_fail "08" "ML-DSA-87 → ML-DSA-65 雙層 CA 與 ECDSA 對照組建置及鏈驗證" "${pki_res}"
        return 1
    fi

    # 8.2 CRL 膨脹量測（1 筆 vs 1,000 筆）
    local crl_res
    crl_res="$(lxc exec "${pki}" -- bash -c '
      set -e
      for fam in ecdsa mldsa; do
        INT="/root/pqc-pki/$fam/int"
        openssl ca -config "$INT/ca.cnf" -revoke "$INT/certs/revoked-test.crt" 2>/dev/null
        cp "$INT/index.txt" "$INT/index.txt.1rev"
        openssl ca -config "$INT/ca.cnf" -gencrl -out "$INT/crl/crl_1.pem" 2>/dev/null
        openssl crl -in "$INT/crl/crl_1.pem" -outform DER -out "$INT/crl/crl_1.der"

        seq 10000 10998 | awk "{printf \"R\t271214000000Z\t261214000000Z,keyCompromise\t%08X\tunknown\t/CN=crl-bench-%04d.pqc.internal\n\", \$1, \$1}" >> "$INT/index.txt"
        openssl ca -config "$INT/ca.cnf" -gencrl -out "$INT/crl/crl_1000.pem" 2>/dev/null
        openssl crl -in "$INT/crl/crl_1000.pem" -outform DER -out "$INT/crl/crl_1000.der"
        cp "$INT/index.txt.1rev" "$INT/index.txt"
      done

      EC1=$(wc -c < /root/pqc-pki/ecdsa/int/crl/crl_1.der)
      ML1=$(wc -c < /root/pqc-pki/mldsa/int/crl/crl_1.der)
      EC1K=$(wc -c < /root/pqc-pki/ecdsa/int/crl/crl_1000.der)
      ML1K=$(wc -c < /root/pqc-pki/mldsa/int/crl/crl_1000.der)
      printf "EC1=%d ML1=%d EC1K=%d ML1K=%d\n" "$EC1" "$ML1" "$EC1K" "$ML1K"
      awk -v e1="$EC1" -v m1="$ML1" -v e1k="$EC1K" -v m1k="$ML1K" "BEGIN {
        if (m1 > e1 * 5 && m1k > e1k && m1k < e1k * 2) print \"CRL_BLOAT_VERIFIED\";
      }"
    ' </dev/null 2>&1 || true)"

    if printf '%s\n' "${crl_res}" | grep -q 'CRL_BLOAT_VERIFIED'; then
        local crl_metrics
        crl_metrics="$(printf '%s\n' "${crl_res}" | grep '^EC1=' | head -n 1)"
        record_pass "08" "CRL 膨脹量測 (1 筆 vs 1,000 筆)" "${crl_metrics}"
    else
        record_fail "08" "CRL 膨脹量測 (1 筆 vs 1,000 筆)" "${crl_res}"
    fi

    # 8.3 openssl pkeyutl -sign -rawin 驗簽與 dgst -sha256 負向測試
    local rawin_res
    rawin_res="$(lxc exec "${pki}" -- bash -c '
      set -e
      printf "Ubuntu 26.04 Combo B Payload Verification\n" > /root/combo_b_msg.txt
      KEY=/root/pqc-pki/mldsa/int/private/server.key
      if openssl dgst -sha256 -sign "$KEY" -out /root/dgst_fail.sig /root/combo_b_msg.txt >/dev/null 2>&1; then
        echo "DGST_SHOULD_FAIL"
        exit 1
      fi
      openssl pkeyutl -sign -rawin -inkey "$KEY" -in /root/combo_b_msg.txt -out /root/mldsa65.sig
      openssl pkey -in "$KEY" -pubout -out /root/mldsa65_pub.pem
      openssl pkeyutl -verify -rawin -pubin -inkey /root/mldsa65_pub.pem -sigfile /root/mldsa65.sig -in /root/combo_b_msg.txt
    ' </dev/null 2>&1 || true)"

    if printf '%s\n' "${rawin_res}" | grep -q 'Signature Verified Successfully'; then
        record_pass "08" "openssl pkeyutl -sign -rawin 驗簽與 dgst -sha256 負向測試"
    else
        record_fail "08" "openssl pkeyutl -sign -rawin 驗簽與 dgst -sha256 負向測試" "${rawin_res}"
    fi

    DEMO_GUIDES_DEPLOYED+=("08")
    if [ "${MODE}" = "verify" ] && [ "${GUIDE}" = "all" ]; then
        cleanup_pqc_lab_containers
    fi
}

# ------------------------------------------------------------------------------
# Demo 模式現場展示指令與觀察重點
# ------------------------------------------------------------------------------
print_demo_instructions() {
    printf "\n${C_BOLD}============================================================${C_RESET}\n"
    printf "${C_BOLD} 現場 Demo 環境已就緒（容器保留未刪除）${C_RESET}\n"
    printf "${C_BOLD}============================================================${C_RESET}\n"
    lxc list "${CONTAINER_PREFIX}" </dev/null || true
    printf "\n${C_BOLD}--- 現場展示指令與觀察重點 ---${C_RESET}\n"

    local g
    for g in "${DEMO_GUIDES_DEPLOYED[@]}"; do
        case "${g}" in
            01)
                cat <<'EOF'
[Guide 01] 24.04 vs 26.04 原生 PQC 差異展示：
  1. 比對 OpenSSL KEM/DSA 支援：
     lxc exec pqc-lab-2404 -- openssl list -kem-algorithms | grep -i ML-KEM || echo "24.04 無原生 ML-KEM"
     lxc exec pqc-lab-2604 -- openssl list -kem-algorithms | grep -i ML-KEM
  2. 觀察重點：26.04 原生具備 ML-KEM / ML-DSA 與 OpenSSH mlkem768x25519-sha256。
EOF
                ;;
            02)
                cat <<'EOF'
[Guide 02] CBOM 密碼學資產盤點報告展示：
  1. 檢視產出報告摘要：
     lxc exec pqc-lab-2604 -- python3 -c 'import json; d=json.load(open("/tmp/cbom_report.json")); print(json.dumps({"metadata": d["metadata"], "summary": d["summary"]}, ensure_ascii=False, indent=2))'
  2. 觀察重點：系統元件是否連結系統 libssl.so.3，以及 HVA 獨立加密堆疊判定。
EOF
                ;;
            03)
                local s_ip
                s_ip="$(get_container_ipv4 "pqc-lab-srv-2604")"
                cat <<EOF
[Guide 03] Ubuntu 26.04 原生 PQC (ML-DSA / OpenSSH / Nginx) 展示：
  1. 測試 OpenSSH mlkem768x25519-sha256 協商：
     lxc exec pqc-lab-cli-2604 -- su - ubuntu -c "ssh -vv -o BatchMode=yes -i ~/.ssh/id_pqc_test ubuntu@${s_ip} hostname 2>&1 | grep 'kex: algorithm:'"
  2. 測試 Nginx TLS 1.3 X25519MLKEM768 握手：
     lxc exec pqc-lab-cli-2604 -- openssl s_client -connect ${s_ip}:443 -tls1_3 -groups X25519MLKEM768 </dev/null 2>&1 | grep -E 'Protocol|Cipher|Negotiated TLS1.3 group'
  3. 觀察重點：確認顯示 kex: algorithm: mlkem768x25519-sha256 與 Negotiated TLS1.3 group: X25519MLKEM768。
EOF
                ;;
            04)
                cat <<'EOF'
[Guide 04] 混合 PQC 基準測試與 Python/Go 堆疊對照：
  1. 跑 5 秒握手基準：
     lxc exec pqc-lab-2604 -- env OPENSSL_CONF=/root/ossl_mlkem768.cnf openssl s_time -connect 127.0.0.1:443 -new -tls1_3 -time 5
  2. 觀察 Go 原生 vs 舊版行為（GODEBUG=tlsmlkem=0）：
     lxc exec pqc-lab-2604 -- /root/pqc_probe https://127.0.0.1/
     lxc exec pqc-lab-2604 -- env GODEBUG=tlsmlkem=0 /root/pqc_probe https://127.0.0.1/
EOF
                ;;
            05)
                local p_ip
                p_ip="$(get_container_ipv4 "pqc-lab-proxy-2604")"
                cat <<EOF
[Guide 05] 26.04 邊界代理卸載 → 24.04 零改碼後端展示：
  1. 發起 HTTPS 請求驗證後端透傳標頭：
     lxc exec pqc-lab-proxy-2604 -- curl -ski --tlsv1.3 https://${p_ip}/
  2. 觀察重點：回應主體由 pqc-lab-app-2404 (24.04) 產生，且 Proxied-TLS-Group 顯示 X25519MLKEM768。
EOF
                ;;
            06)
                local h_ip
                h_ip="$(get_container_ipv4 "pqc-lab-hsm-2604")"
                cat <<EOF
[Guide 06] SoftHSM2 + pkcs11-provider + URI-in-PEM 私鑰不落地展示：
  1. 檢視 URI-in-PEM 指標檔（不含私鑰本體）：
     lxc exec pqc-lab-hsm-2604 -- cat /etc/nginx/ssl/pqc-hsm-key.pem
  2. 驗證 Nginx + HSM + X25519MLKEM768 握手：
     lxc exec pqc-lab-hsm-2604 -- curl -ks https://${h_ip}/
EOF
                ;;
            07)
                cat <<'EOF'
[Guide 07] OpenBao Snap PKI ACME + Certbot 自動輪替展示：
  1. 觀察目前憑證序號並觸發立即換證：
     lxc exec pqc-lab-web-2604 -- openssl x509 -in /etc/letsencrypt/live/web1.pqc.internal/cert.pem -noout -serial -issuer
     lxc exec pqc-lab-web-2604 -- env REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt certbot renew --force-renewal --no-random-sleep-on-renew
  2. 觀察重點：憑證序號立即更新且 Nginx 無感熱重載維持 X25519MLKEM768。
EOF
                ;;
            08)
                cat <<'EOF'
[Guide 08] 原生 ML-DSA-87 → ML-DSA-65 雙層 CA 與 CRL 膨脹量測展示：
  1. 檢視純後量子伺服器憑證與 CRL DER 體積對比：
     lxc exec pqc-lab-pki-2604 -- openssl x509 -in /root/pqc-pki/mldsa/int/certs/server.crt -noout -text | grep -E 'Issuer:|Subject:|Public Key Algorithm:|Signature Algorithm:'
     lxc exec pqc-lab-pki-2604 -- ls -lh /root/pqc-pki/*/int/crl/*.der
EOF
                ;;
        esac
    done

    printf "\n完成 Demo 後，請執行以下指令安全清除所有實驗容器（不動宿主機其他實例）：\n"
    printf "  %s --cleanup\n\n" "$0"
}

# ------------------------------------------------------------------------------
# 摘要報告
# ------------------------------------------------------------------------------
print_summary_report() {
    printf "\n${C_BOLD}============================================================${C_RESET}\n"
    printf "${C_BOLD} Ubuntu PQC Lab 自動化驗證總結報表 (Mode: %s)${C_RESET}\n" "${MODE}"
    printf "${C_BOLD}============================================================${C_RESET}\n"
    local line
    for line in "${REPORT_LINES[@]}"; do
        case "${line}" in
            \[PASS\]*)
                printf "${C_GREEN}%s${C_RESET}\n" "${line}"
                ;;
            \[FAIL\]*)
                printf "${C_RED}%s${C_RESET}\n" "${line}"
                ;;
            *)
                printf "%s\n" "${line}"
                ;;
        esac
    done
    printf -- "------------------------------------------------------------\n"
    printf "總計：${C_GREEN}PASS = %d${C_RESET} | ${C_RED}FAIL = %d${C_RESET}\n" "${PASS_COUNT}" "${FAIL_COUNT}"
    if [ "${FAIL_COUNT}" -eq 0 ] && [ "${PASS_COUNT}" -gt 0 ]; then
        printf "整體狀態：${C_GREEN}GREEN (100%% PASS)${C_RESET}\n"
    else
        printf "整體狀態：${C_RED}RED (存在失敗項目)${C_RESET}\n"
    fi
}

# ------------------------------------------------------------------------------
# 互動選單與參數解析
# ------------------------------------------------------------------------------
normalize_guide() {
    local raw="$1"
    case "${raw}" in
        1|01) echo "01" ;;
        2|02) echo "02" ;;
        3|03) echo "03" ;;
        4|04) echo "04" ;;
        5|05) echo "05" ;;
        6|06) echo "06" ;;
        7|07) echo "07" ;;
        8|08) echo "08" ;;
        all|ALL) echo "all" ;;
        *)
            printf "${C_RED}[ERROR]${C_RESET} 無效的指南編號：%s（可用：01..08 或 all）\n" "${raw}" >&2
            exit 2
            ;;
    esac
}

interactive_menu() {
    if [ ! -t 0 ]; then
        printf "${C_RED}[ERROR]${C_RESET} 非互動環境請明確指定 --guide <01..08|all> 或 --cleanup。\n" >&2
        usage >&2
        exit 2
    fi

    cat <<'EOF'
============================================================
 Ubuntu PQC Lab 互動式自動化驗證與 Demo 啟動選單
============================================================
  01) LXD 沙盒與 Ubuntu 24.04 / 26.04 原生 PQC 就緒度基準
  02) CBOM 密碼學資產盤點 (nmap / testssl.sh / 02_cbom_scan.py)
  03) Ubuntu 26.04 原生 ML-DSA-65 / OpenSSH / Nginx TLS 1.3
  04) 混合 PQC 基準測試 (openssl s_time) 與 Python / Go 相容性
  05) 26.04 反代卸載 → 24.04 零改碼後端 (X25519MLKEM768)
  06) SoftHSM2 + pkcs11-provider (no-deinit) + URI-in-PEM + Nginx
  07) OpenBao Snap PKI ACME + Certbot 自動領證與強制續約
  08) 原生 ML-DSA-87 → ML-DSA-65 雙層 CA + CRL 膨脹 + rawin 驗簽
  all) 依序執行 01 ~ 08 全部驗證關卡
  c)  僅清理所有 pqc-lab-* 容器 (--cleanup)
EOF
    local choice mode_choice
    read -rp "請輸入選項 [01-08 / all / c]：" choice
    if [ "${choice}" = "c" ] || [ "${choice}" = "C" ]; then
        DO_CLEANUP=true
        return 0
    fi
    GUIDE="$(normalize_guide "${choice}")"
    read -rp "請選擇執行模式 [verify (預設) / demo]：" mode_choice
    if [ -n "${mode_choice}" ]; then
        MODE="${mode_choice}"
    fi
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --guide)
                [ "$#" -ge 2 ] || { echo "--guide 需要參數" >&2; exit 2; }
                GUIDE="$(normalize_guide "$2")"
                shift 2
                ;;
            --mode)
                [ "$#" -ge 2 ] || { echo "--mode 需要參數" >&2; exit 2; }
                MODE="$2"
                shift 2
                ;;
            --cleanup)
                DO_CLEANUP=true
                shift
                ;;
            --offline-dir)
                [ "$#" -ge 2 ] || { echo "--offline-dir 需要路徑參數" >&2; exit 2; }
                OFFLINE_DIR="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                printf "${C_RED}[ERROR]${C_RESET} 未知參數：%s\n" "$1" >&2
                usage >&2
                exit 2
                ;;
        esac
    done

    if [ "${MODE}" != "verify" ] && [ "${MODE}" != "demo" ]; then
        printf "${C_RED}[ERROR]${C_RESET} --mode 僅支援 verify 或 demo，收到：%s\n" "${MODE}" >&2
        exit 2
    fi

    if [ -n "${OFFLINE_DIR}" ]; then
        if [ ! -d "${OFFLINE_DIR}" ]; then
            printf "${C_RED}[ERROR]${C_RESET} 指定的離線目錄不存在：%s\n" "${OFFLINE_DIR}" >&2
            exit 2
        fi
        OFFLINE_DIR="$(cd "${OFFLINE_DIR}" && pwd)"
    fi
}

# ------------------------------------------------------------------------------
# 主流程
# ------------------------------------------------------------------------------
main() {
    parse_args "$@"
    require_host_tools

    if [ "${DO_CLEANUP}" = false ] && [ -z "${GUIDE}" ]; then
        interactive_menu
    fi

    if [ "${DO_CLEANUP}" = true ]; then
        log_step "安全清理所有 ${CONTAINER_PREFIX}* 實驗容器"
        cleanup_pqc_lab_containers
        exit 0
    fi

    trap on_exit EXIT INT TERM

    case "${GUIDE}" in
        01) run_guide_01 ;;
        02) run_guide_02 ;;
        03) run_guide_03 ;;
        04) run_guide_04 ;;
        05) run_guide_05 ;;
        06) run_guide_06 ;;
        07) run_guide_07 ;;
        08) run_guide_08 ;;
        all)
            run_guide_01
            run_guide_02
            run_guide_03
            run_guide_04
            run_guide_05
            run_guide_06
            run_guide_07
            run_guide_08
            ;;
    esac

    print_summary_report

    if [ "${MODE}" = "demo" ]; then
        print_demo_instructions
    fi

    if [ "${FAIL_COUNT}" -gt 0 ]; then
        exit 1
    fi
    exit 0
}

main "$@"
