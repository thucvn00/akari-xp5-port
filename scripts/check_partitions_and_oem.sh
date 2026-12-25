#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# scripts/check_partitions_and_oem.sh
# Barrier #1 Gatekeeper:
#   1. Measures real Xperia 5 system.img size (raw & used ext4 bytes) vs XZ2 GPT
#      hard limit (SYSTEM_MAX_BYTES = 4,227,858,432 bytes / 4032 MiB).
#   2. Computes exact surplus/deficit and estimates debloat savings.
#   3. Compares XZ2 oem (~60 MiB .sin) vs XP5 oem (~0.78 MiB .sin) and HARD BLOCKS
#      blind OEM overwrite.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${ROOT_DIR}/config/port.env"

DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: scripts/check_partitions_and_oem.sh [OPTIONS]

Options:
  --dry-run   Report planned checks and static SIN/GPT comparisons without mounting images
  -h, --help  Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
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

LOG_PATH="${ROOT_DIR}/${LOG_DIR}"
mkdir -p "${LOG_PATH}"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
LOG_FILE="${LOG_PATH}/check_partitions_and_oem_${TIMESTAMP}.log"
exec > >(tee -a "${LOG_FILE}") 2>&1

log()  { echo "[$(date +%H:%M:%S)] [INFO]  $*"; }
warn() { echo "[$(date +%H:%M:%S)] [WARN]  $*"; }
err()  { echo "[$(date +%H:%M:%S)] [ERROR] $*" >&2; }

bytes_to_mib() {
  awk -v b="$1" 'BEGIN { printf "%.2f", b / 1048576.0 }'
}

ext4_used_bytes() {
  local img="$1"
  if ! command -v dumpe2fs >/dev/null 2>&1; then
    echo "-1"
    return 0
  fi
  local info block_size block_count free_blocks
  info="$(dumpe2fs -h "${img}" 2>/dev/null || true)"
  block_size="$(awk -F: '/Block size:/ {gsub(/[^0-9]/,"",$2); print $2}' <<< "${info}")"
  block_count="$(awk -F: '/Block count:/ {gsub(/[^0-9]/,"",$2); print $2}' <<< "${info}")"
  free_blocks="$(awk -F: '/Free blocks:/ {gsub(/[^0-9]/,"",$2); print $2}' <<< "${info}")"
  if [[ -n "${block_size}" && -n "${block_count}" && -n "${free_blocks}" ]]; then
    echo $(( (block_count - free_blocks) * block_size ))
  else
    echo "-1"
  fi
}

