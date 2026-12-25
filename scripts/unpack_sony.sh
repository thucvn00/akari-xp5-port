#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# scripts/unpack_sony.sh
# Safely unpack Sony .ftf / .sin / Android sparse .ext4 images for:
#   - Base  : Xperia XZ2 (akari / H8216 / SOV37 - Android 10 Tama)
#   - Source: Xperia 5   (bahamut / J8210       - Android 11 Kumano)
# Also extracts GPT partition limits from partition-image-LUN0*.sin.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${ROOT_DIR}/config/port.env"

DRY_RUN=0
UNPACK_XP5_VENDOR_REF=0
FTF_XZ2=""
FTF_XP5=""

usage() {
  cat <<'EOF'
Usage: scripts/unpack_sony.sh [OPTIONS]

Options:
  --dry-run                Validate inputs/tools and print actions without writing images
  --ftf-xz2 <path.ftf>     Optional: extract XZ2 .ftf archive before unpacking .sin files
  --ftf-xp5 <path.ftf>     Optional: extract XP5 .ftf archive before unpacking .sin files
  --xp5-vendor-ref         Also unpack XP5 vendor.sin ONLY as read-only reference for diffing
  -h, --help               Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --ftf-xz2) FTF_XZ2="${2:?Missing path for --ftf-xz2}"; shift 2 ;;
    --ftf-xp5) FTF_XP5="${2:?Missing path for --ftf-xp5}"; shift 2 ;;
    --xp5-vendor-ref) UNPACK_XP5_VENDOR_REF=1; shift ;;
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

LOG_PATH="${ROOT_DIR}/${LOG_DIR}"
mkdir -p "${LOG_PATH}"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
LOG_FILE="${LOG_PATH}/unpack_sony_${TIMESTAMP}.log"
exec > >(tee -a "${LOG_FILE}") 2>&1

log()  { echo "[$(date +%H:%M:%S)] [INFO]  $*"; }
warn() { echo "[$(date +%H:%M:%S)] [WARN]  $*"; }
err()  { echo "[$(date +%H:%M:%S)] [ERROR] $*" >&2; }

run_cmd() {
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] $*"
  else
    log "[EXEC] $*"
    "$@"
  fi
}

check_tools() {
  local missing=()
  local required=(unsin)
  if [[ -n "${FTF_XZ2}" || -n "${FTF_XP5}" ]]; then
    required+=(unzip)
  fi

  for t in "${required[@]}"; do
    if ! command -v "${t}" >/dev/null 2>&1; then
      missing+=("${t}")
    fi
  done

  if ! command -v simg2img >/dev/null 2>&1; then
    warn "Optional tool 'simg2img' not found in PATH. Sparse Android ext4 images cannot be converted to raw ext4 without it (install android-sdk-libsparse-utils / simg2img)."
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    warn "Optional tool 'python3' not found in PATH. Automatic GPT parsing from LUN0 .sin will be skipped."
  fi

  if [[ "${#missing[@]}" -gt 0 ]]; then
    err "Missing required tools in PATH: ${missing[*]}"
    err "Ensure 'unsin' (Sony SIN unpacker) is installed and available in PATH before running."
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      exit 2
    else
      warn "[DRY-RUN] Continuing validation despite missing tool(s)."
    fi
  fi
}

is_android_sparse() {
  local file="$1"
  [[ -f "${file}" ]] || return 1
  local magic
  magic="$(od -An -tx1 -N4 "${file}" 2>/dev/null | tr -d ' \n')"
  [[ "${magic}" == "3aff26ed" ]]
}

unpack_ftf_if_given() {
  local ftf_file="$1"
  local dest_dir="$2"
  [[ -z "${ftf_file}" ]] && return 0
  if [[ ! -f "${ftf_file}" ]]; then
    err "FTF file not found: ${ftf_file}"
    exit 1
  fi
  log "Extracting FTF archive '${ftf_file}' -> '${dest_dir}'"
  run_cmd mkdir -p "${dest_dir}"
  run_cmd unzip -o "${ftf_file}" -d "${dest_dir}"
}

find_sin() {
  local fw_dir="$1"
  local prefix="$2"
  local match
  match="$(find "${fw_dir}" -maxdepth 2 -type f -name "${prefix}_*.sin" ! -name "${prefix}_other_*.sin" | sort | head -n 1 || true)"
  echo "${match}"
}

