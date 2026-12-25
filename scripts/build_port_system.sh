#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# scripts/build_port_system.sh
# Builds out/system_ported.img (Xperia 5 Android 11 -> Xperia XZ2 akari A10):
#   - Uses copy-mount-modify-shrink on XP5 ext4 to preserve Sony file_contexts
#   - Aligns /system, /product, /system_ext layout for akari A/B non-dynamic SAR
#   - Replaces XP5 triple-cam stack with XZ2 Motion Eye Camera + libcamera* + XMLs
#   - Applies patches/volte/manifest.json with automatic backup & rollback support
#   - Debloats CinemaPro, GameEnhancer, SomcGameEnhancerService & bloatware
#   - Patches build.prop (18:9 DPI, ZRAM, gaming tuning, disables XP5 Dolby conflicts)
#   - Audits FBE/fstab, audio_policy, DVS, Qnovo/thermal sysfs & stages presets
#   - Shrinks ext4 and HARD-FAILS if final size exceeds XZ2 GPT SYSTEM_MAX_BYTES
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${ROOT_DIR}/config/port.env"

DRY_RUN=0
REUSE_STAGE=0
ROLLBACK_DIR=""

usage() {
  cat <<'EOF'
Usage: scripts/build_port_system.sh [OPTIONS]

Options:
  --dry-run                         Simulate all build steps without mounting or modifying images
  --reuse-stage                     Reuse existing work/stage/system_work.img instead of re-copying 4.16 GiB
  --rollback-volte <backup_dir>     Restore backed-up VoLTE files onto work/stage/system_work.img
  -h, --help                        Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --reuse-stage) REUSE_STAGE=1; shift ;;
    --rollback-volte) ROLLBACK_DIR="${2:?Missing backup directory path}"; shift 2 ;;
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
LOG_FILE="${LOG_PATH}/build_port_system_${TIMESTAMP}.log"
exec > >(tee -a "${LOG_FILE}") 2>&1

log()  { echo "[$(date +%H:%M:%S)] [INFO]  $*"; }
warn() { echo "[$(date +%H:%M:%S)] [WARN]  $*"; }
err()  { echo "[$(date +%H:%M:%S)] [ERROR] $*" >&2; }

MNT_XZ2_SYS="${ROOT_DIR}/${WORK_DIR}/mnt/xz2_sys"
MNT_XZ2_VEN="${ROOT_DIR}/${WORK_DIR}/mnt/xz2_ven"
MNT_STAGE="${ROOT_DIR}/${WORK_DIR}/mnt/stage_sys"
STAGE_IMG="${ROOT_DIR}/${WORK_DIR}/stage/system_work.img"
OUT_IMG="${ROOT_DIR}/${OUT_DIR}/system_ported.img"

cleanup() {
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    return 0
  fi
  for m in "${MNT_STAGE}" "${MNT_XZ2_VEN}" "${MNT_XZ2_SYS}"; do
    if mountpoint -q "${m}" 2>/dev/null; then
      umount "${m}" || true
    fi
  done
}
trap cleanup EXIT

require_root_for_exec() {
  if [[ "${DRY_RUN}" -eq 0 && "${EUID}" -ne 0 ]]; then
    err "Mounting/modifying ext4 with SELinux xattrs requires root. Run with: sudo bash scripts/build_port_system.sh"
    exit 2
  fi
}

check_tools() {
  local required=(e2fsck resize2fs dumpe2fs mount umount python3)
  local missing=()
  for t in "${required[@]}"; do
    if ! command -v "${t}" >/dev/null 2>&1; then
      missing+=("${t}")
    fi
  done
  if ! command -v setfattr >/dev/null 2>&1; then
    warn "'setfattr' (attr package) not found; SELinux context application on newly copied files will require restorecon/e2fsdroid."
  fi
  if [[ "${#missing[@]}" -gt 0 ]]; then
    err "Missing required tools: ${missing[*]}"
    [[ "${DRY_RUN}" -eq 0 ]] && exit 2 || warn "[DRY-RUN] Continuing validation despite missing tools."
  fi
}

