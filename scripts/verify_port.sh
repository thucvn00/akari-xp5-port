#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# scripts/verify_port.sh
# Pre-flash Safety & Integrity Verification Suite for out/system_ported.img:
#   1. GPT hard-limit size check (<= SYSTEM_MAX_BYTES)
#   2. Missing shared library (.so) dependency scan via readelf -d
#   3. privapp-permissions XML syntax & duplicate/conflict audit
#   4. Zero-trace check for GameEnhancer, SomcGameEnhancerService, CinemaPro
#   5. OEM mismatch protection check (ensures XZ2 oem was not overwritten)
#   6. Basic sepolicy, file_contexts, VoLTE SELinux alignment & SELINUX_MODE audit
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${ROOT_DIR}/config/port.env"

DRY_RUN=0
TARGET_IMG=""

usage() {
  cat <<'EOF'
Usage: scripts/verify_port.sh [OPTIONS]

Options:
  --image <path.img>  Custom ported system image path (default: out/system_ported.img)
  --dry-run           Validate config, tools, and static checks without loop-mounting
  -h, --help          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --image) TARGET_IMG="${2:?Missing image path}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[ERROR] Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ ! -f "${CONFIG_FILE}" ]]; then
  echo "[ERROR] Missing config file: ${CONFIG_FILE}" >&2
  exit 1
fi
# shellcheck source=../config/port.env
source "${CONFIG_FILE}"

GPT_SUMMARY="${ROOT_DIR}/${WORK_DIR}/gpt_summary.env"
if [[ -f "${GPT_SUMMARY}" ]]; then
  # shellcheck disable=SC1090
  source "${GPT_SUMMARY}"
  if [[ -n "${XZ2_GPT_SYSTEM_A_BYTES:-}" ]]; then
    SYSTEM_MAX_BYTES="${XZ2_GPT_SYSTEM_A_BYTES}"
  fi
fi

TARGET_IMG="${TARGET_IMG:-${ROOT_DIR}/${OUT_DIR}/system_ported.img}"
LOG_PATH="${ROOT_DIR}/${LOG_DIR}"
mkdir -p "${LOG_PATH}"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
LOG_FILE="${LOG_PATH}/verify_port_${TIMESTAMP}.log"
exec > >(tee -a "${LOG_FILE}") 2>&1

PASS_CNT=0
WARN_CNT=0
FAIL_CNT=0

pass() { echo "[PASS] $*"; PASS_CNT=$((PASS_CNT + 1)); }
warn() { echo "[WARN] $*"; WARN_CNT=$((WARN_CNT + 1)); }
fail() { echo "[FAIL] $*"; FAIL_CNT=$((FAIL_CNT + 1)); }
info() { echo "[INFO] $*"; }

MNT_PORT="${ROOT_DIR}/${WORK_DIR}/mnt/verify_sys"
MNT_VEN="${ROOT_DIR}/${WORK_DIR}/mnt/verify_ven"

cleanup() {
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    return 0
  fi
  for m in "${MNT_PORT}" "${MNT_VEN}"; do
    if mountpoint -q "${m}" 2>/dev/null; then
      umount "${m}" || true
    fi
  done
}
trap cleanup EXIT

resolve_sys_root() {
  local mnt="$1"
  if [[ -d "${mnt}/system/priv-app" ]]; then
    echo "${mnt}/system"
  else
    echo "${mnt}"
  fi
}

check_oem_protection() {
  info "--- [Check 1] OEM Mismatch Guard ---"
  if [[ "${ALLOW_OEM_OVERWRITE}" != "0" ]]; then
    fail "ALLOW_OEM_OVERWRITE is non-zero (${ALLOW_OEM_OVERWRITE}) in config/port.env!"
  else
    pass "ALLOW_OEM_OVERWRITE=0 enforced."
  fi

  if [[ -f "${ROOT_DIR}/${OUT_DIR}/oem.img" ]]; then
    local out_oem_sz
    out_oem_sz="$(stat -c%s "${ROOT_DIR}/${OUT_DIR}/oem.img")"
    if (( out_oem_sz < 10485760 )); then
      fail "out/oem.img exists and is suspiciously small (${out_oem_sz} bytes) — looks like XP5 0.78MB oem! DELETE IT!"
    else
      warn "out/oem.img exists (${out_oem_sz} bytes). Ensure it is XZ2 stock oem, NOT XP5 oem."
    fi
  else
    pass "No stray XP5 oem.img in out/ (XZ2 oem partition remains protected)."
  fi
}

check_size() {
  info "--- [Check 2] GPT Hard Partition Size ---"
  if [[ ! -f "${TARGET_IMG}" ]]; then
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      warn "[DRY-RUN] Target image not built yet: ${TARGET_IMG}"
      return 0
    fi
    fail "Target image missing: ${TARGET_IMG}"
    return 0
  fi

  local sz
  sz="$(stat -c%s "${TARGET_IMG}")"
  if (( sz > SYSTEM_MAX_BYTES )); then
    fail "Image exceeds XZ2 GPT SYSTEM_MAX_BYTES: ${sz} > ${SYSTEM_MAX_BYTES}"
  else
    pass "Image size ${sz} bytes fits inside XZ2 GPT limit ${SYSTEM_MAX_BYTES} bytes (spare=$((SYSTEM_MAX_BYTES - sz)) bytes)."
  fi
}