unpack_single_sin() {
  local sin_path="$1"
  local out_dir="$2"
  local out_name="$3"

  if [[ -z "${sin_path}" || ! -f "${sin_path}" ]]; then
    err "Expected SIN file missing for '${out_name}' (looked for: ${sin_path:-<none>})"
    return 1
  fi

  log "Preparing ${out_name}: ${sin_path}"
  run_cmd mkdir -p "${out_dir}"
  if unsin --help 2>&1 | grep -q -- '--out-stem'; then
    run_cmd unsin --out-stem "${out_dir}/${out_name}" "${sin_path}"
  else
    local base_copy="${out_dir}/${out_name}.sin"
    run_cmd cp -f "${sin_path}" "${base_copy}"
    run_cmd unsin "${base_copy}"
    [[ "${DRY_RUN}" -eq 0 ]] && rm -f "${base_copy}"
  fi

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would detect unpacked output (${out_dir}/${out_name}.ext4|.img|.bin) and convert sparse -> raw if needed."
    return 0
  fi
  local unpacked=""
  for ext in ext4 img elf bin; do
    if [[ -f "${out_dir}/${out_name}.${ext}" ]]; then
      unpacked="${out_dir}/${out_name}.${ext}"
      break
    fi
  done

  if [[ -z "${unpacked}" ]]; then
    err "unsin did not produce an expected output for ${out_name} in ${out_dir}"
    return 1
  fi

  local final_img="${out_dir}/${out_name}.img"
  if is_android_sparse "${unpacked}"; then
    if ! command -v simg2img >/dev/null 2>&1; then
      err "Image '${unpacked}' is Android sparse format (0xED26FF3A) but 'simg2img' is not installed."
      return 1
    fi
    log "Converting sparse image '${unpacked}' -> raw '${final_img}'"
    simg2img "${unpacked}" "${final_img}"
    rm -f "${unpacked}"
  else
    if [[ "${unpacked}" != "${final_img}" ]]; then
      mv -f "${unpacked}" "${final_img}"
    fi
  fi

  local sz
  sz="$(stat -c%s "${final_img}")"
  log "Ready: ${final_img} (${sz} bytes / $((sz / 1048576)) MiB)"
}

parse_gpt_summary() {
  local xz2_lun0="$1"
  local xp5_lun0="$2"
  local summary_out="${ROOT_DIR}/${WORK_DIR}/gpt_summary.env"

  if ! command -v python3 >/dev/null 2>&1; then
    warn "Skipping GPT LUN0 parse (python3 unavailable)."
    return 0
  fi

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would parse GPT from '${xz2_lun0}' and '${xp5_lun0}' into '${summary_out}'."
    return 0
  fi

  mkdir -p "$(dirname "${summary_out}")"
  python3 - "${xz2_lun0}" "${xp5_lun0}" "${summary_out}" <<'PYEOF'
import sys, tarfile, gzip, struct

def parse_lun0_sin(path):
    res = {}
    with tarfile.open(path, 'r') as tf:
        for m in tf.getmembers():
            if m.name.endswith('.cms') or m.size < 4096:
                continue
            data = tf.extractfile(m).read()
            if data[:2] == b'\x1f\x8b':
                data = gzip.decompress(data)
            idx = data.find(b'EFI PART')
            if idx == -1:
                continue
            bs = 512 if idx == 512 else 4096
            entry_lba, num_entries, entry_size = struct.unpack_from('<QII', data, idx + 72)
            start = entry_lba * bs
            if start > len(data):
                start = idx + bs
            for i in range(num_entries):
                off = start + i * entry_size
                if off + 128 > len(data):
                    break
                ent = data[off:off + 128]
                if ent[:16] == b'\x00' * 16:
                    continue
                first_lba, last_lba = struct.unpack_from('<QQ', ent, 32)
                name = ent[56:128].decode('utf-16le', errors='ignore').rstrip('\x00')
                res[name] = (last_lba - first_lba + 1) * bs
    return res

xz2_sin, xp5_sin, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
xz2 = parse_lun0_sin(xz2_sin)
xp5 = parse_lun0_sin(xp5_sin)

with open(out_path, 'w', encoding='utf-8') as f:
    f.write("# Auto-generated from Sony LUN0 GPT SIN images\n")
    for k in ('system_a', 'vendor_a', 'oem_a', 'boot_a', 'dtbo_a', 'vbmeta_a'):
        if k in xz2:
            f.write(f"XZ2_GPT_{k.upper()}_BYTES={xz2[k]}\n")
        if k in xp5:
            f.write(f"XP5_GPT_{k.upper()}_BYTES={xp5[k]}\n")

print(f"[INFO] Wrote GPT summary to {out_path}")
for label, d in (('XZ2', xz2), ('XP5', xp5)):
    sys_b = d.get('system_a', 0)
    oem_b = d.get('oem_a', 0)
    ven_b = d.get('vendor_a', 0)
    print(f"[INFO] {label} GPT: system_a={sys_b} ({sys_b/1048576:.2f} MiB), vendor_a={ven_b} ({ven_b/1048576:.2f} MiB), oem_a={oem_b} ({oem_b/1048576:.2f} MiB)")
PYEOF
}