set_prop() {
  local prop_file="$1"
  local key="$2"
  local val="$3"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] prop ${key}=${val} -> ${prop_file}"
    return 0
  fi
  if grep -qE "^${key}=" "${prop_file}"; then
    sed -i "s|^${key}=.*|${key}=${val}|g" "${prop_file}"
  else
    printf '%s=%s\n' "${key}" "${val}" >> "${prop_file}"
  fi
}

resolve_sys_root() {
  local mnt="$1"
  if [[ -d "${mnt}/system/priv-app" ]]; then
    echo "${mnt}/system"
  else
    echo "${mnt}"
  fi
}

apply_volte_rollback() {
  local bdir="$1"
  local map_file="${bdir}/rollback_map.tsv"
  if [[ ! -f "${map_file}" ]]; then
    err "Rollback map not found: ${map_file}"
    exit 1
  fi
  if [[ ! -f "${STAGE_IMG}" ]]; then
    err "Stage image not found: ${STAGE_IMG}"
    exit 1
  fi

  log "Rolling back VoLTE patch from: ${bdir}"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would mount '${STAGE_IMG}' and replay '${map_file}'."
    cat "${map_file}"
    return 0
  fi

  require_root_for_exec
  mkdir -p "${MNT_STAGE}"
  mount -o loop,rw "${STAGE_IMG}" "${MNT_STAGE}"

  while IFS=$'\t' read -r action rel_target backup_rel; do
    [[ -z "${action}" || "${action}" == "#"* ]] && continue
    local dst="${MNT_STAGE}/${rel_target}"
    if [[ "${action}" == "RESTORE" && -f "${bdir}/${backup_rel}" ]]; then
      cp -a "${bdir}/${backup_rel}" "${dst}"
      log "Restored original: ${rel_target}"
    elif [[ "${action}" == "DELETE" ]]; then
      rm -f "${dst}"
      log "Removed added VoLTE file: ${rel_target}"
    fi
  done < "${map_file}"

  sync
  umount "${MNT_STAGE}"
  log "VoLTE rollback complete on ${STAGE_IMG}."
}

align_akari_layout() {
  local mnt="$1"
  log "--- Step 1: Aligning system/product/system_ext layout for ${TARGET_CODENAME} SAR ---"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would verify SAR layout (/system, /product -> /system/product, /system_ext -> /system/system_ext)."
    return 0
  fi

  local sys_root
  sys_root="$(resolve_sys_root "${mnt}")"
  mkdir -p "${sys_root}/product" "${sys_root}/system_ext"
  if [[ "${sys_root}" == "${mnt}/system" ]]; then
    if [[ ! -e "${mnt}/product" && ! -L "${mnt}/product" ]]; then
      ln -s /system/product "${mnt}/product"
      log "Created SAR symlink: /product -> /system/product"
    else
      log "SAR /product entry already present: $(ls -ld "${mnt}/product")"
    fi
    if [[ ! -e "${mnt}/system_ext" && ! -L "${mnt}/system_ext" ]]; then
      ln -s /system/system_ext "${mnt}/system_ext"
      log "Created SAR symlink: /system_ext -> /system/system_ext"
    else
      log "SAR /system_ext entry already present: $(ls -ld "${mnt}/system_ext")"
    fi
  fi
}