check_forbidden_traces() {
  local mnt="$1"
  info "--- [Check 3] Forbidden Traces (GameEnhancer / SomcGameEnhancerService / CinemaPro) ---"
  local hits
  hits="$(find "${mnt}" \( -iname '*GameEnhancer*' -o -iname '*SomcGameEnhancerService*' -o -iname '*CinemaPro*' \) 2>/dev/null || true)"
  if [[ -n "${hits}" ]]; then
    fail "Forbidden bloat traces still present:"
    echo "${hits}"
  else
    pass "Zero traces of GameEnhancer, SomcGameEnhancerService, or CinemaPro found."
  fi
}

check_readelf_deps() {
  local sys_root="$1"
  local ven_mnt="$2"
  info "--- [Check 4] Shared Library (.so) Dependency Audit (readelf -d) ---"
  if ! command -v readelf >/dev/null 2>&1; then
    warn "'readelf' (binutils) not installed; skipping ELF DT_NEEDED audit."
    return 0
  fi

  # Build lookup index of available .so files across system + system_ext + product + XZ2 vendor
  local lib_index="${ROOT_DIR}/${WORK_DIR}/verify_lib_index.txt"
  : > "${lib_index}"
  for d in \
    "${sys_root}/lib64" "${sys_root}/lib" \
    "${sys_root}/system_ext/lib64" "${sys_root}/system_ext/lib" \
    "${sys_root}/product/lib64" "${sys_root}/product/lib" \
    "${sys_root}/apex" \
    "${ven_mnt}/lib64" "${ven_mnt}/lib" "${ven_mnt}/lib64/hw" "${ven_mnt}/lib/hw"; do
    [[ -d "${d}" ]] || continue
    find "${d}" -type f -name '*.so' -printf '%f\n' 2>/dev/null >> "${lib_index}" || true
  done
  sort -u -o "${lib_index}" "${lib_index}"

  local missing_count=0
  local checked=0
  # Scan critical ported/modified libraries: camera, ims/ril, audio, dvs, sony libs
  while IFS= read -r elf; do
    [[ -f "${elf}" ]] || continue
    checked=$((checked + 1))
    while IFS= read -r needed; do
      [[ -z "${needed}" ]] && continue
      if ! grep -qxF "${needed}" "${lib_index}"; then
        # APEX runtime libs (libc/libm/libdl/libart/libvndksupport) live inside compressed/flattened APEX modules
        case "${needed}" in
          libc.so|libm.so|libdl.so|liblog.so|libz.so|libstdc++.so|libandroid_runtime.so|libart.so|libnativehelper.so)
            continue ;;
        esac
        warn "Unresolved DT_NEEDED '${needed}' required by ${elf#${sys_root}/}"
        missing_count=$((missing_count + 1))
      fi
    done < <(readelf -d "${elf}" 2>/dev/null | awk -F'[][]' '/NEEDED/ {print $2}')
  done < <(find "${sys_root}/lib64" "${sys_root}/system_ext/lib64" -maxdepth 2 -type f \( -iname '*camera*' -o -iname '*ims*' -o -iname '*ril*' -o -iname '*audio*' -o -iname '*dvs*' -o -iname '*somc*' -o -iname '*semc*' \) 2>/dev/null || true)

  if (( checked == 0 )); then
    warn "No target ELF libraries matched scan pattern under ${sys_root}."
  elif (( missing_count == 0 )); then
    pass "Scanned ${checked} critical 64-bit ELF libs with 0 unresolved DT_NEEDED entries."
  else
    warn "Scanned ${checked} critical ELF libs; found ${missing_count} potentially unresolved DT_NEEDED entries (check APEX/VNDK29/30 libs before flashing)."
  fi
}

