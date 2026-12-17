#!/usr/bin/env bash
# ==============================================================================
# rookceph_lab.sh — Rook Ceph on LXD 4-Node Lab 狀態管理、快照與驗證腳本
# ==============================================================================
# 狀態聲明：已於測試機完成 status 與 verify 實機驗證（支援階段 1–5 原節點恢復與階段 7 k8s-dr 接管）。
#
# 安全紅線（AGENTS.md 第 8 節）：
#   1. 強制前綴隔離：所有受控 VM、Storage Volume 與 LXD Network 一律限定 `^rookceph-lab-` 前綴。
#   2. 強制儲存池與網路邊界：僅操作 `btrfs-pool` 內符合 `^rookceph-lab-` 之 custom volumes，與 `^rookceph-lab-` 網路（嚴禁觸碰 `lxdbr0`）。
#   3. 清理雙重確認：必須明確傳入 `--cleanup --yes` 才執行刪除，絕不觸碰宿主機其他資源。
#   4. 唯讀驗證預設不清理：`verify` 模式不會刪除實驗環境，方便多階段接續實作。
# ==============================================================================

set -euo pipefail

readonly PREFIX="rookceph-lab-"
readonly STORAGE_POOL="btrfs-pool"
readonly DATA_NETWORK="rookceph-lab-cn"
readonly EXPECTED_VM_COUNT=4
readonly EXPECTED_K8S_NODES=3

PASS_COUNT=0
FAIL_COUNT=0
declare -a REPORT_LINES=()
K8S_CP_VM=""
K8S_KUBECONFIG=""

# 終端色彩設定（非 TTY 或設定 NO_COLOR 時自動退回純文字）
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
# 日誌與報告輸出工具
# ------------------------------------------------------------------------------
log_info() {
    printf "${C_BLUE}[INFO]${C_RESET} %s\n" "$1"
}

log_warn() {
    printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$1"
}

log_error() {
    printf "${C_RED}[ERROR]${C_RESET} %s\n" "$1" >&2
}

log_step() {
    printf "\n${C_BOLD}=== %s ===${C_RESET}\n" "$1"
}

record_pass() {
    local stage="$1"
    local check_name="$2"
    local detail="${3:-}"
    PASS_COUNT=$((PASS_COUNT + 1))
    local line
    if [ -n "${detail}" ]; then
        line="[PASS] [Stage ${stage}] ${check_name} (${detail})"
    else
        line="[PASS] [Stage ${stage}] ${check_name}"
    fi
    REPORT_LINES+=("${line}")
    printf "${C_GREEN}[PASS]${C_RESET} [Stage %s] %s%s\n" "${stage}" "${check_name}" "${detail:+ (${detail})}"
}

record_fail() {
    local stage="$1"
    local check_name="$2"
    local detail="${3:-}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    local line
    if [ -n "${detail}" ]; then
        line="[FAIL] [Stage ${stage}] ${check_name} (${detail})"
    else
        line="[FAIL] [Stage ${stage}] ${check_name}"
    fi
    REPORT_LINES+=("${line}")
    printf "${C_RED}[FAIL]${C_RESET} [Stage %s] %s%s\n" "${stage}" "${check_name}" "${detail:+ (${detail})}" >&2
}

usage() {
    cat <<EOF
Rook Ceph LXD 實驗室管理工具（PREFIX=${PREFIX}, STORAGE_POOL=${STORAGE_POOL}）

用法：
  $(basename "$0") <子命令> [參數]

子命令：
  status                  列出符合 ^${PREFIX} 的 VM、${STORAGE_POOL} volumes、LXD networks 與各 VM 現有快照
  checkpoint <stage>      為 4 台 ${PREFIX}* VM 建立名為 snap-<stage> 的 LXD Btrfs 快照（支援 --reuse 覆蓋）
  restore <stage>         將 4 台 ${PREFIX}* VM 還原至 snap-<stage> 乾淨檢查點
  verify <1|2|3|4|5|7|all> 執行對應階段的唯讀健康檢查並輸出紅綠燈總結（不刪除環境；階段 6 為 POC 設計未實作）
  --cleanup --yes         強制清理所有 ^${PREFIX} VM、${STORAGE_POOL} volumes 與 ^${PREFIX} LXD networks（嚴禁觸碰 lxdbr0）
  -h, --help              顯示本說明訊息

範例：
  $(basename "$0") status
  $(basename "$0") checkpoint stage1
  $(basename "$0") restore stage1
  $(basename "$0") verify all
  $(basename "$0") --cleanup --yes
EOF
}

# ------------------------------------------------------------------------------
# 前置條件與資源探索（嚴格限定 ^rookceph-lab- 前綴）
# ------------------------------------------------------------------------------
require_lxc() {
    if ! command -v lxc >/dev/null 2>&1; then
        log_error "找不到 lxc 指令，請確認已安裝 LXD 並於具備權限的使用者環境執行。"
        exit 1
    fi
}