debloat_system() {
  local mnt="$1"
  local list_file="${ROOT_DIR}/${DEBLOAT_LIST}"
  log "--- Step 2: Debloating (${DEBLOAT_LIST}) & purging CinemaPro / GameEnhancer ---"

  if [[ ! -f "${list_file}" ]]; then
    err "Debloat list missing: ${list_file}"
    exit 1
  fi

  local removed=0
  while IFS= read -r raw_line || [[ -n "${raw_line}" ]]; do
    local line="${raw_line%%#*}"
    line="$(echo "${line}" | xargs)"
    [[ -z "${line}" ]] && continue
    local target="${mnt}/${line}"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] rm -rf ${target}"
      removed=$((removed + 1))
    else
      if [[ -e "${target}" ]]; then
        rm -rf "${target}"
        log "Removed: ${line}"
        removed=$((removed + 1))
      fi
    fi
  done < "${list_file}"

  # Hard enforcement sweep for forbidden Gaming/PowerHAL conflicting packages
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would sweep and purge any remaining *CinemaPro*, *GameEnhancer*, *SomcGameEnhancerService*."
  else
    while IFS= read -r hit; do
      [[ -z "${hit}" ]] && continue
      rm -rf "${hit}"
      log "Hard-purged forbidden trace: ${hit#${mnt}/}"
      removed=$((removed + 1))
    done < <(find "${mnt}" \( -iname '*CinemaPro*' -o -iname '*GameEnhancer*' -o -iname '*SomcGameEnhancerService*' \) 2>/dev/null || true)
  fi

  log "Debloat complete (entries processed/removed: ${removed})."
}

swap_xz2_camera_stack() {
  local stage_mnt="$1"
  local xz2_mnt="$2"

  if [[ "${RESTORE_XZ2_CAMERA}" != "1" ]]; then
    warn "RESTORE_XZ2_CAMERA=0: skipping XZ2 camera swap."
    return 0
  fi

  log "--- Step 3: Replacing XP5 triple-cam stack with XZ2 Motion Eye Camera (19MP + 960fps) ---"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would copy XZ2 camera priv-apps/apps, libcamera* libs, and camera permission XMLs into staged system."
    return 0
  fi

  local dst_sys src_sys
  dst_sys="$(resolve_sys_root "${stage_mnt}")"
  src_sys="$(resolve_sys_root "${xz2_mnt}")"

  local cam_pkgs=(
    "priv-app/SemcCameraUI-xxhdpi-release"
    "priv-app/SemcCameraUI"
    "priv-app/CameraCommon"
    "app/CameraCommonPermission-release"
    "app/CameraAddonPermission-release"
    "app/CameraExtensionPermission-release"
    "priv-app/SoundPhotoCamera-xxhdpi-release"
    "priv-app/TimeShiftCamera-release"
    "priv-app/CameraPanorama-release"
    "priv-app/ArtFilterCamera-xxhdpi-release"
  )

  local copied_apps=0
  for pkg in "${cam_pkgs[@]}"; do
    if [[ -d "${src_sys}/${pkg}" ]]; then
      rm -rf "${dst_sys:?}/${pkg}"
      mkdir -p "$(dirname "${dst_sys}/${pkg}")"
      cp -a "${src_sys}/${pkg}" "${dst_sys}/${pkg}"
      log "Copied XZ2 camera package: ${pkg}"
      copied_apps=$((copied_apps + 1))
    fi
  done
  if [[ "${copied_apps}" -eq 0 ]]; then
    warn "No standard XZ2 camera package names matched under ${src_sys}. Inspect mounted XZ2 priv-app/ manually and update cam_pkgs."
  fi

  # Copy Sony/XZ2 camera helper & Tama HIDL libraries (keep Android 11 core framework camera libs!)
  for libdir in lib lib64; do
    [[ -d "${src_sys}/${libdir}" ]] || continue
    while IFS= read -r libf; do
      local base
      base="$(basename "${libf}")"
      case "${base}" in
        libcamera_client.so|libcamera_metadata.so|libcameraservice.so|libcamera2ndk.so)
          log "Keeping Android 11 framework core lib: ${libdir}/${base}"
          continue
          ;;
      esac
      cp -a "${libf}" "${dst_sys}/${libdir}/${base}"
      log "Copied XZ2 camera lib: ${libdir}/${base}"
    done < <(find "${src_sys}/${libdir}" -maxdepth 1 -type f \( -name 'vendor.somc.hardware.camera*.so' -o -name 'libcamera*sony*' -o -name 'libsomc*cam*' -o -name 'libsemc*cam*' -o -name 'libexmor*' -o -name 'libsuper_slow*' \) 2>/dev/null || true)
  done

  # Copy camera permission XMLs
  for pdir in etc/permissions etc/sysconfig; do
    [[ -d "${src_sys}/${pdir}" ]] || continue
    while IFS= read -r xmlf; do
      local base
      base="$(basename "${xmlf}")"
      mkdir -p "${dst_sys}/${pdir}"
      cp -a "${xmlf}" "${dst_sys}/${pdir}/${base}"
      log "Copied XZ2 camera config: ${pdir}/${base}"
    done < <(find "${src_sys}/${pdir}" -maxdepth 1 -type f \( -iname '*camera*' -o -iname '*semccamera*' \) 2>/dev/null || true)
  done
}