main() {
  log "=== Sony Firmware Unpacker (${TARGET_CODENAME}/${VARIANT} <- ${SOURCE_MODEL}) ==="
  log "Log file: ${LOG_FILE}"
  [[ "${DRY_RUN}" -eq 1 ]] && log "Running in DRY-RUN mode (no images will be modified)."

  check_tools

  local xz2_dir="${ROOT_DIR}/${XZ2_FW_DIR}"
  local xp5_dir="${ROOT_DIR}/${XP5_FW_DIR}"
  local work_xz2="${ROOT_DIR}/${WORK_DIR}/unpacked/xz2"
  local work_xp5="${ROOT_DIR}/${WORK_DIR}/unpacked/xp5"

  unpack_ftf_if_given "${FTF_XZ2}" "${xz2_dir}"
  unpack_ftf_if_given "${FTF_XP5}" "${xp5_dir}"

  if [[ ! -d "${xz2_dir}" ]]; then
    err "XZ2 firmware directory missing: ${xz2_dir}"
    exit 1
  fi
  if [[ ! -d "${xp5_dir}" ]]; then
    err "Xperia 5 firmware directory missing: ${xp5_dir}"
    exit 1
  fi

  log "--- Unpacking Base XZ2 (${VARIANT} / Android 10 Tama) ---"
  for part in system vendor oem boot dtbo vbmeta; do
    local sin_file
    sin_file="$(find_sin "${xz2_dir}" "${part}")"
    unpack_single_sin "${sin_file}" "${work_xz2}" "${part}"
  done

  log "--- Unpacking Source Xperia 5 (${SOURCE_MODEL} / Android 11 Kumano) ---"
  log "SAFETY: Only unpacking 'system' (for porting) and 'oem' (for diff/audit ONLY; NEVER flash XP5 oem/vendor/boot to XZ2!)."
  for part in system oem; do
    local sin_file
    sin_file="$(find_sin "${xp5_dir}" "${part}")"
    unpack_single_sin "${sin_file}" "${work_xp5}" "${part}"
  done

  if [[ "${UNPACK_XP5_VENDOR_REF}" -eq 1 ]]; then
    warn "Unpacking XP5 vendor.sin into read-only reference folder ONLY (DO NOT FLASH)."
    local xp5_vendor_sin
    xp5_vendor_sin="$(find_sin "${xp5_dir}" "vendor")"
    unpack_single_sin "${xp5_vendor_sin}" "${work_xp5}/ref_do_not_flash" "vendor"
  fi

  local xz2_lun0 xp5_lun0
  xz2_lun0="$(find_sin "${xz2_dir}" "partition-image-LUN0")"
  xp5_lun0="$(find_sin "${xp5_dir}" "partition-image-LUN0")"
  if [[ -n "${xz2_lun0}" && -n "${xp5_lun0}" ]]; then
    parse_gpt_summary "${xz2_lun0}" "${xp5_lun0}"
  else
    warn "Could not locate both LUN0 partition SIN files (xz2='${xz2_lun0}', xp5='${xp5_lun0}')."
  fi

  log "=== Unpack step finished successfully ==="
}

main "$@"
