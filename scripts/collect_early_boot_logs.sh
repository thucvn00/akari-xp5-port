#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# scripts/collect_early_boot_logs.sh
# Barrier #6 Early-Boot & Runtime Diagnostics for Xperia XZ2 (akari)
# Collects pstore/console-ramoops, last_kmsg, dmesg, and radio/crash/main logcat
# when stuck on Sony logo (before adbd starts) or diagnosing RIL/Audio/SELinux.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${ROOT_DIR}/config/port.env"

DRY_RUN=0
MODE="auto" # auto | recovery | booted | guide

usage() {
  cat <<'EOF'
Usage: scripts/collect_early_boot_logs.sh [OPTIONS]

Options:
  --mode <auto|recovery|booted|guide>  Collection mode (default: auto)
  --dry-run                            Print diagnostic commands without querying device
  -h, --help                           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) MODE="${2:?Missing mode}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[ERROR] Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ -f "${CONFIG_FILE}" ]]; then
  # shellcheck source=../config/port.env
  source "${CONFIG_FILE}"
else
  LOG_DIR="logs"
  TARGET_CODENAME="akari"
fi

TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
DUMP_DIR="${ROOT_DIR}/${LOG_DIR}/device_diag_${TIMESTAMP}"
LOG_FILE="${ROOT_DIR}/${LOG_DIR}/collect_early_boot_logs_${TIMESTAMP}.log"
mkdir -p "${ROOT_DIR}/${LOG_DIR}"
exec > >(tee -a "${LOG_FILE}") 2>&1

log()  { echo "[$(date +%H:%M:%S)] [INFO]  $*"; }
warn() { echo "[$(date +%H:%M:%S)] [WARN]  $*"; }
err()  { echo "[$(date +%H:%M:%S)] [ERROR] $*" >&2; }

print_recovery_guide() {
  cat <<'EOF'
================ EARLY-BOOT DEBUG GUIDE (Xperia XZ2 / akari) ================
Khi may treo logo Sony (chua len adbd):
  1. Giu Power + Volume Up cho den khi may rung 3 lan (force power off) de giu RAM pstore
     KHONG de het pin; hoac reboot thang vao Recovery (TWRP / Lineage Recovery) ngay lap tuc:
       - Giu Volume Up + cam cap USB -> vao Fastboot (den LED xanh duong)
       - Chay: fastboot boot <duong-dan-recovery-akari.img>
  2. Khi da vao Recovery co ADB:
       bash scripts/collect_early_boot_logs.sh --mode recovery
  3. Cac file quan trong nhat de tim nguyen nhan treo early-init:
       - /sys/fs/pstore/console-ramoops-0  (kernel panic, init crash, fstab/APEX/VNDK error)
       - /sys/fs/pstore/dmesg-ramoops-0
       - /proc/last_kmsg
  4. Neu muon test tam boot khi nghi ngo FBE/vbmeta:
       fastboot --disable-verity --disable-verification flash vbmeta_a <xz2_vbmeta.img>
       fastboot --disable-verity --disable-verification flash vbmeta_b <xz2_vbmeta.img>
=============================================================================
EOF
}

run_adb_capture() {
  local out_file="$1"
  shift
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] adb $* > ${out_file}"
    return 0
  fi
  mkdir -p "${DUMP_DIR}"
  if ! adb "$@" > "${out_file}" 2>&1; then
    warn "Command returned non-zero (partial output saved): adb $*"
  else
    log "Saved: ${out_file}"
  fi
}

main() {
  log "=== Early-Boot & Runtime Log Collector (${TARGET_CODENAME}) ==="
  print_recovery_guide

  if [[ "${MODE}" == "guide" ]]; then
    exit 0
  fi

  if ! command -v adb >/dev/null 2>&1; then
    err "'adb' not found in PATH. Install Android Platform-Tools."
    [[ "${DRY_RUN}" -eq 1 ]] && exit 0 || exit 2
  fi

  local state="unknown"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    state="${MODE}"
    [[ "${state}" == "auto" ]] && state="recovery"
    log "[DRY-RUN] Assuming device state='${state}'."
  else
    state="$(adb get-state 2>/dev/null || true)"
    if [[ -z "${state}" ]]; then
      warn "No ADB device detected."
      if command -v fastboot >/dev/null 2>&1; then
        log "Checking fastboot devices..."
        fastboot devices || true
      fi
      err "Connect device in Recovery or booted ADB mode and retry."
      exit 1
    fi
    log "Detected ADB state: ${state}"
  fi

  if [[ "${MODE}" == "recovery" || ( "${MODE}" == "auto" && "${state}" == "recovery" ) ]]; then
    log "--- Collecting PSTORE / RAMOOPS / LAST_KMSG from Recovery ---"
    run_adb_capture "${DUMP_DIR}/pstore_list.txt" shell "ls -la /sys/fs/pstore/"
    run_adb_capture "${DUMP_DIR}/console-ramoops-0.txt" shell "cat /sys/fs/pstore/console-ramoops-0 2>/dev/null || cat /sys/fs/pstore/console-ramoops 2>/dev/null || echo 'NO_CONSOLE_RAMOOPS'"
    run_adb_capture "${DUMP_DIR}/dmesg-ramoops-0.txt" shell "cat /sys/fs/pstore/dmesg-ramoops-0 2>/dev/null || echo 'NO_DMESG_RAMOOPS'"
    run_adb_capture "${DUMP_DIR}/last_kmsg.txt" shell "cat /proc/last_kmsg 2>/dev/null || echo 'NO_LAST_KMSG'"
    run_adb_capture "${DUMP_DIR}/recovery_dmesg.txt" shell "dmesg"
    run_adb_capture "${DUMP_DIR}/recovery_mounts.txt" shell "mount; echo '---'; ls -la /dev/block/bootdevice/by-name/"
  else
    log "--- Collecting Booted Diagnostics (dmesg, radio/crash logcat, SELinux, thermal/sysfs) ---"
    run_adb_capture "${DUMP_DIR}/dmesg.txt" shell "dmesg"
    run_adb_capture "${DUMP_DIR}/pstore_console.txt" shell "cat /sys/fs/pstore/console-ramoops-0 2>/dev/null || echo 'NO_PSTORE'"
    run_adb_capture "${DUMP_DIR}/logcat_crash.txt" logcat -b crash -d
    run_adb_capture "${DUMP_DIR}/logcat_radio.txt" logcat -b radio -d
    run_adb_capture "${DUMP_DIR}/logcat_main_system.txt" logcat -b main,system -d
    run_adb_capture "${DUMP_DIR}/avc_denials.txt" shell "dmesg | grep -i 'avc: denied' || true"
    run_adb_capture "${DUMP_DIR}/getprop.txt" shell "getprop"
    run_adb_capture "${DUMP_DIR}/sysfs_thermal_qnovo.txt" shell "for z in /sys/class/thermal/thermal_zone*; do echo \"\$z: \$(cat \$z/type 2>/dev/null) = \$(cat \$z/temp 2>/dev/null)\"; done; ls -la /sys/class/qnovo /sys/class/power_supply/battery 2>/dev/null || true"
    run_adb_capture "${DUMP_DIR}/audio_camera_services.txt" shell "dumpsys media.audio_flinger | head -n 80; echo '---'; dumpsys media.camera | head -n 80"
  fi

  log "=== Diagnostics saved in: ${DUMP_DIR} ==="
}

main "$@"