apply_volte_manifest() {
  local stage_mnt="$1"
  local manifest="${ROOT_DIR}/${VOLTE_MANIFEST}"
  local volte_root="${ROOT_DIR}/${PATCH_DIR}/volte"
  local backup_dir="${ROOT_DIR}/${WORK_DIR}/backups/volte_${TIMESTAMP}"

  log "--- Step 4: Applying VoLTE/IMS Patch Manifest (${VOLTE_MANIFEST}) ---"
  if [[ ! -f "${manifest}" ]]; then
    err "VoLTE manifest not found: ${manifest}"
    exit 1
  fi

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would validate ${manifest}, back up targets to ${backup_dir}, copy present files, set SELinux contexts, and apply VoLTE props."
    python3 - "${manifest}" "${volte_root}" <<'PYEOF'
import json, os, sys
m = json.load(open(sys.argv[1], encoding='utf-8'))
vroot = sys.argv[2]
for e in m.get('entries', []):
    src = os.path.join(vroot, e['source'])
    tgt = e['target']
    if tgt.startswith('oem/') or '/oem/' in tgt:
        print(f"[ERROR] Forbidden OEM target in manifest: {tgt}")
        sys.exit(10)
    status = "FOUND" if os.path.exists(src) else ("MISSING-REQUIRED" if e.get("required") else "MISSING-OPTIONAL")
    print(f"  [DRY-RUN] VoLTE entry {e['id']}: {status} ({e['source']} -> {tgt}, ctx={e.get('selinux_context')})")
PYEOF
    return 0
  fi

  mkdir -p "${backup_dir}"
  local rollback_map="${backup_dir}/rollback_map.tsv"
  echo -e "# action\trel_target\tbackup_rel" > "${rollback_map}"

  local prop_file
  prop_file="$(resolve_sys_root "${stage_mnt}")/build.prop"

  python3 - "${manifest}" "${volte_root}" "${stage_mnt}" "${backup_dir}" "${rollback_map}" "${prop_file}" <<'PYEOF'
import json, os, shutil, subprocess, sys

manifest_path, volte_root, stage_mnt, backup_dir, rollback_map, prop_file = sys.argv[1:7]
with open(manifest_path, 'r', encoding='utf-8') as f:
    manifest = json.load(f)

policy = manifest.get('policy', {})
if policy.get('allow_oem_overwrite', False):
    print("[ERROR] VoLTE manifest has allow_oem_overwrite=true! Refusing to proceed.", file=sys.stderr)
    sys.exit(10)

applied = 0
for e in manifest.get('entries', []):
    eid = e['id']
    src = os.path.join(volte_root, e['source'])
    rel_tgt = e['target'].lstrip('/')
    if rel_tgt.startswith('oem/') or '/oem/' in rel_tgt:
        print(f"[ERROR] Blocked OEM overwrite attempt in VoLTE entry '{eid}': {rel_tgt}", file=sys.stderr)
        sys.exit(10)

    if not os.path.exists(src):
        if e.get('required', False) and policy.get('fail_on_missing_required', True):
            print(f"[ERROR] Required VoLTE patch file missing: {src}", file=sys.stderr)
            sys.exit(11)
        print(f"[WARN]  Optional VoLTE file not present (skipped): {src}")
        continue

    dst = os.path.join(stage_mnt, rel_tgt)
    os.makedirs(os.path.dirname(dst), exist_ok=True)

    with open(rollback_map, 'a', encoding='utf-8') as rm:
        if os.path.exists(dst):
            b_rel = os.path.join('orig', rel_tgt)
            b_dst = os.path.join(backup_dir, b_rel)
            os.makedirs(os.path.dirname(b_dst), exist_ok=True)
            shutil.copy2(dst, b_dst)
            rm.write(f"RESTORE\t{rel_tgt}\t{b_rel}\n")
        else:
            rm.write(f"DELETE\t{rel_tgt}\t-\n")

    shutil.copy2(src, dst)
    mode = int(e.get('mode', '0644'), 8)
    os.chmod(dst, mode)
    owner = e.get('owner', '0:0').split(':')
    os.chown(dst, int(owner[0]), int(owner[1]))

    ctx = e.get('selinux_context', '')
    if ctx and shutil.which('setfattr'):
        subprocess.run(['setfattr', '-n', 'security.selinux', '-v', ctx, dst], check=False)
    print(f"[INFO]  Applied VoLTE entry '{eid}' -> {rel_tgt} (mode={oct(mode)}, ctx={ctx})")
    applied += 1

# Update VoLTE props
if os.path.exists(prop_file):
    with open(prop_file, 'r', encoding='utf-8', errors='ignore') as pf:
        lines = pf.readlines()
    for p in manifest.get('props', []):
        k, v = p['key'], str(p['value'])
        found = False
        for i, line in enumerate(lines):
            if line.startswith(k + '='):
                lines[i] = f"{k}={v}\n"
                found = True
                break
        if not found:
            lines.append(f"{k}={v}\n")
    with open(prop_file, 'w', encoding='utf-8') as pf:
        pf.writelines(lines)
    print(f"[INFO]  Applied {len(manifest.get('props', []))} VoLTE properties to {prop_file}")

print(f"[INFO]  VoLTE manifest summary: {applied} file(s) applied. Backup dir: {backup_dir}")
PYEOF
}