main() {
  log "=== Barrier #1 Audit: Partition Sizes & OEM Protection ==="
  log "Target: ${TARGET_CODENAME} (${VARIANT}) | Source: ${SOURCE_MODEL}"
  log "XZ2 GPT hard ceiling (SYSTEM_MAX_BYTES): ${SYSTEM_MAX_BYTES} bytes ($(bytes_to_mib "${SYSTEM_MAX_BYTES}") MiB)"
  log "Safe target ceiling (with margin):       $((SYSTEM_MAX_BYTES - SYSTEM_SAFETY_MARGIN_BYTES)) bytes ($(bytes_to_mib $((SYSTEM_MAX_BYTES - SYSTEM_SAFETY_MARGIN_BYTES))) MiB)"

  local exit_code=0

  # --- Guard 1: Hard block dangerous config flags ---
  if [[ "${ALLOW_OEM_OVERWRITE}" != "0" ]]; then
    err "BLOCKED: ALLOW_OEM_OVERWRITE=${ALLOW_OEM_OVERWRITE} in config/port.env!"
    err "Overwriting XZ2 oem (~60 MiB carrier/VoLTE/Tama overlays) with XP5 oem (~0.78 MiB) is FORBIDDEN."
    exit 10
  fi
  if [[ "${ALLOW_CROSS_SOC_VENDOR}" != "0" ]]; then
    err "BLOCKED: ALLOW_CROSS_SOC_VENDOR=${ALLOW_CROSS_SOC_VENDOR}! Never flash sm8150 vendor/boot onto sdm845."
    exit 11
  fi

  # --- Check 1b: Live GPT verification directly from LUN0 .sin files ---
  local xz2_dir="${ROOT_DIR}/${XZ2_FW_DIR}"
  local xp5_dir="${ROOT_DIR}/${XP5_FW_DIR}"
  local xz2_lun0 xp5_lun0
  xz2_lun0="$(find "${xz2_dir}" -maxdepth 2 -type f -name 'partition-image-LUN0_*.sin' | sort | head -n 1 || true)"
  xp5_lun0="$(find "${xp5_dir}" -maxdepth 2 -type f -name 'partition-image-LUN0_*.sin' | sort | head -n 1 || true)"

  if [[ -f "${xz2_lun0}" && -f "${xp5_lun0}" ]] && command -v python3 >/dev/null 2>&1; then
    log "--- Direct LUN0 GPT Verification ---"
    python3 - "${xz2_lun0}" "${xp5_lun0}" "${SYSTEM_MAX_BYTES}" <<'PYEOF'
import sys, tarfile, gzip, struct

def parse_lun0(path):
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

xz2 = parse_lun0(sys.argv[1])
xp5 = parse_lun0(sys.argv[2])
cfg_max = int(sys.argv[3])
xz2_sys = xz2.get('system_a', 0)
xp5_sys = xp5.get('system_a', 0)
gap = xp5_sys - xz2_sys
print(f"  XZ2 GPT system_a : {xz2_sys} bytes ({xz2_sys/1048576:.2f} MiB)")
print(f"  XP5 GPT system_a : {xp5_sys} bytes ({xp5_sys/1048576:.2f} MiB)")
print(f"  GPT Deficit      : +{gap} bytes (+{gap/1048576:.2f} MiB) -> XP5 exceeds XZ2 ceiling!")
if xz2_sys != cfg_max:
    print(f"  [WARN] config SYSTEM_MAX_BYTES ({cfg_max}) != LUN0 GPT ({xz2_sys})!", file=sys.stderr)
    sys.exit(2)
PYEOF
  fi

  # --- Check 2: Compare raw .sin sizes first (always available even before unpack) ---
  local xz2_oem_sin xp5_oem_sin xz2_sys_sin xp5_sys_sin
  xz2_oem_sin="$(find "${xz2_dir}" -maxdepth 1 -type f -name 'oem_*.sin' ! -name 'oem_other*' | head -n 1 || true)"
  xp5_oem_sin="$(find "${xp5_dir}" -maxdepth 1 -type f -name 'oem_*.sin' ! -name 'oem_other*' | head -n 1 || true)"
  xz2_sys_sin="$(find "${xz2_dir}" -maxdepth 1 -type f -name 'system_*.sin' ! -name 'system_other*' | head -n 1 || true)"
  xp5_sys_sin="$(find "${xp5_dir}" -maxdepth 1 -type f -name 'system_*.sin' ! -name 'system_other*' | head -n 1 || true)"

  log "--- Compressed SIN Payload Audit ---"
  if [[ -f "${xz2_sys_sin}" && -f "${xp5_sys_sin}" ]]; then
    local xz2_s_sz xp5_s_sz
    xz2_s_sz="$(stat -c%s "${xz2_sys_sin}")"
    xp5_s_sz="$(stat -c%s "${xp5_sys_sin}")"
    log "XZ2 system.sin: ${xz2_s_sz} bytes ($(bytes_to_mib "${xz2_s_sz}") MiB)"
    log "XP5 system.sin: ${xp5_s_sz} bytes ($(bytes_to_mib "${xp5_s_sz}") MiB)"
    log "SIN delta (XP5 - XZ2): $((xp5_s_sz - xz2_s_sz)) bytes ($(bytes_to_mib $((xp5_s_sz - xz2_s_sz))) MiB)"
  else
    warn "Could not find both system_*.sin files to compare compressed sizes."
  fi

  log "--- OEM Partition Safety Comparison ---"
  if [[ -f "${xz2_oem_sin}" && -f "${xp5_oem_sin}" ]]; then
    local xz2_o_sz xp5_o_sz
    xz2_o_sz="$(stat -c%s "${xz2_oem_sin}")"
    xp5_o_sz="$(stat -c%s "${xp5_oem_sin}")"
    log "XZ2 oem.sin: ${xz2_o_sz} bytes ($(bytes_to_mib "${xz2_o_sz}") MiB)"
    log "XP5 oem.sin: ${xp5_o_sz} bytes ($(bytes_to_mib "${xp5_o_sz}") MiB)"
    if (( xz2_o_sz > xp5_o_sz * 10 )); then
      warn "CRITICAL OEM MISMATCH DETECTED: XZ2 oem.sin is >10x larger than XP5 oem.sin!"
      warn "XZ2 stores Tama carrier/VoLTE/MBN/overlays in oem; XP5 moved them into system/product."
      warn "POLICY ENFORCED: Keep XZ2 oem partition intact. Only selectively inspect XP5 oem if needed."
    fi
  else
    warn "OEM SIN files missing for comparison (xz2='${xz2_oem_sin}', xp5='${xp5_oem_sin}')."
  fi

  # --- Check 3: Unpacked raw ext4 measurements ---
  local xz2_sys_img="${ROOT_DIR}/${WORK_DIR}/unpacked/xz2/system.img"
  local xp5_sys_img="${ROOT_DIR}/${WORK_DIR}/unpacked/xp5/system.img"
  local xz2_oem_img="${ROOT_DIR}/${WORK_DIR}/unpacked/xz2/oem.img"
  local xp5_oem_img="${ROOT_DIR}/${WORK_DIR}/unpacked/xp5/oem.img"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Skipping raw image filesystem inspection if images are not yet unpacked."
  fi

  if [[ -f "${xp5_sys_img}" ]]; then
    local xp5_raw xp5_used raw_delta safe_ceiling
    xp5_raw="$(stat -c%s "${xp5_sys_img}")"
    xp5_used="$(ext4_used_bytes "${xp5_sys_img}")"
    safe_ceiling=$((SYSTEM_MAX_BYTES - SYSTEM_SAFETY_MARGIN_BYTES))
    raw_delta=$((SYSTEM_MAX_BYTES - xp5_raw))

    log "--- Unpacked XP5 system.img vs XZ2 GPT Limit ---"
    log "XP5 raw system.img size : ${xp5_raw} bytes ($(bytes_to_mib "${xp5_raw}") MiB)"
    if (( raw_delta < 0 )); then
      warn "RAW IMAGE EXCEEDS XZ2 GPT LIMIT by $((-raw_delta)) bytes ($(bytes_to_mib $((-raw_delta))) MiB)!"
      warn "Direct flashing is IMPOSSIBLE. build_port_system.sh MUST debloat & shrink ext4 <= ${SYSTEM_MAX_BYTES} bytes."
    else
      log "Raw image fits inside XZ2 GPT with ${raw_delta} bytes ($(bytes_to_mib "${raw_delta}") MiB) spare."
    fi

    if (( xp5_used > 0 )); then
      local used_delta=$((safe_ceiling - xp5_used))
      log "XP5 ext4 ACTUAL used    : ${xp5_used} bytes ($(bytes_to_mib "${xp5_used}") MiB)"
      if (( used_delta < 0 )); then
        warn "ACTUAL USED DATA exceeds safe ceiling by $((-used_delta)) bytes ($(bytes_to_mib $((-used_delta))) MiB)!"
        warn "Debloat (${DEBLOAT_LIST}) MUST reclaim at least $((-used_delta)) bytes before ext4 shrink."
      else
        log "ACTUAL USED DATA fits inside safe ceiling with ${used_delta} bytes ($(bytes_to_mib "${used_delta}") MiB) headroom BEFORE debloat."
      fi
    else
      warn "Install 'e2fsprogs' (dumpe2fs) to calculate exact used filesystem bytes inside ext4."
    fi
  else
    warn "Unpacked XP5 system.img not found at '${xp5_sys_img}'. Run scripts/unpack_sony.sh first."
    [[ "${DRY_RUN}" -eq 0 ]] && exit_code=1
  fi

  if [[ -f "${xz2_sys_img}" ]]; then
    local xz2_raw xz2_used
    xz2_raw="$(stat -c%s "${xz2_sys_img}")"
    xz2_used="$(ext4_used_bytes "${xz2_sys_img}")"
    log "XZ2 baseline system.img : ${xz2_raw} bytes ($(bytes_to_mib "${xz2_raw}") MiB), used=${xz2_used} bytes"
  fi

  if [[ -f "${xz2_oem_img}" && -f "${xp5_oem_img}" ]]; then
    local xz2_oem_used xp5_oem_used
    xz2_oem_used="$(ext4_used_bytes "${xz2_oem_img}")"
    xp5_oem_used="$(ext4_used_bytes "${xp5_oem_img}")"
    log "Unpacked OEM used bytes : XZ2=${xz2_oem_used} bytes vs XP5=${xp5_oem_used} bytes"
    if (( xz2_oem_used > 0 && xp5_oem_used > 0 && xz2_oem_used > xp5_oem_used * 5 )); then
      warn "Confirmed on ext4: XZ2 oem contains critical Tama assets missing from XP5 oem. DO NOT OVERWRITE."
    fi
  fi

  log "=== Partition & OEM Check Finished (exit=${exit_code}) ==="
  exit "${exit_code}"
}

main "$@"
