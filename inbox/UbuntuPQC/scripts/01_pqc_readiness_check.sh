#!/usr/bin/env bash
# ==============================================================================
# Ubuntu PQC Readiness Check Script (01_pqc_readiness_check.sh)
# 適用環境：Ubuntu 24.04 LTS / Ubuntu 26.04 LTS（LXD 沙盒或實體主機）
# 套件依賴：僅使用 Ubuntu Main 內建工具（/etc/os-release, uname, openssl, ssh, nginx, ldd, grep）
# ==============================================================================

set -uo pipefail

PASS_COUNT=0
WARN_COUNT=0
INFO_COUNT=0

log_pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '[PASS] %s\n' "$1"
}

log_warn() {
    WARN_COUNT=$((WARN_COUNT + 1))
    printf '[WARN] %s\n' "$1"
}

log_info() {
    INFO_COUNT=$((INFO_COUNT + 1))
    printf '[INFO] %s\n' "$1"
}

print_section() {
    printf '\n=== %s ===\n' "$1"
}

check_binary_libssl() {
    local pkg_label="$1"
    local bin_path="$2"
    local ver_str="$3"

    log_info "${pkg_label} 已安裝（路徑：${bin_path}，版本：${ver_str}）"

    if ! command -v ldd >/dev/null 2>&1; then
        log_warn "找不到 ldd 指令，無法檢查 ${pkg_label} 動態函式庫連結"
        return
    fi

    local ldd_out
    ldd_out="$(ldd "${bin_path}" 2>&1 || true)"

    if printf '%s\n' "${ldd_out}" | grep -q 'libssl'; then
        local libssl_line
        libssl_line="$(printf '%s\n' "${ldd_out}" | grep 'libssl' | head -n 1 | sed 's/^[[:space:]]*//')"
        log_pass "${pkg_label} 已動態連結系統 libssl：${libssl_line}"
    elif printf '%s\n' "${ldd_out}" | grep -q 'libcrypto'; then
        local libcrypto_line
        libcrypto_line="$(printf '%s\n' "${ldd_out}" | grep 'libcrypto' | head -n 1 | sed 's/^[[:space:]]*//')"
        log_info "${pkg_label} 未直接連結 libssl，但已動態連結系統 libcrypto：${libcrypto_line}"
    else
        log_warn "${pkg_label} 未動態連結系統 libssl 或 libcrypto（可能為靜態編譯或使用獨立加密堆疊）"
    fi
}

printf '============================================================\n'
printf ' Ubuntu PQC Readiness Check (OS / OpenSSL / OpenSSH / Nginx)\n'
printf '============================================================\n'

# ------------------------------------------------------------------------------
# 1. 作業系統版本與核心
# ------------------------------------------------------------------------------
print_section "1. 作業系統與核心資訊"

PRETTY_NAME="Unknown"
VERSION_ID="Unknown"
if [ -r /etc/os-release ]; then
    PRETTY_NAME="$(grep -E '^PRETTY_NAME=' /etc/os-release | head -n 1 | cut -d= -f2- | tr -d '"')"
    VERSION_ID="$(grep -E '^VERSION_ID=' /etc/os-release | head -n 1 | cut -d= -f2- | tr -d '"')"
fi
KERNEL_REL="$(uname -r 2>/dev/null || echo 'Unknown')"

log_info "作業系統：${PRETTY_NAME} (VERSION_ID=${VERSION_ID})"
log_info "核心版本：${KERNEL_REL}"

# ------------------------------------------------------------------------------
# 2. OpenSSL 版本與 KEM 演算法（ML-KEM / X25519MLKEM768）
# ------------------------------------------------------------------------------
print_section "2. OpenSSL 版本與後量子 KEM 支援"

if ! command -v openssl >/dev/null 2>&1; then
    log_warn "找不到 openssl 指令，無法執行 OpenSSL PQC 檢測"
else
    OPENSSL_VER="$(openssl version 2>&1 || true)"
    log_info "OpenSSL 版本：${OPENSSL_VER}"

    kem_out="$(openssl list -kem-algorithms 2>&1)"
    kem_rc=$?

    if [ "${kem_rc}" -ne 0 ]; then
        log_warn "openssl list -kem-algorithms 執行失敗（此 OpenSSL 版本可能不支援 KEM 清單查詢）"
    else
        if printf '%s\n' "${kem_out}" | grep -qiE 'ML-KEM|MLKEM'; then
            kem_matches="$(printf '%s\n' "${kem_out}" | grep -iE 'ML-KEM|MLKEM' | tr '\n' '; ' | sed 's/; $//')"
            log_pass "openssl list -kem-algorithms 支援 ML-KEM：${kem_matches}"
        else
            log_warn "openssl list -kem-algorithms 未包含 ML-KEM"
        fi

        if printf '%s\n' "${kem_out}" | grep -qi 'X25519MLKEM768'; then
            log_pass "openssl list -kem-algorithms 支援 X25519MLKEM768"
        else
            tls_groups_out="$(openssl list -tls-groups 2>/dev/null || true)"
            if printf '%s\n' "${tls_groups_out}" | grep -qi 'X25519MLKEM768'; then
                log_pass "openssl list -tls-groups 支援 X25519MLKEM768（未列於 -kem-algorithms，但 TLS 1.3 群組可用）"
            else
                log_warn "openssl list -kem-algorithms（與 -tls-groups）均未包含 X25519MLKEM768"
            fi
        fi
    fi

    # --------------------------------------------------------------------------
    # 3. OpenSSL 數位簽章演算法（ML-DSA / SLH-DSA）
    # --------------------------------------------------------------------------
    print_section "3. OpenSSL 後量子數位簽章支援"

    sig_out="$(openssl list -signature-algorithms 2>&1)"
    sig_rc=$?

    if [ "${sig_rc}" -ne 0 ]; then
        log_warn "openssl list -signature-algorithms 執行失敗"
    else
        if printf '%s\n' "${sig_out}" | grep -qiE 'ML-DSA|MLDSA'; then
            mldsa_matches="$(printf '%s\n' "${sig_out}" | grep -iE 'ML-DSA|MLDSA' | tr '\n' '; ' | sed 's/; $//')"
            log_pass "openssl list -signature-algorithms 支援 ML-DSA：${mldsa_matches}"
        else
            log_warn "openssl list -signature-algorithms 未包含 ML-DSA"
        fi

        if printf '%s\n' "${sig_out}" | grep -qiE 'SLH-DSA|SLHDSA'; then
            slhdsa_count="$(printf '%s\n' "${sig_out}" | grep -icE 'SLH-DSA|SLHDSA' || true)"
            log_pass "openssl list -signature-algorithms 支援 SLH-DSA（共偵測到 ${slhdsa_count} 筆變體）"
        else
            log_warn "openssl list -signature-algorithms 未包含 SLH-DSA"
        fi
    fi