patch_props_and_overlays() {
  local stage_mnt="$1"
  log "--- Step 5: Patching build.prop (18:9 DPI=${DPI}, ZRAM=${ZRAM_MB}MB, Audio/Gaming/DVS) ---"
  local sys_root prop_file
  sys_root="$(resolve_sys_root "${stage_mnt}")"
  prop_file="${sys_root}/build.prop"

  if [[ "${DRY_RUN}" -eq 0 && ! -f "${prop_file}" ]]; then
    err "build.prop not found at: ${prop_file}"
    exit 1
  fi

  set_prop "${prop_file}" "ro.sf.lcd_density" "${DPI}"
  set_prop "${prop_file}" "persist.sys.akari.port_source" "${SOURCE_MODEL}_A11"
  set_prop "${prop_file}" "persist.sys.zram.target_mb" "${ZRAM_MB}"
  set_prop "${prop_file}" "persist.sys.zram.comp_algorithm" "${ZRAM_COMP_ALGO}"
  set_prop "${prop_file}" "ro.config.low_ram" "false"
  set_prop "${prop_file}" "debug.sf.latch_unsignaled" "1"
  set_prop "${prop_file}" "ro.surface_flinger.vsync_event_phase_offset_ns" "2000000"

  if [[ "${DISABLE_XP5_DOLBY_ATMOS}" == "1" ]]; then
    log "Disabling conflicting XP5 Dolby Atmos props (keeping Tama DSEE HX/ClearAudio+/LDAC)."
    set_prop "${prop_file}" "ro.vendor.dolby.dax.version" "disabled"
    set_prop "${prop_file}" "persist.vendor.audio.dolby.enable" "0"
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      while IFS= read -r dax; do
        [[ -z "${dax}" ]] && continue
        warn "Removing conflicting XP5 Dolby system app/config: ${dax#${stage_mnt}/}"
        rm -rf "${dax}"
      done < <(find "${sys_root}" -maxdepth 3 \( -iname '*Dolby*' -o -iname '*DaxUI*' -o -iname '*DaxService*' \) 2>/dev/null || true)
    fi
  fi

  # Audit 21:9 RRO overlays and Side Sense / DVS
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would scan system/product/overlay and system/vendor/overlay for 21:9/bahamut overlays, Side Sense, and DVS."
  else
    log "Scanning overlays for 21:9 / kumano / bahamut references:"
    find "${sys_root}" -path '*/overlay/*' -type f -name '*.apk' 2>/dev/null | grep -iE 'kumano|bahamut|21_9|display|sidesense|systemui' || log "No obvious 21:9 overlay APKs matched by name; verify manually on boot."
    if [[ "${KEEP_DVS}" == "1" ]]; then
      if find "${sys_root}" -iname '*DynamicVibration*' -o -iname '*dvs*' 2>/dev/null | grep -q .; then
        log "DVS components detected in XP5 system (will verify audio/vibrator HAL compatibility)."
      else
        warn "DVS packages not detected by name in XP5 system; check priv-app/app manually."
      fi
    fi
    if [[ "${KEEP_SIDE_SENSE}" == "1" ]]; then
      if find "${sys_root}" -iname '*SideSense*' -o -iname '*somc*side*' 2>/dev/null | grep -q .; then
        log "Side Sense detected (DPI set to ${DPI} for 18:9 adaptation)."
      else
        warn "Side Sense package not detected by name; verify manually."
      fi
    fi
  fi
}

