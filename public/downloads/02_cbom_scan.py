#!/usr/bin/env python3
"""Ubuntu PQC CBOM (Cryptographic Bill of Materials) 盤點腳本。

適用環境：Ubuntu 24.04 LTS / Ubuntu 26.04 LTS（LXD 沙盒或實體主機）
套件依賴：僅使用 Python 3 標準函式庫與 Ubuntu Main 內建指令；
          若系統已安裝 Universe 套件（testssl.sh / nmap），可選擇性執行本機 TLS 端點探測。
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import glob
import json
import os
from pathlib import Path
import platform
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
from typing import Any, Dict, List, Optional, Tuple


DEFAULT_OUTPUT_PATH = "/tmp/cbom_report.json"
DEFAULT_MAX_CERTS = 50

SYSTEM_CA_BUNDLE_PATHS = {
    "/etc/ssl/certs/ca-certificates.crt",
}

KEY_TESTSSL_ID_TOKENS = (
    "tls1",
    "sslv",
    "cipher",
    "cert_signature",
    "cert_key",
    "keysize",
    "pfs",
    "fs_",
    "ecdhe",
    "curve",
    "kem",
    "group",
    "sig_alg",
    "negotiated",
    "server_defaults",
    "tls_extensions",
    "alpn",
)

KEY_PACKAGE_PATTERNS = [
    "openssl",
    "libssl*",
    "openssh-*",
    "nginx*",
    "python3-cryptography",
    "golang-*",
    "openjdk-*",
    "docker.io",
    "softhsm2",
    "liboqs*",
    "pkcs11-provider",
    "p11-kit",
    "nodejs",
    "testssl.sh",
    "nmap",
]

TARGET_BINARIES = [
    ("nginx", ["/usr/sbin/nginx", "/usr/local/sbin/nginx"]),
    ("sshd", ["/usr/sbin/sshd", "/usr/local/sbin/sshd"]),
    ("curl", ["/usr/bin/curl"]),
    ("python3", ["/usr/bin/python3"]),
    ("go", ["/usr/bin/go", "/usr/local/go/bin/go"]),
    ("java", ["/usr/bin/java"]),
    ("node", ["/usr/bin/node", "/usr/local/bin/node"]),
]

INDEPENDENT_STACK_BINARIES = {"go", "java", "node"}


def run_cmd(
    cmd: List[str],
    timeout: int = 15,
) -> Tuple[int, str, str]:
    """安全執行外部指令並回傳 (returncode, stdout, stderr)。"""
    try:
        proc = subprocess.run(
            cmd,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except FileNotFoundError:
        return 127, "", f"command not found: {cmd[0]}"
    except subprocess.TimeoutExpired:
        return 124, "", f"command timed out after {timeout}s: {' '.join(cmd)}"
    except OSError as exc:
        return 126, "", str(exc)


def parse_os_release() -> Dict[str, str]:
    """讀取 /etc/os-release 取得作業系統版本資訊。"""
    info: Dict[str, str] = {}
    os_release_path = Path("/etc/os-release")
    if not os_release_path.is_file():
        return info
    try:
        for line in os_release_path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, val = line.split("=", 1)
            info[key] = val.strip().strip('"').strip("'")
    except OSError:
        pass
    return info


def collect_system_baseline() -> Dict[str, Any]:
    """維度 1：收集系統、OpenSSL 版本與 ML-KEM / ML-DSA / SLH-DSA 支援狀態。"""
    os_rel = parse_os_release()
    openssl_bin = shutil.which("openssl")

    openssl_version = "Not installed"
    ml_kem_supported = False
    x25519_mlkem768_supported = False
    ml_dsa_supported = False
    slh_dsa_supported = False
    ml_kem_algorithms: List[str] = []
    ml_dsa_algorithms: List[str] = []
    slh_dsa_count = 0

    if openssl_bin:
        rc, out, err = run_cmd([openssl_bin, "version"])
        if rc == 0:
            openssl_version = out.strip()
        elif err.strip():
            openssl_version = err.strip()

        rc_kem, out_kem, _ = run_cmd([openssl_bin, "list", "-kem-algorithms"])
        if rc_kem == 0:
            for line in out_kem.splitlines():
                if re.search(r"ML-?KEM", line, re.IGNORECASE):
                    ml_kem_supported = True
                    ml_kem_algorithms.append(line.strip())
                if re.search(r"X25519MLKEM768", line, re.IGNORECASE):
                    x25519_mlkem768_supported = True

        if not x25519_mlkem768_supported:
            rc_grp, out_grp, _ = run_cmd([openssl_bin, "list", "-tls-groups"])
            if rc_grp == 0 and re.search(r"X25519MLKEM768", out_grp, re.IGNORECASE):
                x25519_mlkem768_supported = True

        rc_sig, out_sig, _ = run_cmd([openssl_bin, "list", "-signature-algorithms"])
        if rc_sig == 0:
            for line in out_sig.splitlines():
                if re.search(r"ML-?DSA", line, re.IGNORECASE):
                    ml_dsa_supported = True
                    ml_dsa_algorithms.append(line.strip())
                if re.search(r"SLH-?DSA", line, re.IGNORECASE):
                    slh_dsa_supported = True
                    slh_dsa_count += 1

    return {
        "hostname": socket.gethostname(),
        "pretty_name": os_rel.get("PRETTY_NAME", platform.platform()),
        "version_id": os_rel.get("VERSION_ID", "Unknown"),
        "kernel": platform.release(),
        "arch": platform.machine(),
        "openssl_path": openssl_bin,
        "openssl_version": openssl_version,
        "pqc_support": {
            "ml_kem": ml_kem_supported,
            "x25519_mlkem768": x25519_mlkem768_supported,
            "ml_dsa": ml_dsa_supported,
            "slh_dsa": slh_dsa_supported,
            "ml_kem_algorithms": ml_kem_algorithms,
            "ml_dsa_algorithms": ml_dsa_algorithms,
            "slh_dsa_variant_count": slh_dsa_count,
        },
    }


def collect_crypto_packages() -> Dict[str, Any]:
    """維度 2：使用 dpkg-query 盤點密碼學與執行環境相關套件版本。"""
    dpkg_query = shutil.which("dpkg-query")
    if not dpkg_query:
        return {"available": False, "error": "dpkg-query not found", "packages": []}

    cmd = [
        dpkg_query,
        "-W",
        "-f=${Package}\t${Version}\t${db:Status-Abbrev}\n",
        *KEY_PACKAGE_PATTERNS,
    ]
    rc, out, err = run_cmd(cmd)
    packages: List[Dict[str, str]] = []
    seen = set()

    # dpkg-query 找不到部分 pattern 時會回傳非 0，但仍會在 stdout 輸出有命中的套件
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        pkg_name, version, status = parts[0].strip(), parts[1].strip(), parts[2].strip()
        if not status.startswith("ii"):
            continue
        if pkg_name in seen:
            continue
        seen.add(pkg_name)
        packages.append({
            "name": pkg_name,
            "version": version,
            "category": classify_package(pkg_name),
        })

    packages.sort(key=lambda item: item["name"])
    return {
        "available": True,
        "count": len(packages),
        "packages": packages,
        "query_rc": rc,
        "query_notes": err.strip() if err.strip() and not packages else "",
    }


def classify_package(pkg_name: str) -> str:
    """依套件名稱分類其密碼學歸屬。"""
    if pkg_name.startswith(("openssl", "libssl", "liboqs", "p11-kit", "pkcs11-provider")):
        return "system_crypto_core"
    if pkg_name.startswith(("openssh", "nginx")):
        return "network_service"
    if pkg_name.startswith(("golang-", "openjdk-", "nodejs", "docker.io")):
        return "independent_runtime_or_container"
    if pkg_name in {"softhsm2", "testssl.sh", "nmap"}:
        return "security_tooling_or_hsm"
    if pkg_name.startswith("python3-cryptography"):
        return "language_binding"
    return "other"


def find_binary(name: str, extra_paths: List[str]) -> Optional[str]:
    """以 which 與常見 sbin 路徑尋找執行檔。"""
    found = shutil.which(name)
    if found:
        return found
    for candidate in extra_paths:
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def get_binary_version(name: str, bin_path: str) -> str:
    """取得執行檔版本字串。"""
    flag_map = {
        "nginx": [bin_path, "-v"],
        "sshd": [bin_path, "-V"],
        "curl": [bin_path, "--version"],
        "python3": [bin_path, "--version"],
        "go": [bin_path, "version"],
        "java": [bin_path, "-version"],
        "node": [bin_path, "--version"],
    }
    cmd = flag_map.get(name, [bin_path, "--version"])
    _, out, err = run_cmd(cmd, timeout=8)
    combined = (out + "\n" + err).strip()
    if not combined:
        return "Unknown"
    return combined.splitlines()[0].strip()


def inspect_python_ssl_module(python_bin: str) -> Optional[str]:
    """取得 python3 內建 _ssl 擴充模組路徑以檢查實際連結的 libssl。"""
    rc, out, _ = run_cmd([python_bin, "-c", "import _ssl; print(_ssl.__file__)"])
    if rc == 0 and out.strip():
        return out.strip().splitlines()[0]
    return None


def collect_binaries_and_runtimes() -> List[Dict[str, Any]]:
    """維度 3：使用 which + ldd 檢查關鍵執行檔與執行環境加密依賴。"""
    ldd_bin = shutil.which("ldd")
    results: List[Dict[str, Any]] = []

    for name, extra_paths in TARGET_BINARIES:
        bin_path = find_binary(name, extra_paths)
        if not bin_path:
            results.append({
                "name": name,
                "installed": False,
                "path": None,
                "version": None,
                "crypto_stack_type": "not_installed",
                "hva_offload_candidate": False,
                "ldd_target": None,
                "libssl_link": None,
                "libcrypto_link": None,
                "assessment": "未安裝",
            })
            continue

        version = get_binary_version(name, bin_path)
        ldd_target = bin_path

        # Ubuntu 上的 python3 主程式本身不直接連結 libssl，實際執行 TLS 的是 _ssl 擴充模組
        if name == "python3":
            ssl_so = inspect_python_ssl_module(bin_path)
            if ssl_so:
                ldd_target = ssl_so

        libssl_line: Optional[str] = None
        libcrypto_line: Optional[str] = None
        ldd_error: Optional[str] = None

        if ldd_bin:
            rc_ldd, out_ldd, err_ldd = run_cmd([ldd_bin, ldd_target])
            combined_ldd = out_ldd + "\n" + err_ldd
            for line in combined_ldd.splitlines():
                stripped = line.strip()
                if "libssl" in stripped and not libssl_line:
                    libssl_line = stripped
                if "libcrypto" in stripped and not libcrypto_line:
                    libcrypto_line = stripped
            if rc_ldd != 0 and not libssl_line and not libcrypto_line:
                ldd_error = combined_ldd.strip().splitlines()[0] if combined_ldd.strip() else "ldd non-zero"
        else:
            ldd_error = "ldd not found"

        # 判斷是否屬「動態連結系統 libssl/libcrypto」或「獨立加密堆疊」
        if name in INDEPENDENT_STACK_BINARIES:
            stack_type = "independent_crypto_stack"
            hva_offload = True
            if name == "go":
                assessment = "HVA／反代卸載對象：Go 使用內建 crypto/tls（不會隨系統 libssl 升級自動取得 PQC，須升級 Go 版本或掛載 26.04 Nginx 反向代理卸載）"
            elif name == "java":
                assessment = "HVA／反代卸載對象：Java 使用 JSSE 獨立加密堆疊（不會隨系統 libssl 升級自動取得 PQC，須評估 JDK 版本或掛載 26.04 Nginx 反向代理卸載）"
            else:
                assessment = "HVA／反代卸載對象：Node.js 常內建或綁定專屬 OpenSSL（建議優先納入 26.04 Nginx 反向代理卸載與獨立驗證）"
        elif libssl_line or libcrypto_line:
            stack_type = "dynamic_system_openssl"
            hva_offload = False
            linked_lib = libssl_line or libcrypto_line
            assessment = f"動態連結系統 OpenSSL（{linked_lib}），可隨 OS 升級（如 Ubuntu 26.04）自動受惠"
        else:
            stack_type = "independent_or_static"
            hva_offload = True
            assessment = "未連結系統 libssl/libcrypto（可能為靜態編譯或獨立加密堆疊，列為 HVA／反代卸載檢查對象）"

        results.append({
            "name": name,
            "installed": True,
            "path": bin_path,
            "version": version,
            "crypto_stack_type": stack_type,
            "hva_offload_candidate": hva_offload,
            "ldd_target": ldd_target,
            "libssl_link": libssl_line,
            "libcrypto_link": libcrypto_line,
            "ldd_note": ldd_error,
            "assessment": assessment,
        })

    return results


def is_mozilla_system_ca(path: Path) -> bool:
    """判斷是否為 /etc/ssl/certs 中指向系統 Mozilla CA 集的符號連結。"""
    try:
        resolved = str(path.resolve())
        return "/usr/share/ca-certificates/mozilla/" in resolved
    except OSError:
        return False


def is_system_ca_bundle(path: Path) -> bool:
    """判斷是否為系統自動產生的 CA 憑證匯總檔（如 /etc/ssl/certs/ca-certificates.crt）。"""
    if str(path) in SYSTEM_CA_BUNDLE_PATHS:
        return True
    try:
        return str(path.resolve()) in SYSTEM_CA_BUNDLE_PATHS
    except OSError:
        return False


def file_contains_x509_pem(path: Path) -> bool:
    """檢查檔案是否包含 X.509 PEM 憑證標頭（只讀取檔案前 64 KB 做判斷，不記錄或輸出檔案內容）。"""
    try:
        with path.open("r", encoding="utf-8", errors="ignore") as handle:
            # 僅檢查前 64 KB，避免大型 bundle 或二進位檔浪費 I/O
            chunk = handle.read(65536)
        return "-----BEGIN CERTIFICATE-----" in chunk
    except OSError:
        return False


def parse_x509_output(path_str: str, output: str) -> Dict[str, Any]:
    """解析 openssl x509 -noout -subject -issuer -dates -text 輸出。"""
    subject = ""
    issuer = ""
    not_before = ""
    not_after = ""
    sig_alg = ""
    pub_alg = ""
    key_spec = ""

    for line in output.splitlines():
        stripped = line.strip()
        if stripped.startswith("subject="):
            subject = stripped[len("subject="):].strip()
        elif stripped.startswith("issuer="):
            issuer = stripped[len("issuer="):].strip()
        elif stripped.startswith("notBefore="):
            not_before = stripped[len("notBefore="):].strip()
        elif stripped.startswith("notAfter="):
            not_after = stripped[len("notAfter="):].strip()
        elif stripped.startswith("Signature Algorithm:") and not sig_alg:
            sig_alg = stripped.split(":", 1)[1].strip()
        elif stripped.startswith("Public Key Algorithm:") and not pub_alg:
            pub_alg = stripped.split(":", 1)[1].strip()
        elif "Public-Key:" in stripped and not key_spec:
            m = re.search(r"\((\d+)\s+bit\)", stripped)
            if m:
                key_spec = f"{m.group(1)}-bit"
        elif stripped.startswith("NIST CURVE:") and not key_spec:
            key_spec = stripped.split(":", 1)[1].strip()
        elif stripped.startswith("ASN1 OID:") and not key_spec:
            key_spec = stripped.split(":", 1)[1].strip()

    combined_alg = f"{pub_alg} {key_spec}".strip()
    if not key_spec and pub_alg:
        combined_alg = pub_alg

    status, risk_note = classify_key_pqc_risk(pub_alg, key_spec, sig_alg)

    return {
        "type": "x509_certificate",
        "path": path_str,
        "subject": subject or "Unknown",
        "issuer": issuer or "Unknown",
        "not_before": not_before or "Unknown",
        "not_after": not_after or "Unknown",
        "signature_algorithm": sig_alg or "Unknown",
        "public_key_algorithm": combined_alg or "Unknown",
        "pqc_status": status,
        "risk_note": risk_note,
    }


def classify_key_pqc_risk(pub_alg: str, key_spec: str, sig_alg: str) -> Tuple[str, str]:
    """評估憑證或公鑰之傳統／弱演算法／後量子風險等級。"""
    pub_u = pub_alg.upper()
    sig_u = sig_alg.upper()

    if any(pqc in pub_u or pqc in sig_u for pqc in ("ML-DSA", "MLDSA", "SLH-DSA", "SLHDSA")):
        return "PQC_READY", "使用 NIST 後量子數位簽章演算法"

    if "SHA1" in sig_u or "MD5" in sig_u:
        return "WEAK_LEGACY_URGENT", "使用已淘汰雜湊演算法（SHA-1 / MD5），應立即汰換"

    bits_match = re.search(r"(\d+)", key_spec)
    bits = int(bits_match.group(1)) if bits_match else 0

    if "RSA" in pub_u and 0 < bits < 2048:
        return "WEAK_LEGACY_URGENT", f"RSA 金鑰長度不足（{bits}-bit < 2048-bit），應立即升級"

    if any(k in pub_u for k in ("RSA", "EC", "ECDSA", "ED25519", "DSA")):
        return "QUANTUM_VULNERABLE_CLASSICAL", "傳統非對稱演算法（易受量子 Shor 演算法威脅，須納入 2031 數位簽章遷移清單）"

    return "REVIEW_REQUIRED", "無法自動判定演算法強度，請人工複核"


def collect_local_certificates(max_certs: int) -> Dict[str, Any]:
    """維度 4：掃描本機非系統 CA 憑證與 SSH 主機公鑰。"""
    openssl_bin = shutil.which("openssl")
    ssh_keygen_bin = shutil.which("ssh-keygen")

    x509_candidates: List[Path] = []
    seen_real_paths = set()
    skipped_mozilla_ca = 0
    skipped_ca_bundles: List[str] = []
    unreadable_paths: List[str] = []

    # 1. /etc/ssl/certs（排除大量預設 Mozilla 根憑證與系統 CA 匯總檔，保留本機/自訂/snakeoil 憑證）
    ssl_certs_dir = Path("/etc/ssl/certs")
    if ssl_certs_dir.is_dir():
        try:
            for entry in sorted(ssl_certs_dir.iterdir()):
                if entry.suffix.lower() not in {".pem", ".crt", ".cer"}:
                    continue
                if is_system_ca_bundle(entry):
                    skipped_mozilla_ca += 1
                    skipped_ca_bundles.append(str(entry))
                    continue
                if entry.is_symlink() and is_mozilla_system_ca(entry):
                    skipped_mozilla_ca += 1
                    continue
                try:
                    real = str(entry.resolve())
                except OSError:
                    real = str(entry)
                if real in seen_real_paths:
                    continue
                if entry.is_file() and file_contains_x509_pem(entry):
                    seen_real_paths.add(real)
                    x509_candidates.append(entry)
        except PermissionError:
            unreadable_paths.append(str(ssl_certs_dir))

    # 2. 其他自訂憑證常見路徑
    custom_dirs = [
        Path("/usr/local/share/ca-certificates"),
        Path("/etc/nginx"),
        Path("/etc/letsencrypt/live"),
        Path("/etc/ssl/private"),
    ]
    for base_dir in custom_dirs:
        if not base_dir.is_dir():
            continue
        try:
            for root, _, files in os.walk(base_dir):
                for fname in sorted(files):
                    fpath = Path(root) / fname
                    if fpath.suffix.lower() not in {".pem", ".crt", ".cer"}:
                        continue
                    if is_system_ca_bundle(fpath):
                        skipped_mozilla_ca += 1
                        skipped_ca_bundles.append(str(fpath))
                        continue
                    try:
                        if not os.access(fpath, os.R_OK):
                            unreadable_paths.append(str(fpath))
                            continue
                        real = str(fpath.resolve())
                    except OSError:
                        continue
                    if real in seen_real_paths:
                        continue
                    if fpath.is_file() and file_contains_x509_pem(fpath):
                        seen_real_paths.add(real)
                        x509_candidates.append(fpath)
        except PermissionError:
            unreadable_paths.append(str(base_dir))

    truncated = len(x509_candidates) > max_certs
    selected_x509 = x509_candidates[:max_certs]

    x509_records: List[Dict[str, Any]] = []
    if openssl_bin:
        for cert_path in selected_x509:
            rc, out, _ = run_cmd([
                openssl_bin,
                "x509",
                "-in",
                str(cert_path),
                "-noout",
                "-subject",
                "-issuer",
                "-dates",
                "-text",
            ])
            if rc == 0 and out.strip():
                x509_records.append(parse_x509_output(str(cert_path), out))

    # 3. /etc/ssh/ssh_host_*_key.pub
    ssh_host_keys: List[Dict[str, Any]] = []
    ssh_pub_files = sorted(glob.glob("/etc/ssh/ssh_host_*_key.pub"))
    if ssh_keygen_bin:
        for pub_path in ssh_pub_files:
            rc, out, _ = run_cmd([ssh_keygen_bin, "-lf", pub_path])
            if rc == 0 and out.strip():
                line = out.strip().splitlines()[0]
                # 典型格式：256 SHA256:xxxx root@host (ED25519)
                m = re.match(r"^(\d+)\s+(\S+)\s+(.*?)\s+\(([^)]+)\)$", line)
                if m:
                    bits, fp, comment, ktype = m.groups()
                else:
                    bits, fp, comment, ktype = "Unknown", line, "", "Unknown"
                status, risk_note = classify_key_pqc_risk(ktype, f"{bits}-bit", ktype)
                ssh_host_keys.append({
                    "type": "ssh_host_key",
                    "path": pub_path,
                    "key_bits": bits,
                    "key_type": ktype,
                    "fingerprint": fp,
                    "comment": comment,
                    "pqc_status": status,
                    "risk_note": risk_note,
                })

    return {
        "max_certs_limit": max_certs,
        "truncated": truncated,
        "skipped_mozilla_system_ca_count": skipped_mozilla_ca,
        "skipped_system_ca_bundles": skipped_ca_bundles,
        "unreadable_paths": unreadable_paths[:20],
        "x509_certificates": x509_records,
        "ssh_host_keys": ssh_host_keys,
    }


def collect_listening_tcp_ports() -> Dict[str, Any]:
    """維度 5a：使用 ss -tlnp 列出本機監聽中的 TCP 埠位。"""
    ss_bin = shutil.which("ss")
    if not ss_bin:
        return {"available": False, "error": "ss command not found", "listeners": []}

    rc, out, err = run_cmd([ss_bin, "-tlnp"])
    if rc != 0:
        rc, out, err = run_cmd([ss_bin, "-tln"])

    listeners: List[Dict[str, Any]] = []
    lines = out.splitlines()
    for line in lines[1:]:
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 5)
        if len(parts) < 5:
            continue
        state = parts[0]
        local_addr = parts[3]
        process_info = parts[5] if len(parts) >= 6 else ""

        port: Optional[int] = None
        if ":" in local_addr:
            port_str = local_addr.rsplit(":", 1)[-1]
            if port_str.isdigit():
                port = int(port_str)

        listeners.append({
            "state": state,
            "local_address": local_addr,
            "port": port,
            "process": process_info or "N/A (需 root 權限或無程序資訊)",
        })

    return {
        "available": True,
        "count": len(listeners),
        "listeners": listeners,
        "note": err.strip() if err.strip() else "",
    }


def _extract_testssl_items(node: Any, out: List[Dict[str, Any]]) -> None:
    """遞迴擷取 testssl JSON 中具備 id 與 finding/severity 欄位的檢測項目。"""
    if isinstance(node, list):
        for elem in node:
            _extract_testssl_items(elem, out)
    elif isinstance(node, dict):
        if "id" in node and ("finding" in node or "severity" in node):
            out.append(node)
        else:
            for val in node.values():
                if isinstance(val, (list, dict)):
                    _extract_testssl_items(val, out)


def parse_testssl_json(raw_text: str) -> List[Dict[str, Any]]:
    """解析 testssl --jsonfile 輸出（相容平面陣列、scanResult 巢狀物件與未正常收尾 JSON）。"""
    text = raw_text.strip()
    if not text:
        return []

    parsed: Any = None
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError:
        repaired = text.rstrip().rstrip(",")
        if repaired.startswith("[") and not repaired.endswith("]"):
            try:
                parsed = json.loads(repaired + "]")
            except json.JSONDecodeError:
                parsed = None

    items: List[Dict[str, Any]] = []
    if parsed is not None:
        _extract_testssl_items(parsed, items)
        return items

    decoder = json.JSONDecoder()
    idx = 0
    length = len(text)
    while idx < length:
        brace_pos = text.find("{", idx)
        if brace_pos == -1:
            break
        try:
            obj, end_idx = decoder.raw_decode(text, brace_pos)
            _extract_testssl_items(obj, items)
            idx = end_idx
        except json.JSONDecodeError:
            idx = brace_pos + 1
    return items


def probe_local_tls_ports(ports: List[int]) -> Dict[str, Any]:
    """維度 5b：對指定本機 TCP 埠位執行 TLS 探測（優先使用 testssl / nmap）。"""
    testssl_bin = shutil.which("testssl") or shutil.which("testssl.sh")
    nmap_bin = shutil.which("nmap")
    openssl_bin = shutil.which("openssl")

    probes: List[Dict[str, Any]] = []
    for port in ports:
        entry: Dict[str, Any] = {
            "target": f"127.0.0.1:{port}",
            "port": port,
            "nmap": None,
            "testssl": None,
            "python_tls_fallback": None,
        }

        if nmap_bin:
            rc_n, out_n, err_n = run_cmd(
                [nmap_bin, "--script", "ssl-enum-ciphers", "-p", str(port), "127.0.0.1"],
                timeout=45,
            )
            protocols = re.findall(r"(TLSv\d\.\d|SSLv\d)", out_n)
            entry["nmap"] = {
                "executed": True,
                "returncode": rc_n,
                "detected_protocols": sorted(set(protocols)),
                "raw_excerpt": (out_n or err_n).strip()[:1500],
            }
        else:
            entry["nmap"] = {"executed": False, "reason": "nmap 未安裝（可透過 sudo apt-get install -y nmap 安裝）"}

        if testssl_bin:
            with tempfile.NamedTemporaryFile(suffix=".json", delete=False) as tf:
                json_tmp = tf.name
            try:
                # 刪除空暫存檔，讓 testssl 自行建立寫入
                os.unlink(json_tmp)
                testssl_flags = ["-p", "-S", "-P", "--quiet", "--warnings", "off"]
                rc_t, out_t, err_t = run_cmd(
                    [testssl_bin, *testssl_flags, "--jsonfile", json_tmp, f"127.0.0.1:{port}"],
                    timeout=60,
                )
                findings: List[Dict[str, Any]] = []
                fallback_findings: List[Dict[str, Any]] = []
                if os.path.isfile(json_tmp):
                    try:
                        raw_json = Path(json_tmp).read_text(encoding="utf-8", errors="replace")
                        for item in parse_testssl_json(raw_json):
                            item_id = str(item.get("id", ""))
                            item_id_l = item_id.lower()
                            record = {
                                "id": item.get("id"),
                                "severity": item.get("severity"),
                                "finding": item.get("finding"),
                            }
                            if any(tok in item_id_l for tok in KEY_TESTSSL_ID_TOKENS):
                                findings.append(record)
                            elif item_id_l not in {"service", "scantime", "scan_time"} and item.get("finding"):
                                fallback_findings.append(record)
                    except OSError:
                        pass
                if not findings and fallback_findings:
                    findings = fallback_findings
                entry["testssl"] = {
                    "executed": True,
                    "binary": testssl_bin,
                    "args": testssl_flags,
                    "returncode": rc_t,
                    "key_findings_count": len(findings),
                    "key_findings": findings[:30],
                    "stderr_excerpt": err_t.strip()[:400] if err_t.strip() else "",
                    "stdout_excerpt": out_t.strip()[:600] if not findings and out_t.strip() else "",
                }
            finally:
                if os.path.exists(json_tmp):
                    try:
                        os.unlink(json_tmp)
                    except OSError:
                        pass
        else:
            entry["testssl"] = {"executed": False, "reason": "testssl 未安裝（可透過 sudo apt-get install -y testssl.sh 安裝）"}

        # 若兩者皆未安裝，至少用 Python 標準庫 ssl 進行一次基本 TLS 交涉確認
        if not nmap_bin and not testssl_bin:
            fallback_info: Dict[str, Any] = {"executed": True}
            try:
                ctx = ssl.create_default_context()
                ctx.check_hostname = False
                ctx.verify_mode = ssl.CERT_NONE
                with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
                    with ctx.wrap_socket(sock, server_hostname="localhost") as ssock:
                        fallback_info["negotiated_protocol"] = ssock.version()
                        fallback_info["negotiated_cipher"] = ssock.cipher()
            except OSError as exc:
                fallback_info["error"] = str(exc)
            entry["python_tls_fallback"] = fallback_info

        # 若系統 OpenSSL 支援，順便測試本地端點是否接受 X25519MLKEM768（非侵入性）
        if openssl_bin:
            rc_s, out_s, _ = run_cmd(
                [openssl_bin, "s_client", "-connect", f"127.0.0.1:{port}", "-groups", "X25519MLKEM768", "-brief"],
                timeout=8,
            )
            if rc_s == 0:
                entry["openssl_pqc_probe_excerpt"] = out_s.strip()[:500]

        probes.append(entry)

    return {
        "testssl_installed": bool(testssl_bin),
        "nmap_installed": bool(nmap_bin),
        "scanned_ports": ports,
        "results": probes,
    }


def build_summary(report: Dict[str, Any]) -> Dict[str, Any]:
    """彙整高風險項目、HVA 反代卸載建議與整體 CBOM 摘要。"""
    baseline = report["system_baseline"]
    pqc = baseline["pqc_support"]
    binaries = report["binaries_and_runtimes"]
    certs = report["certificates"]

    hva_targets = [b["name"] for b in binaries if b.get("installed") and b.get("hva_offload_candidate")]
    dynamic_targets = [b["name"] for b in binaries if b.get("installed") and not b.get("hva_offload_candidate")]

    all_keys = certs["x509_certificates"] + certs["ssh_host_keys"]
    weak_keys = [k["path"] for k in all_keys if k.get("pqc_status") == "WEAK_LEGACY_URGENT"]
    classical_keys = [k["path"] for k in all_keys if k.get("pqc_status") == "QUANTUM_VULNERABLE_CLASSICAL"]
    pqc_keys = [k["path"] for k in all_keys if k.get("pqc_status") == "PQC_READY"]

    recommendations: List[str] = []
    if not (pqc["ml_kem"] and pqc["ml_dsa"]):
        recommendations.append(
            "系統 OpenSSL 尚未原生支援 ML-KEM / ML-DSA（常見於 Ubuntu 24.04 LTS），建議評估升級至 Ubuntu 26.04 LTS 或以 26.04 Nginx 作為邊界反向代理卸載。"
        )
    if hva_targets:
        recommendations.append(
            f"偵測到獨立加密堆疊執行環境（{', '.join(hva_targets)}），不會因系統 libssl 升級自動取得 PQC，請列為 HVA 優先檢查或前端反代卸載對象。"
        )
    if weak_keys:
        recommendations.append(
            f"發現弱演算法憑證／金鑰（{len(weak_keys)} 筆），請優先汰換 SHA-1 或小於 2048-bit 的金鑰。"
        )
    if classical_keys:
        recommendations.append(
            f"共盤點到 {len(classical_keys)} 筆傳統非對稱憑證／主機公鑰（RSA / ECDSA / Ed25519），須納入 2031 數位簽章遷移清單。"
        )

    return {
        "os_native_pqc_ready": bool(pqc["ml_kem"] and pqc["ml_dsa"]),
        "installed_packages_count": report["packages"].get("count", 0),
        "dynamic_openssl_binaries": dynamic_targets,
        "hva_independent_stack_binaries": hva_targets,
        "x509_scanned_count": len(certs["x509_certificates"]),
        "ssh_host_keys_count": len(certs["ssh_host_keys"]),
        "weak_legacy_keys_count": len(weak_keys),
        "classical_keys_count": len(classical_keys),
        "pqc_ready_keys_count": len(pqc_keys),
        "tcp_listeners_count": report["network_endpoints"]["listening_tcp"].get("count", 0),
        "recommendations": recommendations,
    }


def print_human_summary(report: Dict[str, Any], output_path: str) -> None:
    """輸出人類可讀的終端盤點摘要。"""
    base = report["system_baseline"]
    pqc = base["pqc_support"]
    pkgs = report["packages"]
    bins = report["binaries_and_runtimes"]
    certs = report["certificates"]
    net = report["network_endpoints"]
    summary = report["summary"]

    print("=" * 68)
    print(" Ubuntu PQC CBOM Inventory Scan (Cryptographic Bill of Materials)")
    print("=" * 68)
    print(f"主機名稱：{base['hostname']} | 時間：{report['metadata']['generated_at_utc']}")

    print("\n=== 1. 系統與 OpenSSL 基線 ===")
    print(f"[INFO] 作業系統：{base['pretty_name']} (VERSION_ID={base['version_id']}, Kernel={base['kernel']})")
    print(f"[INFO] OpenSSL：{base['openssl_version']}")
    print(f"[{'PASS' if pqc['ml_kem'] else 'WARN'}] ML-KEM 支援：{'是' if pqc['ml_kem'] else '否'} | X25519MLKEM768：{'是' if pqc['x25519_mlkem768'] else '否'}")
    print(f"[{'PASS' if pqc['ml_dsa'] else 'WARN'}] ML-DSA 支援：{'是' if pqc['ml_dsa'] else '否'} | SLH-DSA：{'是 (' + str(pqc['slh_dsa_variant_count']) + ' 變體)' if pqc['slh_dsa'] else '否'}")

    print("\n=== 2. 密碼學相關套件（dpkg-query） ===")
    if pkgs.get("available"):
        print(f"[INFO] 共偵測到 {pkgs.get('count', 0)} 個已安裝關鍵套件：")
        for pkg in pkgs.get("packages", []):
            print(f"  - {pkg['name']:<26} {pkg['version']:<34} [{pkg['category']}]")
    else:
        print(f"[WARN] 無法執行 dpkg-query：{pkgs.get('error', 'Unknown')}")

    print("\n=== 3. 二進位與執行環境依賴（which + ldd） ===")
    for item in bins:
        if not item["installed"]:
            print(f"  - {item['name']:<8} : 未安裝")
            continue
        tag = "[RISK/HVA]" if item["hva_offload_candidate"] else "[PASS/LIBSSL]"
        print(f"  {tag} {item['name']:<8} ({item['path']})")
        print(f"             版本：{item['version']}")
        print(f"             判定：{item['assessment']}")

    print("\n=== 4. 本機憑證與 SSH 主機金鑰盤點 ===")
    bundle_note = ""
    if certs.get("skipped_system_ca_bundles"):
        bundle_note = f"，含系統 CA 匯總檔：{', '.join(certs['skipped_system_ca_bundles'])}"
    print(f"[INFO] 已略過預設系統 Mozilla CA 連結／匯總檔：{certs['skipped_mozilla_system_ca_count']} 筆{bundle_note}（掃描上限：{certs['max_certs_limit']}）")
    if certs["x509_certificates"]:
        for cert in certs["x509_certificates"]:
            print(f"  - [X.509] {cert['path']}")
            print(f"            Subject : {cert['subject']}")
            print(f"            PubKey  : {cert['public_key_algorithm']} | SigAlg: {cert['signature_algorithm']}")
            print(f"            效期    : {cert['not_before']} -> {cert['not_after']}")
            print(f"            狀態    : {cert['pqc_status']}")
    else:
        print("  [INFO] 指定自訂路徑未發現額外可讀取的 X.509 憑證檔。")

    if certs["ssh_host_keys"]:
        for key in certs["ssh_host_keys"]:
            print(f"  - [SSH  ] {key['path']} -> {key['key_type']} ({key['key_bits']}-bit) [{key['pqc_status']}]")
    else:
        print("  [INFO] /etc/ssh 未發現 ssh_host_*_key.pub 檔案。")

    if certs["unreadable_paths"]:
        print(f"  [WARN] 權限不足無法讀取之路徑數量：{len(certs['unreadable_paths'])}（建議以 sudo 執行取得完整私密目錄盤點）")

    print("\n=== 5. 網路端點監聽與 TLS 探測（ss / nmap / testssl） ===")
    listeners = net["listening_tcp"].get("listeners", [])
    print(f"[INFO] 監聽中 TCP 埠位數量：{len(listeners)}")
    for ls in listeners[:20]:
        print(f"  - {ls['local_address']:<28} (port={ls['port']}) | {ls['process']}")

    tls_probe = net["tls_probe"]
    print(f"[INFO] 端點掃描工具可用性：testssl={'已安裝' if tls_probe['testssl_installed'] else '未安裝 (testssl.sh)'} | nmap={'已安裝' if tls_probe['nmap_installed'] else '未安裝'}")
    if tls_probe["scanned_ports"]:
        for res in tls_probe["results"]:
            print(f"  - 探測目標 {res['target']}：")
            if res["nmap"] and res["nmap"].get("executed"):
                print(f"    * nmap 偵測協定：{', '.join(res['nmap'].get('detected_protocols', [])) or '無/未偵測到 TLS'}")
            if res["testssl"] and res["testssl"].get("executed"):
                t_res = res["testssl"]
                print(f"    * testssl 關鍵項目數：{t_res.get('key_findings_count', 0)}")
                for item in t_res.get("key_findings", []):
                    print(f"      - [{item.get('severity', 'INFO')}] {item.get('id')}: {item.get('finding')}")
                if t_res.get("returncode", 0) != 0 and t_res.get("stderr_excerpt"):
                    print(f"      [WARN] testssl 結束碼 {t_res['returncode']}：{t_res['stderr_excerpt']}")
            if res["python_tls_fallback"]:
                fb = res["python_tls_fallback"]
                print(f"    * Python TLS 探測：{fb.get('negotiated_protocol')} / {fb.get('negotiated_cipher') or fb.get('error')}")
    else:
        print("  [TIP] 若要針對本機監聽埠位執行深層 TLS 探測，可安裝 testssl.sh / nmap 後加上 --scan-local-tls <port>。")

    print("\n=== CBOM 總結與建議 ===")
    for rec in summary["recommendations"]:
        print(f"  * {rec}")
    print(f"\n[DONE] 結構化 JSON CBOM 報告已寫入：{output_path}")


def parse_ports(port_args: Optional[List[str]]) -> List[int]:
    """解析 --scan-local-tls 傳入的埠號清單。"""
    if not port_args:
        return []
    ports: List[int] = []
    for raw in port_args:
        for token in raw.split(","):
            token = token.strip()
            if not token:
                continue
            if not token.isdigit():
                raise ValueError(f"無效的埠號：{token}")
            port = int(token)
            if not (1 <= port <= 65535):
                raise ValueError(f"埠號超出範圍 (1-65535)：{port}")
            if port not in ports:
                ports.append(port)
    return ports


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Ubuntu PQC CBOM (Cryptographic Bill of Materials) 自動化盤點腳本"
    )
    parser.add_argument(
        "-o",
        "--output",
        default=DEFAULT_OUTPUT_PATH,
        help=f"JSON CBOM 報告輸出路徑（預設：{DEFAULT_OUTPUT_PATH}）",
    )
    parser.add_argument(
        "--max-certs",
        type=int,
        default=DEFAULT_MAX_CERTS,
        help=f"自訂憑證掃描數量上限（預設：{DEFAULT_MAX_CERTS}）",
    )
    parser.add_argument(
        "--scan-local-tls",
        nargs="+",
        metavar="PORT",
        help="選擇性針對本機監聽中的 TLS 埠位執行端點探測（例如：--scan-local-tls 443 8443）",
    )
    args = parser.parse_args()

    try:
        scan_ports = parse_ports(args.scan_local_tls)
    except ValueError as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 2

    testssl_bin = shutil.which("testssl") or shutil.which("testssl.sh")
    nmap_bin = shutil.which("nmap")

    system_baseline = collect_system_baseline()
    packages = collect_crypto_packages()
    binaries = collect_binaries_and_runtimes()
    certs = collect_local_certificates(max_certs=max(1, args.max_certs))
    listening_tcp = collect_listening_tcp_ports()

    if scan_ports:
        tls_probe = probe_local_tls_ports(scan_ports)
    else:
        tls_probe = {
            "testssl_installed": bool(testssl_bin),
            "nmap_installed": bool(nmap_bin),
            "scanned_ports": [],
            "results": [],
        }

    report: Dict[str, Any] = {
        "metadata": {
            "schema": "ubuntu-pqc-cbom/v1",
            "aligned_compliance": ["OMB M-26-15", "NIST FIPS 203/204/205", "NSA CNSA 2.0"],
            "generated_at_utc": datetime.now(timezone.utc).isoformat(),
            "script": "02_cbom_scan.py",
        },
        "system_baseline": system_baseline,
        "packages": packages,
        "binaries_and_runtimes": binaries,
        "certificates": certs,
        "network_endpoints": {
            "listening_tcp": listening_tcp,
            "tls_probe": tls_probe,
        },
    }
    report["summary"] = build_summary(report)

    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    print_human_summary(report, str(out_path))
    return 0


if __name__ == "__main__":
    sys.exit(main())