fi

# ------------------------------------------------------------------------------
# 4. OpenSSH KEX 後量子混合金鑰交換支援
# ------------------------------------------------------------------------------
print_section "4. OpenSSH 金鑰交換（KEX）支援"

if ! command -v ssh >/dev/null 2>&1; then
    log_warn "找不到 ssh 指令，無法檢查 OpenSSH KEX 演算法"
else
    SSH_VER="$(ssh -V 2>&1 || true)"
    log_info "OpenSSH 用戶端版本：${SSH_VER}"

    ssh_kex_out="$(ssh -Q kex 2>&1 || true)"

    if printf '%s\n' "${ssh_kex_out}" | grep -qi 'mlkem768x25519'; then
        mlkem_kex="$(printf '%s\n' "${ssh_kex_out}" | grep -i 'mlkem768x25519' | tr '\n' ' ' | sed 's/ $//')"
        log_pass "ssh -Q kex 支援 NIST 正式標準混合 KEX：${mlkem_kex}"
    else
        log_warn "ssh -Q kex 未包含正式標準 mlkem768x25519"
    fi

    if printf '%s\n' "${ssh_kex_out}" | grep -qi 'sntrup761'; then
        sntrup_kex="$(printf '%s\n' "${ssh_kex_out}" | grep -i 'sntrup761' | tr '\n' ' ' | sed 's/ $//')"
        log_info "ssh -Q kex 包含早期草案混合 KEX：${sntrup_kex}"
    else
        log_info "ssh -Q kex 未包含早期草案 sntrup761"
    fi
fi

# ------------------------------------------------------------------------------
# 5. 已安裝服務（nginx / openssh-server）與系統 libssl 動態連結檢查
# ------------------------------------------------------------------------------
print_section "5. 系統服務與動態函式庫連結檢查（nginx / openssh-server）"

NGINX_BIN="$(command -v nginx 2>/dev/null || true)"
if [ -z "${NGINX_BIN}" ] && [ -x /usr/sbin/nginx ]; then
    NGINX_BIN="/usr/sbin/nginx"
fi

if [ -n "${NGINX_BIN}" ]; then
    NGINX_VER="$("${NGINX_BIN}" -v 2>&1 | head -n 1 || true)"
    check_binary_libssl "nginx" "${NGINX_BIN}" "${NGINX_VER}"
else
    log_info "nginx 尚未安裝（略過檢查）"
fi

SSHD_BIN="$(command -v sshd 2>/dev/null || true)"
if [ -z "${SSHD_BIN}" ] && [ -x /usr/sbin/sshd ]; then
    SSHD_BIN="/usr/sbin/sshd"
fi

if [ -n "${SSHD_BIN}" ]; then
    SSHD_VER="$("${SSHD_BIN}" -V 2>&1 | head -n 1 || true)"
    [ -z "${SSHD_VER}" ] && SSHD_VER="$(ssh -V 2>&1 || echo 'Unknown')"
    check_binary_libssl "openssh-server (sshd)" "${SSHD_BIN}" "${SSHD_VER}"
else
    log_info "openssh-server (sshd) 尚未安裝（略過檢查）"
fi

# ------------------------------------------------------------------------------
# 摘要輸出
# ------------------------------------------------------------------------------
print_section "檢測摘要"
printf 'PASS: %d | WARN: %d | INFO: %d\n' "${PASS_COUNT}" "${WARN_COUNT}" "${INFO_COUNT}"

if [ "${WARN_COUNT}" -eq 0 ] && [ "${PASS_COUNT}" -ge 4 ]; then
    printf '整體判定：原生 PQC 核心演算法就緒（符合 Ubuntu 26.04 LTS / OpenSSL 3.5+ 與 OpenSSH mlkem768x25519 基線）。\n'
else
    printf '整體判定：部分或全部 NIST 原生 PQC 能力尚未就緒（常見於 Ubuntu 24.04 LTS 基準環境，請依上方 [WARN] 項目對照升級或過渡方案）。\n'
fi