audit_vendor_barriers() {
  local xz2_ven_mnt="$1"
  local out_dir="${ROOT_DIR}/${OUT_DIR}"
  mkdir -p "${out_dir}"

  log "--- Step 6: Auditing Barriers #3 (FBE/fstab), #4 (Audio/BT), #5 (Thermal/Qnovo) on XZ2 Vendor ---"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would inspect XZ2 vendor fstab (fileencryption/forceencrypt/encryptable), audio_policy_configuration.xml, libldac, and thermal/qnovo configs."
    return 0
  fi

  local audit_file="${out_dir}/vendor_barriers_audit.txt"
  {
    echo "=== XZ2 Vendor Barriers Audit (${TIMESTAMP}) ==="
    echo "--- [Barrier #3] FSTAB / FBE / Keymaster ---"
    find "${xz2_ven_mnt}/etc" -maxdepth 2 -name 'fstab*' -exec echo "FILE: {}" \; -exec grep -nE 'userdata|fileencryption|forceencrypt|encryptable|keymaster' {} \; 2>/dev/null || echo "No fstab entries found"
    echo "--- [Barrier #4] Audio Policy & Bluetooth LDAC ---"
    find "${xz2_ven_mnt}/etc" -maxdepth 3 -iname '*audio_policy*.xml' 2>/dev/null || true
    find "${xz2_ven_mnt}" -iname '*ldac*' 2>/dev/null || true
    echo "--- [Barrier #5] Thermal & Qnovo ---"
    find "${xz2_ven_mnt}/etc" -maxdepth 2 \( -iname '*thermal*' -o -iname '*qnovo*' \) 2>/dev/null || true
  } > "${audit_file}"
  log "Saved vendor barrier audit: ${audit_file}"

  if [[ "${FBE_BRINGUP_DISABLE}" == "1" ]]; then
    warn "====================================================================="
    warn "FBE_BRINGUP_DISABLE=1 ACTIVE (BRING-UP ONLY)!"
    warn "Generating non-encrypted fstab bring-up copy in out/fstab_bringup/."
    warn "WARNING: Disabling FBE requires userdata format and BREAKS PIN/FP"
    warn "         security until Keymaster/vold is fixed. Revert for daily use!"
    warn "====================================================================="
    mkdir -p "${out_dir}/fstab_bringup"
    while IFS= read -r fstab; do
      local base
      base="$(basename "${fstab}")"
      sed -E 's/,?fileencryption=[^, ]+//g; s/,?forceencrypt=[^, ]+//g; s/,?encryptable=[^, ]+//g' "${fstab}" > "${out_dir}/fstab_bringup/${base}.bringup_nofbe"
      log "Generated bring-up fstab (non-destructive): ${out_dir}/fstab_bringup/${base}.bringup_nofbe"
    done < <(find "${xz2_ven_mnt}/etc" -maxdepth 2 -type f -name 'fstab*' 2>/dev/null || true)
  fi

  if [[ "${APPLY_GAMING_THERMAL_PRESET}" == "1" && -f "${ROOT_DIR}/${THERMAL_PRESET_FILE}" ]]; then
    mkdir -p "${out_dir}/thermal"
    cp -f "${ROOT_DIR}/${THERMAL_PRESET_FILE}" "${out_dir}/thermal/thermal-engine-akari-gaming.conf"
    log "Staged controlled gaming thermal preset -> ${out_dir}/thermal/thermal-engine-akari-gaming.conf (deploy to vendor/Magisk overlay after verifying sysfs zones)."
  fi
}