assert_prefix_guard() {
    local name="$1"
    if [ "${name}" = "lxdbr0" ] || [[ "${name}" != "${PREFIX}"* ]]; then
        log_error "安全紅線觸發：資源名稱 '${name}' 不符合前綴 '${PREFIX}'（或觸及受保護網路 lxdbr0），已拒絕操作。"
        exit 1
    fi
}

validate_stage_name() {
    local stage="$1"
    if [[ ! "${stage}" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        log_error "無效的 stage 名稱 '${stage}'（僅允許英數字、底線與連字號）。"
        exit 1
    fi
}

list_lab_vms() {
    lxc list --format csv -c n 2>/dev/null | grep -E "^${PREFIX}" | sort || true
}

list_lab_volumes() {
    if ! lxc storage show "${STORAGE_POOL}" >/dev/null 2>&1; then
        return 0
    fi
    lxc storage volume list "${STORAGE_POOL}" --format csv -c t,n 2>/dev/null \
        | awk -F',' -v pfx="${PREFIX}" '$1=="custom" && index($2, pfx)==1 {print $2}' \
        | sort || true
}

list_lab_networks() {
    lxc network list --format csv 2>/dev/null \
        | awk -F',' -v pfx="${PREFIX}" 'index($1, pfx)==1 {print $1}' \
        | sort || true
}

list_vm_snapshots() {
    local vm="$1"
    assert_prefix_guard "${vm}"
    local snaps=""
    if snaps=$(lxc query "/1.0/instances/${vm}/snapshots" 2>/dev/null); then
        printf '%s\n' "${snaps}" | grep -oE '/snapshots/[^"]+' | sed 's|^/snapshots/||' || true
    else
        lxc info "${vm}" 2>/dev/null | awk '/^Snapshots:/{flag=1;next} flag && /^[[:space:]]+/{print $1} flag && /^[^[:space:]]/{flag=0}' || true
    fi
}

vm_has_snapshot() {
    local vm="$1"
    local snap_name="$2"
    list_vm_snapshots "${vm}" | grep -Fxq "${snap_name}"
}

# ------------------------------------------------------------------------------
# 子命令實作：status / checkpoint / restore / cleanup
# ------------------------------------------------------------------------------
cmd_status() {
    require_lxc
    log_step "LXD 實驗室資源狀態 (前綴: ${PREFIX}, 儲存池: ${STORAGE_POOL})"

    printf "\n%s\n" "[1] 虛擬機清單 (^${PREFIX}):"
    local vms
    vms="$(list_lab_vms)"
    if [ -z "${vms}" ]; then
        printf "  (無符合 ^%s 的 VM)\n" "${PREFIX}"
    else
        lxc list --format table -c ns4t "^${PREFIX}"
    fi

    printf "\n%s\n" "[2] ${STORAGE_POOL} Custom Volumes (^${PREFIX}):"
    if ! lxc storage show "${STORAGE_POOL}" >/dev/null 2>&1; then
        printf "  [WARN] 儲存池 %s 尚未建立或無法存取\n" "${STORAGE_POOL}"
    else
        local vols
        vols="$(list_lab_volumes)"
        if [ -z "${vols}" ]; then
            printf "  (儲存池 %s 下無符合 ^%s 的 custom volume)\n" "${STORAGE_POOL}" "${PREFIX}"
        else
            while IFS= read -r vol; do
                [ -n "${vol}" ] && printf "  - %s\n" "${vol}"
            done <<< "${vols}"
        fi
    fi

    printf "\n%s\n" "[3] LXD Networks (^${PREFIX}，排除受保護之 lxdbr0):"
    local nets
    nets="$(list_lab_networks)"
    if [ -z "${nets}" ]; then
        printf "  (無符合 ^%s 的 LXD network)\n" "${PREFIX}"
    else
        while IFS= read -r net; do
            [ -z "${net}" ] && continue
            local ipv4_addr ipv4_nat ipv6_addr
            ipv4_addr="$(lxc network get "${net}" ipv4.address 2>/dev/null || echo "-")"
            ipv4_nat="$(lxc network get "${net}" ipv4.nat 2>/dev/null || echo "-")"
            ipv6_addr="$(lxc network get "${net}" ipv6.address 2>/dev/null || echo "-")"
            printf "  - %-28s : ipv4.address=%s, ipv4.nat=%s, ipv6.address=%s\n" \
                "${net}" "${ipv4_addr:-unset}" "${ipv4_nat:-unset}" "${ipv6_addr:-unset}"
        done <<< "${nets}"
    fi

    printf "\n%s\n" "[4] 各 VM 現有 LXD Snapshots:"
    if [ -z "${vms}" ]; then
        printf "  (無可顯示之 VM)\n"
    else
        while IFS= read -r vm; do
            [ -z "${vm}" ] && continue
            local snaps
            snaps="$(list_vm_snapshots "${vm}" | tr '\n' ' ')"
            if [ -z "${snaps// /}" ]; then
                printf "  - %-28s : (無快照)\n" "${vm}"
            else
                printf "  - %-28s : %s\n" "${vm}" "${snaps}"
            fi
        done <<< "${vms}"
    fi
}

cmd_checkpoint() {
    local stage="${1:-}"
    local reuse_flag="${2:-}"
    if [ -z "${stage}" ]; then
        log_error "請指定 stage 名稱，例如：$(basename "$0") checkpoint stage1"
        exit 1
    fi
    validate_stage_name "${stage}"
    require_lxc

    local snap_name="snap-${stage}"
    local -a vms=()
    while IFS= read -r vm; do
        [ -z "${vm}" ] && continue
        local state
        state="$(lxc list --format csv -c n,s 2>/dev/null | awk -F',' -v target="${vm}" '$1==target {print $2; exit}' || true)"
        [ "${state}" = "RUNNING" ] && vms+=("${vm}")
    done < <(list_lab_vms)

    if [ "${#vms[@]}" -ne "${EXPECTED_VM_COUNT}" ]; then
        log_error "預期應有 ${EXPECTED_VM_COUNT} 台 RUNNING 狀態 ^${PREFIX} VM，實際找到 ${#vms[@]} 台，停止建立檢查點。"
        exit 1
    fi

    log_step "預檢檢查點衝突 (${snap_name})"
    local conflict=false
    for vm in "${vms[@]}"; do
        assert_prefix_guard "${vm}"
        if vm_has_snapshot "${vm}" "${snap_name}" && [ "${reuse_flag}" != "--reuse" ]; then
            log_error "VM '${vm}' 已存在快照 '${snap_name}'，為避免覆寫舊狀態已中止（若欲覆蓋請附加 --reuse）。"
            conflict=true
        fi
    done
    if [ "${conflict}" = true ]; then
        exit 1
    fi

    log_step "為 ${#vms[@]} 台 VM 建立檢查點 ${snap_name}"
    for vm in "${vms[@]}"; do
        log_info "正在建立快照：${vm} -> ${snap_name}"
        if [ "${reuse_flag}" = "--reuse" ]; then
            lxc snapshot "${vm}" "${snap_name}" --reuse
        else
            lxc snapshot "${vm}" "${snap_name}"
        fi
    done
    log_info "檢查點 ${snap_name} 建立完成。"
}

cmd_restore() {
    local stage="${1:-}"
    if [ -z "${stage}" ]; then
        log_error "請指定要還原的 stage 名稱，例如：$(basename "$0") restore stage1"
        exit 1
    fi
    validate_stage_name "${stage}"
    require_lxc

    local snap_name="snap-${stage}"
    local -a vms=()
    while IFS= read -r vm; do
        [ -z "${vm}" ] && continue
        local state
        state="$(lxc list --format csv -c n,s 2>/dev/null | awk -F',' -v target="${vm}" '$1==target {print $2; exit}' || true)"
        [ "${state}" = "RUNNING" ] && vms+=("${vm}")
    done < <(list_lab_vms)

    if [ "${#vms[@]}" -ne "${EXPECTED_VM_COUNT}" ]; then
        log_error "預期應有 ${EXPECTED_VM_COUNT} 台 RUNNING 狀態 ^${PREFIX} VM，實際找到 ${#vms[@]} 台，中止還原。"
        exit 1
    fi

    log_step "預檢所有 VM 是否皆具備 ${snap_name}"
    local missing=false
    for vm in "${vms[@]}"; do
        assert_prefix_guard "${vm}"
        if ! vm_has_snapshot "${vm}" "${snap_name}"; then
            log_error "VM '${vm}' 缺少快照 '${snap_name}'，中止整體還原以確保狀態一致。"
            missing=true
        fi
    done
    if [ "${missing}" = true ]; then
        exit 1
    fi

    log_step "還原 ${#vms[@]} 台 VM 至 ${snap_name}"
    for vm in "${vms[@]}"; do
        log_info "正在還原：${vm} <- ${snap_name}"
        lxc restore "${vm}" "${snap_name}"
    done
    log_info "所有 VM 已還原至 ${snap_name}。"
}

cmd_cleanup() {
    local confirm_yes="${1:-false}"
    require_lxc

    local -a vms=()
    local -a vols=()
    local -a nets=()
    while IFS= read -r vm; do
        [ -n "${vm}" ] && vms+=("${vm}")
    done < <(list_lab_vms)
    while IFS= read -r vol; do
        [ -n "${vol}" ] && vols+=("${vol}")
    done < <(list_lab_volumes)
    while IFS= read -r net; do
        [ -n "${net}" ] && nets+=("${net}")
    done < <(list_lab_networks)

    if [ "${confirm_yes}" != true ]; then
        log_warn "執行 --cleanup 必須明確附加 --yes 確認參數。"
        printf "\n以下為符合 ^%s 前綴、預計將會刪除的資源（目前未執行任何刪除；嚴禁觸碰 lxdbr0）：\n" "${PREFIX}"
        printf "  VM (%d):\n" "${#vms[@]}"
        for vm in "${vms[@]}"; do printf "    - %s\n" "${vm}"; done
        printf "  %s Custom Volumes (%d):\n" "${STORAGE_POOL}" "${#vols[@]}"
        for vol in "${vols[@]}"; do printf "    - %s\n" "${vol}"; done
        printf "  LXD Networks (%d):\n" "${#nets[@]}"
        for net in "${nets[@]}"; do printf "    - %s\n" "${net}"; done
        printf "\n若確認清理，請執行：\n  %s --cleanup --yes\n" "$(basename "$0")"
        exit 1
    fi

    log_step "執行前綴隔離清理 (^${PREFIX})"
    for vm in "${vms[@]}"; do
        assert_prefix_guard "${vm}"
        log_info "刪除 VM：${vm}"
        lxc delete --force "${vm}"
    done

    for vol in "${vols[@]}"; do
        assert_prefix_guard "${vol}"
        log_info "刪除 ${STORAGE_POOL} custom volume：${vol}"
        lxc storage volume delete "${STORAGE_POOL}" "${vol}"
    done

    for net in "${nets[@]}"; do
        assert_prefix_guard "${net}"
        log_info "刪除 LXD network：${net}"
        lxc network delete "${net}"
    done

    log_info "前綴隔離清理完成（未觸及任何非 ^${PREFIX} 資源及 lxdbr0）。"
}

# ------------------------------------------------------------------------------
# Kubernetes 遙控執行輔助函式（唯讀查詢用）
# ------------------------------------------------------------------------------
discover_k8s_control_plane() {
    if [ -n "${K8S_CP_VM}" ]; then
        return 0
    fi

    local vm
    while IFS= read -r vm; do
        [ -z "${vm}" ] && continue
        assert_prefix_guard "${vm}"
        local state
        state="$(lxc list --format csv -c n,s 2>/dev/null | awk -F',' -v target="${vm}" '$1==target {print $2; exit}' || true)"
        [ "${state}" = "RUNNING" ] || continue

        local found_cfg=""
        found_cfg="$(lxc exec "${vm}" -- bash -lc '
            export PATH="$PATH:/snap/bin"
            if command -v kubectl >/dev/null 2>&1; then
                for cfg in "${KUBECONFIG:-}" /home/ubuntu/.kube/rookceph-dr.yaml /home/ubuntu/.kube/rookceph-lab.yaml /root/.kube/config /etc/kubernetes/admin.conf /etc/rancher/k3s/k3s.yaml; do
                    if [ -n "$cfg" ] && [ -r "$cfg" ] && KUBECONFIG="$cfg" kubectl get nodes --request-timeout=5s >/dev/null 2>&1; then
                        printf "%s" "$cfg"
                        exit 0
                    fi
                done
            fi
            exit 1
        ' 2>/dev/null || true)"

        if [ -n "${found_cfg}" ]; then
            K8S_CP_VM="${vm}"
            K8S_KUBECONFIG="${found_cfg}"
            return 0
        fi
    done < <(list_lab_vms)

    return 1
}

run_kubectl() {
    if ! discover_k8s_control_plane; then
        return 1
    fi
    lxc exec "${K8S_CP_VM}" -- env PATH="/snap/bin:/usr/local/bin:/usr/bin:/bin" KUBECONFIG="${K8S_KUBECONFIG}" kubectl "$@"
}

# ------------------------------------------------------------------------------
# 分階段唯讀健康檢查 (Stage 1 ~ Stage 5)
# ------------------------------------------------------------------------------
verify_stage_1() {
    local stage="1"
    log_step "Stage 1：LXD 4 節點基礎架構、Btrfs Pool 與網路連通性檢查"

    if lxc storage show "${STORAGE_POOL}" >/dev/null 2>&1; then
        record_pass "${stage}" "LXD Storage Pool 存在" "${STORAGE_POOL}"
    else
        record_fail "${stage}" "LXD Storage Pool 存在" "找不到 ${STORAGE_POOL}"
    fi

    if lxc network show "${DATA_NETWORK}" >/dev/null 2>&1; then
        record_pass "${stage}" "LXD Ceph Data 隔離網路存在" "${DATA_NETWORK}"
    else
        record_fail "${stage}" "LXD Ceph Data 隔離網路存在" "找不到 ${DATA_NETWORK}"
    fi

    local -a vms=()
    local -a running_vms=()
    local -a ips=()
    while IFS= read -r vm; do
        [ -n "${vm}" ] && vms+=("${vm}")
    done < <(list_lab_vms)

    if [ "${#vms[@]}" -ge "${EXPECTED_VM_COUNT}" ]; then
        record_pass "${stage}" "實驗室 VM 已建立（含 4 台基礎或含 k8s-dr 共存）" "共 ${#vms[@]} 台: ${vms[*]}"
    else
        record_fail "${stage}" "實驗室 VM 數量至少 4 台" "實際 ${#vms[@]} 台"
    fi

    for vm in "${vms[@]}"; do
        local state ip4
        state="$(lxc list "^${vm}\$" --format csv -c s 2>/dev/null | head -n1 || true)"
        if [ "${state}" = "RUNNING" ]; then
            running_vms+=("${vm}")
            ip4="$(lxc list "^${vm}\$" --format csv -c 4 2>/dev/null | grep -oE '10\.28\.93\.[0-9]+' | head -n1 || true)"
            if [ -z "${ip4}" ]; then
                ip4="$(lxc list "^${vm}\$" --format csv -c 4 2>/dev/null | awk '{print $1}' | tr -d '"' | cut -d'/' -f1 | head -n1 || true)"
            fi
            if [ -n "${ip4}" ]; then
                ips+=("${ip4}")
            fi
        fi
    done

    if [ "${#running_vms[@]}" -eq "${EXPECTED_VM_COUNT}" ]; then
        record_pass "${stage}" "4 台 VM 皆處於 RUNNING 狀態"
    else
        record_fail "${stage}" "4 台 VM 皆處於 RUNNING 狀態" "僅 ${#running_vms[@]} 台 RUNNING"
    fi

    local -a vols=()
    while IFS= read -r vol; do
        [ -n "${vol}" ] && vols+=("${vol}")
    done < <(list_lab_volumes)

    if [ "${#vols[@]}" -ge "${EXPECTED_VM_COUNT}" ]; then
        record_pass "${stage}" "btrfs-pool OSD 專屬磁碟 Volume 已建立" "共 ${#vols[@]} 顆"
    else
        record_fail "${stage}" "btrfs-pool OSD 專屬磁碟 Volume 已建立" "僅找到 ${#vols[@]} 顆 ^${PREFIX} volume"
    fi

    if [ "${#running_vms[@]}" -ge 2 ] && [ "${#ips[@]}" -eq "${#running_vms[@]}" ]; then
        local src_vm="${running_vms[0]}"
        local ping_ok=true
        for target_ip in "${ips[@]}"; do
            if ! lxc exec "${src_vm}" -- ping -c 1 -W 2 "${target_ip}" >/dev/null 2>&1; then
                ping_ok=false
                break
            fi
        done
        if [ "${ping_ok}" = true ]; then
            record_pass "${stage}" "VM 節點間 IPv4 互通檢查" "${ips[*]}"
        else
            record_fail "${stage}" "VM 節點間 IPv4 互通檢查" "部分節點 ping 失敗"
        fi
    else
        record_fail "${stage}" "VM 節點間 IPv4 互通檢查" "運行中 VM 或 IP 數量不足"
    fi
}

verify_stage_2() {
    local stage="2"
    log_step "Stage 2：Kubernetes ${EXPECTED_K8S_NODES} 節點叢集狀態檢查"

    if ! discover_k8s_control_plane; then
        record_fail "${stage}" "偵測 Kubernetes Control Plane" "無法在 ^${PREFIX} VM 中找到可用 kubeconfig"
        return 0
    fi
    record_pass "${stage}" "偵測 Kubernetes Control Plane" "${K8S_CP_VM} (${K8S_KUBECONFIG})"

    local node_lines total_nodes ready_nodes
    node_lines="$(run_kubectl get nodes --no-headers 2>/dev/null || true)"
    total_nodes="$(printf '%s\n' "${node_lines}" | grep -c . || true)"
    ready_nodes="$(printf '%s\n' "${node_lines}" | awk '$2 ~ /^Ready/ {c++} END{print c+0}')"

    if [ "${total_nodes}" -eq "${EXPECTED_K8S_NODES}" ] && [ "${ready_nodes}" -eq "${EXPECTED_K8S_NODES}" ]; then
        record_pass "${stage}" "Kubernetes ${EXPECTED_K8S_NODES} 節點皆為 Ready" "${ready_nodes}/${total_nodes}"
    else
        record_fail "${stage}" "Kubernetes ${EXPECTED_K8S_NODES} 節點皆為 Ready" "Ready=${ready_nodes}, Total=${total_nodes}"
    fi

    local unhealthy_sys
    unhealthy_sys="$(run_kubectl get pods -n kube-system --no-headers 2>/dev/null \
        | awk '$3 != "Running" && $3 != "Completed" {print $1":"$3}' | tr '\n' ' ' || true)"
    if [ -z "${unhealthy_sys// /}" ]; then
        record_pass "${stage}" "kube-system 核心 Pod 狀態正常"
    else
        record_fail "${stage}" "kube-system 核心 Pod 狀態正常" "${unhealthy_sys}"
    fi
}

verify_stage_3() {
    local stage="3"
    log_step "Stage 3：Rook Operator 與 CephCluster 健康檢查"

    if ! discover_k8s_control_plane; then
        record_fail "${stage}" "連接 Kubernetes 叢集" "找不到可用 Control Plane VM"
        return 0
    fi

    if run_kubectl get namespace rook-ceph >/dev/null 2>&1; then
        record_pass "${stage}" "rook-ceph Namespace 存在"
    else
        record_fail "${stage}" "rook-ceph Namespace 存在"
        return 0
    fi

    local op_avail
    op_avail="$(run_kubectl -n rook-ceph get deploy rook-ceph-operator -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo 0)"
    if [ "${op_avail:-0}" -ge 1 ]; then
        record_pass "${stage}" "rook-ceph-operator Deployment 就緒" "availableReplicas=${op_avail}"
    else
        record_fail "${stage}" "rook-ceph-operator Deployment 就緒" "availableReplicas=${op_avail:-0}"
    fi

    local phase health
    phase="$(run_kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    health="$(run_kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.ceph.health}' 2>/dev/null || true)"
    if [ "${phase}" = "Ready" ] && [ "${health}" = "HEALTH_OK" ]; then
        record_pass "${stage}" "CephCluster rook-ceph 健康狀態" "phase=${phase}, health=${health}"
    else
        record_fail "${stage}" "CephCluster rook-ceph 健康狀態" "phase=${phase:-N/A}, health=${health:-N/A}"
    fi

    local osd_pods
    osd_pods="$(run_kubectl -n rook-ceph get pods -l app=rook-ceph-osd --field-selector=status.phase=Running --no-headers 2>/dev/null | grep -c . || true)"
    if [ "${osd_pods}" -ge 3 ]; then
        record_pass "${stage}" "Ceph OSD Pod 數量滿足 3 副本需求" "Running OSDs=${osd_pods}"
    else
        record_fail "${stage}" "Ceph OSD Pod 數量滿足 3 副本需求" "Running OSDs=${osd_pods}"
    fi

    if run_kubectl -n rook-ceph get svc rook-ceph-mgr-dashboard >/dev/null 2>&1; then
        record_pass "${stage}" "Ceph Dashboard Service 已建立"
    else
        record_fail "${stage}" "Ceph Dashboard Service 已建立" "找不到 rook-ceph-mgr-dashboard"
    fi
}

verify_stage_4() {
    local stage="4"
    log_step "Stage 4：CephFS (myfs)、StorageClass 與範例應用程式 PVC 驗證"

    if ! discover_k8s_control_plane; then
        record_fail "${stage}" "連接 Kubernetes 叢集" "找不到可用 Control Plane VM"
        return 0
    fi

    local fs_phase
    fs_phase="$(run_kubectl -n rook-ceph get cephfilesystem myfs -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    if [ "${fs_phase}" = "Ready" ]; then
        record_pass "${stage}" "CephFilesystem myfs 狀態就緒" "phase=${fs_phase}"
    else
        record_fail "${stage}" "CephFilesystem myfs 狀態就緒" "phase=${fs_phase:-N/A}"
    fi

    local sc_prov
    sc_prov="$(run_kubectl get storageclass rook-cephfs -o jsonpath='{.provisioner}' 2>/dev/null || true)"
    if [ "${sc_prov}" = "rook-ceph.cephfs.csi.ceph.com" ]; then
        record_pass "${stage}" "StorageClass rook-cephfs 已設定" "${sc_prov}"
    else
        record_fail "${stage}" "StorageClass rook-cephfs 已設定" "provisioner=${sc_prov:-N/A}"
    fi

    local pvc_name="app-cephfs-pvc"
    local app_label="app-cephfs-demo"
    if [ "${K8S_KUBECONFIG}" = "/home/ubuntu/.kube/rookceph-dr.yaml" ]; then
        pvc_name="app-cephfs-pvc-dr"
        app_label="app-cephfs-demo-dr"
    fi

    local pvc_phase
    pvc_phase="$(run_kubectl -n default get pvc "${pvc_name}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    if [ "${pvc_phase}" = "Bound" ]; then
        record_pass "${stage}" "PVC ${pvc_name} 已綁定" "Bound"
    else
        record_fail "${stage}" "PVC ${pvc_name} 已綁定" "phase=${pvc_phase:-N/A}"
    fi

    local app_pod app_content
    app_pod="$(run_kubectl -n default get pods -l "app=${app_label}" --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    if [ -n "${app_pod}" ]; then
        app_content="$(run_kubectl -n default exec "${app_pod}" -- cat /data/hello-rookceph.txt 2>/dev/null || true)"
        if printf '%s' "${app_content}" | grep -q "Hello Rook CephFS"; then
            record_pass "${stage}" "範例 Pod 已掛載 CephFS 並讀取測試檔" "${app_content}"
        else
            record_fail "${stage}" "範例 Pod 已掛載 CephFS 並讀取測試檔" "無法讀取預期內容"
        fi
    else
        record_fail "${stage}" "範例 Pod 已掛載 CephFS 並讀取測試檔" "找不到 Running 中的 ${app_label} Pod"
    fi
}

verify_stage_5() {
    local stage="5"
    log_step "Stage 5：Ceph 服務重建恢復（原 3 節點＋/var/lib/rook 存活）與快照檢查"

    if ! discover_k8s_control_plane; then
        record_fail "${stage}" "連接 Kubernetes 叢集" "找不到可用 Control Plane VM"
        return 0
    fi

    local backup_ok
    backup_ok="$(lxc exec rookceph-lab-juju -- su - ubuntu -c '
        for f in rook-ceph-mon-clean.yaml rook-ceph-mon-endpoints-clean.yaml rook-ceph-admin-keyring.yaml rook-csi-cephfs-node.yaml 01-cluster.yaml 02-filesystem.yaml; do
            [ -s "$HOME/rookceph-stage2-backup/$f" ] || exit 1
        done
        echo ok
    ' 2>/dev/null || true)"
    if [ "${backup_ok}" = "ok" ]; then
        record_pass "${stage}" "Juju VM Stage 2 外部備份與清理檔齊備" "~/rookceph-stage2-backup/"
    else
        record_fail "${stage}" "Juju VM Stage 2 外部備份與清理檔齊備" "缺少必要備份或 *-clean.yaml"
    fi

    local vsc_driver app_pod app_time juju_file
    vsc_driver="$(run_kubectl get volumesnapshotclass csi-cephfsplugin-snapclass -o jsonpath='{.driver}' 2>/dev/null || true)"
    if [ "${vsc_driver}" = "rook-ceph.cephfs.csi.ceph.com" ]; then
        record_pass "${stage}" "VolumeSnapshotClass csi-cephfsplugin-snapclass 已保留" "${vsc_driver}"
    else
        record_fail "${stage}" "VolumeSnapshotClass csi-cephfsplugin-snapclass 已保留" "driver=${vsc_driver:-N/A}"
    fi

    app_pod="$(run_kubectl -n default get pods -l app=app-cephfs-demo --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    if [ -n "${app_pod}" ]; then
        app_time="$(run_kubectl -n default exec "${app_pod}" -- cat /data/app-time.txt 2>/dev/null || true)"
        juju_file="$(run_kubectl -n default exec "${app_pod}" -- cat /data/from-juju-vm.txt 2>/dev/null || true)"
        if [ -n "${app_time}" ] && [ -n "${juju_file}" ]; then
            record_pass "${stage}" "app-cephfs-demo 原 Pod 恢復讀寫階段 3/4 全部資料" "${app_time} | ${juju_file}"
        else
            record_fail "${stage}" "app-cephfs-demo 原 Pod 恢復讀寫階段 3/4 全部資料" "缺少 app-time.txt 或 from-juju-vm.txt"
        fi
    else
        record_fail "${stage}" "app-cephfs-demo Pod 處於 Running" "找不到 Running 中的 app-cephfs-demo"
    fi

    local pf_ok=true
    for svc in rook-app-pf.service rook-dashboard-pf.service; do
        if ! lxc exec rookceph-lab-juju -- systemctl is-active --quiet "${svc}" 2>/dev/null; then
            pf_ok=false
        fi
    done
    if [ "${pf_ok}" = true ]; then
        record_pass "${stage}" "rook-app-pf 與 rook-dashboard-pf 轉發服務自動恢復運行"
    else
        record_fail "${stage}" "rook-app-pf 與 rook-dashboard-pf 轉發服務自動恢復運行" "部分 port-forward 服務未 active"
    fi

    local snap_ok=true
    for vm in rookceph-lab-juju rookceph-lab-k8s-1 rookceph-lab-k8s-2 rookceph-lab-k8s-3; do
        if ! vm_has_snapshot "${vm}" "snap-stage5"; then
            snap_ok=false
        fi
    done
    if [ "${snap_ok}" = true ]; then
        record_pass "${stage}" "4 台活動 VM（juju + k8s-1..3）具備 snap-stage5"
    else
        record_fail "${stage}" "4 台活動 VM（juju + k8s-1..3）具備 snap-stage5" "部分 VM 缺少 snap-stage5"
    fi
}

verify_stage_7() {
    local stage="7"
    log_step "Stage 7：DR 災難復原（k8s-dr 靜態 PV/PVC、外部備份與 snap-stage5）驗證"

    if ! discover_k8s_control_plane; then
        record_fail "${stage}" "連接 Kubernetes 叢集" "找不到可用 Control Plane VM"
        return 0
    fi

    if [ "${K8S_KUBECONFIG}" != "/home/ubuntu/.kube/rookceph-dr.yaml" ]; then
        record_fail "${stage}" "偵測 k8s-dr 叢集環境" "目前 kubeconfig 為 ${K8S_KUBECONFIG}，非 rookceph-dr.yaml"
        return 0
    fi

    local pv_phase pvc_phase app_pod app_time juju_file
    pv_phase="$(run_kubectl get pv pv-cephfs-dr -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    pvc_phase="$(run_kubectl -n default get pvc app-cephfs-pvc-dr -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    if [ "${pv_phase}" = "Bound" ] && [ "${pvc_phase}" = "Bound" ]; then
        record_pass "${stage}" "靜態 PV pv-cephfs-dr 與 PVC app-cephfs-pvc-dr 已綁定" "Bound"
    else
        record_fail "${stage}" "靜態 PV pv-cephfs-dr 與 PVC app-cephfs-pvc-dr 已綁定" "pv=${pv_phase:-N/A}, pvc=${pvc_phase:-N/A}"
    fi

    app_pod="$(run_kubectl -n default get pods -l app=app-cephfs-demo-dr --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    if [ -n "${app_pod}" ]; then
        app_time="$(run_kubectl -n default exec "${app_pod}" -- cat /data/app-time.txt 2>/dev/null || true)"
        juju_file="$(run_kubectl -n default exec "${app_pod}" -- cat /data/from-juju-vm.txt 2>/dev/null || true)"
        if [ -n "${app_time}" ] && [ -n "${juju_file}" ]; then
            record_pass "${stage}" "app-cephfs-demo-dr 救回全部階段 3/4 資料" "${app_time} | ${juju_file}"
        else
            record_fail "${stage}" "app-cephfs-demo-dr 救回全部階段 3/4 資料" "缺少 app-time.txt 或 from-juju-vm.txt"
        fi
    else
        record_fail "${stage}" "app-cephfs-demo-dr Pod 處於 Running" "找不到 Running 中的 app-cephfs-demo-dr"
    fi

    local snap_ok=true
    for vm in rookceph-lab-juju rookceph-lab-k8s-dr-1 rookceph-lab-k8s-dr-2 rookceph-lab-k8s-dr-3; do
        if ! vm_has_snapshot "${vm}" "snap-stage5"; then
            snap_ok=false
        fi
    done
    if [ "${snap_ok}" = true ]; then
        record_pass "${stage}" "4 台活動 VM（juju + k8s-dr-1..3）具備 snap-stage5"
    else
        record_fail "${stage}" "4 台活動 VM（juju + k8s-dr-1..3）具備 snap-stage5" "部分 VM 缺少 snap-stage5"
    fi
}

print_verify_summary() {
    log_step "紅綠燈驗證總結報告 (環境已保留，未自動刪除)"
    local line
    for line in "${REPORT_LINES[@]}"; do
        if [[ "${line}" == "[PASS]"* ]]; then
            printf "${C_GREEN}%s${C_RESET}\n" "${line}"
        else
            printf "${C_RED}%s${C_RESET}\n" "${line}"
        fi
    done
    printf "\n總計：${C_GREEN}PASS=%d${C_RESET}  ${C_RED}FAIL=%d${C_RESET}\n" "${PASS_COUNT}" "${FAIL_COUNT}"
    if [ "${FAIL_COUNT}" -gt 0 ]; then
        return 1
    fi
    return 0
}

cmd_verify() {
    local target="${1:-}"
    if [ -z "${target}" ]; then
        log_error "請指定驗證階段：<1|2|3|4|5|7|all>"
        exit 1
    fi
    require_lxc

    case "${target}" in
        1) verify_stage_1 ;;
        2) verify_stage_2 ;;
        3) verify_stage_3 ;;
        4) verify_stage_4 ;;
        5) verify_stage_5 ;;
        7) verify_stage_7 ;;
        all)
            verify_stage_1
            verify_stage_2
            verify_stage_3
            verify_stage_4
            discover_k8s_control_plane || true
            if [ "${K8S_KUBECONFIG}" = "/home/ubuntu/.kube/rookceph-dr.yaml" ]; then
                verify_stage_7
            else
                verify_stage_5
            fi
            ;;
        *)
            log_error "無效的 verify 目標 '${target}'（僅支援 1|2|3|4|5|7|all）。"
            exit 1
            ;;
    esac

    print_verify_summary
}

# ------------------------------------------------------------------------------
# 主程式進入點
# ------------------------------------------------------------------------------
main() {
    if [ "$#" -eq 0 ]; then
        usage
        exit 1
    fi

    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        status)
            cmd_status
            ;;
        checkpoint)
            shift
            cmd_checkpoint "${1:-}" "${2:-}"
            ;;
        restore)
            shift
            cmd_restore "${1:-}"
            ;;
        verify)
            shift
            cmd_verify "${1:-}"
            ;;
        --cleanup)
            shift
            local confirm_yes=false
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    --yes) confirm_yes=true ;;
                    *)
                        log_error "未知參數：$1"
                        usage
                        exit 1
                        ;;
                esac
                shift
            done
            cmd_cleanup "${confirm_yes}"
            ;;
        *)
            log_error "未知指令：$1"
            usage
            exit 1
            ;;
    esac
}

main "$@"