check_privapp_permissions() {
  local sys_root="$1"
  info "--- [Check 5] privapp-permissions XML Integrity & Conflict Check ---"
  if ! command -v python3 >/dev/null 2>&1; then
    warn "python3 not found; skipping privapp-permissions XML validation."
    return 0
  fi

  if python3 - "${sys_root}" <<'PYEOF'
import os, sys, xml.etree.ElementTree as ET
from collections import defaultdict

sys_root = sys.argv[1]
xml_files = []
for base in ('etc/permissions', 'product/etc/permissions', 'system_ext/etc/permissions'):
    p = os.path.join(sys_root, base)
    if os.path.isdir(p):
        for fn in os.listdir(p):
            if fn.endswith('.xml') and 'privapp' in fn.lower():
                xml_files.append(os.path.join(p, fn))

parse_errors = 0
pkg_sources = defaultdict(list)
for xf in sorted(xml_files):
    try:
        tree = ET.parse(xf)
        root = tree.getroot()
        for el in root.findall('.//privapp-permissions'):
            pkg = el.attrib.get('package', '')
            if pkg:
                pkg_sources[pkg].append(os.path.relpath(xf, sys_root))
    except Exception as ex:
        print(f"[FAIL] Malformed privapp XML: {xf} ({ex})")
        parse_errors += 1

dups = {k: v for k, v in pkg_sources.items() if len(v) > 1}
print(f"[INFO] Validated {len(xml_files)} privapp-permissions XML file(s), {len(pkg_sources)} package rule(s).")
if dups:
    print(f"[WARN] {len(dups)} package(s) declared in multiple privapp XMLs (review for conflicts):")
    for k, v in list(dups.items())[:15]:
        print(f"       - {k}: {', '.join(v)}")
if parse_errors > 0:
    sys.exit(1)
PYEOF
  then
    pass "All privapp-permissions XML files are well-formed."
  else
    fail "Malformed privapp-permissions XML detected (will cause SystemServer bootloop!)."
  fi
}

check_sepolicy_and_volte() {
  local sys_root="$1"
  info "--- [Check 6] Basic SEPolicy, File Contexts & VoLTE Context Audit ---"

  if [[ "${SELINUX_MODE}" == "permissive" ]]; then
    warn "SELINUX_MODE=permissive in config/port.env (OK for bring-up ONLY; MUST switch to enforcing for gaming anti-cheat & Play Integrity)."
  else
    pass "SELINUX_MODE=${SELINUX_MODE}."
  fi

  local fc="${sys_root}/etc/selinux/plat_file_contexts"
  local cil="${sys_root}/etc/selinux/plat_sepolicy.cil"
  if [[ -f "${fc}" && -f "${cil}" ]]; then
    pass "Core platform SELinux artifacts present (plat_file_contexts & plat_sepolicy.cil)."
  else
    fail "Missing plat_file_contexts or plat_sepolicy.cil under ${sys_root}/etc/selinux/!"
  fi

  # Check VoLTE manifest applied targets if present
  local manifest="${ROOT_DIR}/${VOLTE_MANIFEST}"
  if [[ -f "${manifest}" ]] && command -v python3 >/dev/null 2>&1; then
    python3 - "${manifest}" "${MNT_PORT}" <<'PYEOF'
import json, os, subprocess, sys
m = json.load(open(sys.argv[1], encoding='utf-8'))
mnt = sys.argv[2]
for e in m.get('entries', []):
    tgt = os.path.join(mnt, e['target'].lstrip('/'))
    if os.path.exists(tgt):
        expected = e.get('selinux_context', '')
        out = subprocess.run(['getfattr', '-n', 'security.selinux', '--only-values', tgt], capture_output=True, text=True) if os.path.exists('/usr/bin/getfattr') else None
        actual = out.stdout.strip('\x00\n') if (out and out.returncode == 0) else '<getfattr-unavailable>'
        print(f"[INFO] VoLTE target present: {e['target']} | expected={expected} | actual={actual}")
PYEOF
  fi
}

main() {
  info "=== Port Verification Suite (${TARGET_CODENAME}/${VARIANT}) ==="
  info "Target image: ${TARGET_IMG}"

  check_oem_protection
  check_size

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    info "[DRY-RUN] Skipping loop-mount deep scans (readelf, privapp-permissions, traces, sepolicy)."
  else
    if [[ "${EUID}" -ne 0 ]]; then
      fail "Deep image verification requires loop mount (run with sudo)."
      exit 2
    fi
    if [[ ! -f "${TARGET_IMG}" ]]; then
      fail "Cannot mount missing image: ${TARGET_IMG}"
      exit 1
    fi
    mkdir -p "${MNT_PORT}" "${MNT_VEN}"
    mount -o loop,ro "${TARGET_IMG}" "${MNT_PORT}"
    local ven_img="${ROOT_DIR}/${WORK_DIR}/unpacked/xz2/vendor.img"
    if [[ -f "${ven_img}" ]]; then
      mount -o loop,ro "${ven_img}" "${MNT_VEN}"
    else
      warn "XZ2 vendor.img not unpacked at ${ven_img}; readelf scan will only see system libs."
    fi

    local sys_root
    sys_root="$(resolve_sys_root "${MNT_PORT}")"
    check_forbidden_traces "${MNT_PORT}"
    check_readelf_deps "${sys_root}" "${MNT_VEN}"
    check_privapp_permissions "${sys_root}"
    check_sepolicy_and_volte "${sys_root}"
  fi

  echo "======================================================================"
  echo "VERIFY SUMMARY: PASS=${PASS_CNT} | WARN=${WARN_CNT} | FAIL=${FAIL_CNT}"
  echo "Log saved to  : ${LOG_FILE}"
  echo "======================================================================"
  (( FAIL_CNT == 0 ))
}

main "$@"