shrink_and_pack_image() {
  log "--- Step 7: Shrinking ext4 & Verifying Hard XZ2 GPT Ceiling (${SYSTEM_MAX_BYTES} bytes) ---"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would run e2fsck -fy, resize2fs -M, verify size <= ${SYSTEM_MAX_BYTES} bytes, and write ${OUT_IMG}."
    return 0
  fi

  sync
  umount "${MNT_STAGE}"

  log "Running e2fsck -fy on ${STAGE_IMG}..."
  e2fsck -fy "${STAGE_IMG}" || true
  log "Minimizing ext4 filesystem (resize2fs -M)..."
  resize2fs -M "${STAGE_IMG}"

  local block_size block_count min_bytes safe_ceiling
  block_size="$(dumpe2fs -h "${STAGE_IMG}" 2>/dev/null | awk -F: '/Block size:/ {gsub(/[^0-9]/,"",$2); print $2}')"
  block_count="$(dumpe2fs -h "${STAGE_IMG}" 2>/dev/null | awk -F: '/Block count:/ {gsub(/[^0-9]/,"",$2); print $2}')"
  min_bytes=$((block_size * block_count))
  safe_ceiling=$((SYSTEM_MAX_BYTES - SYSTEM_SAFETY_MARGIN_BYTES))

  # Add 32 MiB free space for runtime/metadata headroom if it still fits within GPT ceiling
  local target_bytes=$((min_bytes + 33554432))
  if (( target_bytes > SYSTEM_MAX_BYTES )); then
    target_bytes="${SYSTEM_MAX_BYTES}"
  fi
  # Align down to 4096-byte boundary
  target_bytes=$(( (target_bytes / 4096) * 4096 ))

  log "Minimized ext4 bytes : ${min_bytes} ($(awk -v b="${min_bytes}" 'BEGIN{printf "%.2f", b/1048576}') MiB)"
  log "XZ2 GPT hard ceiling : ${SYSTEM_MAX_BYTES} ($(awk -v b="${SYSTEM_MAX_BYTES}" 'BEGIN{printf "%.2f", b/1048576}') MiB)"

  if (( min_bytes > SYSTEM_MAX_BYTES )); then
    local overflow=$((min_bytes - SYSTEM_MAX_BYTES))
    err "========================================================================="
    err "BUILD ABORTED: system_ported.img EXCEEDS XZ2 GPT LIMIT!"
    err "  Required minimum : ${min_bytes} bytes ($(awk -v b="${min_bytes}" 'BEGIN{printf "%.2f", b/1048576}') MiB)"
    err "  XZ2 GPT limit    : ${SYSTEM_MAX_BYTES} bytes ($(awk -v b="${SYSTEM_MAX_BYTES}" 'BEGIN{printf "%.2f", b/1048576}') MiB)"
    err "  Overflow         : +${overflow} bytes (+$(awk -v b="${overflow}" 'BEGIN{printf "%.2f", b/1048576}') MiB)"
    err "Action: Add more removable apps to ${DEBLOAT_LIST} and re-run."
    err "========================================================================="
    exit 20
  fi

  if (( min_bytes > safe_ceiling )); then
    warn "Image fits GPT ceiling but is within the ${SYSTEM_SAFETY_MARGIN_BYTES}-byte safety margin."
  fi

  resize2fs "${STAGE_IMG}" "$((target_bytes / block_size))"
  truncate -s "${target_bytes}" "${STAGE_IMG}"
  e2fsck -fy "${STAGE_IMG}" || true

  mkdir -p "${ROOT_DIR}/${OUT_DIR}"
  mv -f "${STAGE_IMG}" "${OUT_IMG}"
  local final_sz
  final_sz="$(stat -c%s "${OUT_IMG}")"
  if (( final_sz > SYSTEM_MAX_BYTES )); then
    err "Final image size ${final_sz} still exceeds ${SYSTEM_MAX_BYTES}!"
    exit 21
  fi
  log "SUCCESS: Packed ${OUT_IMG} (${final_sz} bytes / $(awk -v b="${final_sz}" 'BEGIN{printf "%.2f", b/1048576}') MiB, spare=$((SYSTEM_MAX_BYTES - final_sz)) bytes)"
}

main() {
  log "=== Xperia 5 (A11) -> Xperia XZ2 (${TARGET_CODENAME}/${VARIANT}) System Port Builder ==="
  [[ "${DRY_RUN}" -eq 1 ]] && log "Mode: DRY-RUN"

  if [[ -n "${ROLLBACK_DIR}" ]]; then
    apply_volte_rollback "${ROLLBACK_DIR}"
    exit 0
  fi

  if [[ "${ALLOW_OEM_OVERWRITE}" != "0" ]]; then
    err "Refusing to build with ALLOW_OEM_OVERWRITE=${ALLOW_OEM_OVERWRITE}. Keep XZ2 oem intact!"
    exit 10
  fi

  check_tools
  require_root_for_exec

  local xp5_sys="${ROOT_DIR}/${WORK_DIR}/unpacked/xp5/system.img"
  local xz2_sys="${ROOT_DIR}/${WORK_DIR}/unpacked/xz2/system.img"
  local xz2_ven="${ROOT_DIR}/${WORK_DIR}/unpacked/xz2/vendor.img"

  for f in "${xp5_sys}" "${xz2_sys}" "${xz2_ven}"; do
    if [[ ! -f "${f}" ]]; then
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        warn "[DRY-RUN] Expected unpacked image missing: ${f} (run scripts/unpack_sony.sh first)."
      else
        err "Missing required unpacked image: ${f}. Run scripts/unpack_sony.sh first."
        exit 1
      fi
    fi
  done

  if [[ "${DRY_RUN}" -eq 0 ]]; then
    mkdir -p "$(dirname "${STAGE_IMG}")" "${MNT_STAGE}" "${MNT_XZ2_SYS}" "${MNT_XZ2_VEN}"
    if [[ "${REUSE_STAGE}" -eq 1 && -f "${STAGE_IMG}" ]]; then
      log "Reusing existing staged image: ${STAGE_IMG}"
    else
      log "Copying XP5 system.img -> ${STAGE_IMG} (preserving original Sony SELinux xattrs)..."
      cp -f "${xp5_sys}" "${STAGE_IMG}"
      # Expand temporarily by 256 MiB to avoid ENOSPC during XZ2 camera & VoLTE swaps
      truncate -s +268435456 "${STAGE_IMG}"
      e2fsck -fy "${STAGE_IMG}" || true
      resize2fs "${STAGE_IMG}"
    fi

    mount -o loop,rw "${STAGE_IMG}" "${MNT_STAGE}"
    mount -o loop,ro "${xz2_sys}" "${MNT_XZ2_SYS}"
    mount -o loop,ro "${xz2_ven}" "${MNT_XZ2_VEN}"
  fi

  align_akari_layout "${MNT_STAGE}"
  debloat_system "${MNT_STAGE}"
  swap_xz2_camera_stack "${MNT_STAGE}" "${MNT_XZ2_SYS}"
  apply_volte_manifest "${MNT_STAGE}"
  patch_props_and_overlays "${MNT_STAGE}"
  audit_vendor_barriers "${MNT_XZ2_VEN}"
  shrink_and_pack_image

  log "=== Build complete! Next step: bash scripts/verify_port.sh ==="
}

main "$@"
