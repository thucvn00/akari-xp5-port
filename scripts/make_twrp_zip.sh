#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# scripts/make_twrp_zip.sh
# Packages out/system_ported.img + out/boot_akari_ported.img + AVB-disabled vbmeta
# into an A/B-slot-aware TWRP flashable ZIP for Xperia XZ2 (akari / H8216).
#
# Key TWRP safety features:
#   - Streams system_ported.img.gz directly via `unzip -p | gzip -dc | dd`
#     (0 bytes written to /tmp -> safe on 4GB RAM XZ2!)
#   - Uses ZIP32 (member < 2 GiB) for maximum compatibility with TWRP busybox unzip
#   - Patches vbmeta AVB0 flags=0x03 (dm-verity + verification disabled)
#   - Strictly NEVER touches vendor, oem, modem, dsp, or dtbo
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${ROOT_DIR}/config/port.env"

DRY_RUN=0
GZIP_LEVEL="3"
OUT_ZIP=""
STAGE_DIR=""

usage() {
  cat <<'EOF'
Usage: scripts/make_twrp_zip.sh [OPTIONS]

Options:
  --out <path.zip>     Custom output ZIP path
  --gzip-level <1-9>   gzip compression level for system_ported.img (default: 3)
  --dry-run            Validate inputs and print plan without creating ZIP
  -h, --help           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT_ZIP="${2:?Missing ZIP path}"; shift 2 ;;
    --gzip-level) GZIP_LEVEL="${2:?Missing gzip level}"; shift 2 ;;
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

export TMPDIR="${TMPDIR:-/mnt/d/port_tmp}"
mkdir -p "${TMPDIR}" "${ROOT_DIR}/${LOG_DIR}" "${ROOT_DIR}/${OUT_DIR}"

TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
LOG_FILE="${ROOT_DIR}/${LOG_DIR}/make_twrp_zip_${TIMESTAMP}.log"
exec > >(tee -a "${LOG_FILE}") 2>&1

log()  { echo "[$(date +%H:%M:%S)] [INFO]  $*"; }
warn() { echo "[$(date +%H:%M:%S)] [WARN]  $*"; }
err()  { echo "[$(date +%H:%M:%S)] [ERROR] $*" >&2; }

SYS_IMG="${ROOT_DIR}/${OUT_DIR}/system_ported.img"
BOOT_IMG="${ROOT_DIR}/${OUT_DIR}/boot_akari_ported.img"
VBMETA_SRC="${ROOT_DIR}/${WORK_DIR}/unpacked/xz2/vbmeta.img"
VBMETA_PATCHED="${ROOT_DIR}/${OUT_DIR}/vbmeta_disabled.img"

MODE_TAG="enforcing"
[[ "${SELINUX_MODE}" == "permissive" ]] && MODE_TAG="bringup_permissive"
OUT_ZIP="${OUT_ZIP:-${ROOT_DIR}/${OUT_DIR}/Xperia5_A11_Port_${TARGET_CODENAME}_${VARIANT}_${MODE_TAG}.zip}"

main() {
  log "=== TWRP Flashable ZIP Builder (${TARGET_CODENAME}/${VARIANT}) ==="

  if [[ "${ALLOW_OEM_OVERWRITE}" != "0" ]]; then
    err "BLOCKED: ALLOW_OEM_OVERWRITE=${ALLOW_OEM_OVERWRITE} must be 0!"
    exit 10
  fi

  for f in "${SYS_IMG}" "${BOOT_IMG}" "${VBMETA_SRC}"; do
    if [[ ! -f "${f}" ]]; then
      err "Required input missing: ${f}"
      exit 1
    fi
  done

  local sys_bytes boot_bytes
  sys_bytes="$(stat -c%s "${SYS_IMG}")"
  boot_bytes="$(stat -c%s "${BOOT_IMG}")"

  if (( sys_bytes > SYSTEM_MAX_BYTES )); then
    err "system_ported.img (${sys_bytes}) exceeds XZ2 GPT ceiling (${SYSTEM_MAX_BYTES})!"
    exit 20
  fi
  if (( boot_bytes > BOOT_MAX_BYTES )); then
    err "boot_akari_ported.img (${boot_bytes}) exceeds XZ2 boot ceiling (${BOOT_MAX_BYTES})!"
    exit 21
  fi

  log "Inputs verified:"
  log "  system : ${SYS_IMG} (${sys_bytes} bytes <= ${SYSTEM_MAX_BYTES})"
  log "  boot   : ${BOOT_IMG} (${boot_bytes} bytes <= ${BOOT_MAX_BYTES})"
  log "  vbmeta : ${VBMETA_SRC}"
  log "  output : ${OUT_ZIP}"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would patch vbmeta AVB0 flags=0x03 -> ${VBMETA_PATCHED}"
    log "[DRY-RUN] Would gzip -${GZIP_LEVEL} system_ported.img -> ${TMPDIR}/twrp_stage/images/system_ported.img.gz"
    log "[DRY-RUN] Would generate A/B streaming META-INF/com/google/android/update-binary and build ${OUT_ZIP}"
    exit 0
  fi

  # 1. Patch vbmeta AVB0 flags -> 0x00000003 (disable-verity + disable-verification)
  log "Patching vbmeta AVB0 flags (0x03) -> ${VBMETA_PATCHED}"
  python3 - "${VBMETA_SRC}" "${VBMETA_PATCHED}" <<'PYEOF'
import struct, sys
src, dst = sys.argv[1], sys.argv[2]
data = bytearray(open(src, "rb").read())
if data[:4] != b"AVB0":
    raise ValueError(f"Invalid vbmeta magic: {data[:4]!r}")
struct.pack_into(">I", data, 120, 0x00000003)
open(dst, "wb").write(data)
print(f"[INFO] Patched {dst} (len={len(data)}, flags@120=0x00000003)")
PYEOF

  STAGE_DIR="${TMPDIR}/twrp_stage_${TIMESTAMP}"
  trap '[[ -n "${STAGE_DIR}" ]] && rm -rf "${STAGE_DIR}"' EXIT
  local stage_dir="${STAGE_DIR}"
  mkdir -p "${stage_dir}/META-INF/com/google/android" "${stage_dir}/images"

  # 2. Compress system_ported.img -> system_ported.img.gz (kept < 2 GiB, streamed directly in TWRP!)
  local sys_gz="${stage_dir}/images/system_ported.img.gz"
  log "Compressing system_ported.img with gzip -${GZIP_LEVEL} -> ${sys_gz}..."
  gzip "-${GZIP_LEVEL}" -c "${SYS_IMG}" > "${sys_gz}"
  local gz_bytes
  gz_bytes="$(stat -c%s "${sys_gz}")"
  log "Compressed system_ported.img.gz: ${gz_bytes} bytes ($(awk -v b="${gz_bytes}" 'BEGIN{printf "%.2f", b/1048576}') MiB)"

  cp -f "${BOOT_IMG}" "${stage_dir}/images/boot_akari_ported.img"
  cp -f "${VBMETA_PATCHED}" "${stage_dir}/images/vbmeta_disabled.img"

  # 3. Generate TWRP updater-script (dummy placeholder) & A/B streaming update-binary
  cat <<'EOF' > "${stage_dir}/META-INF/com/google/android/updater-script"
#TWRP-SHELL-INSTALLER
EOF

  cat <<EOF > "${stage_dir}/META-INF/com/google/android/update-binary"
#!/sbin/sh
# ==============================================================================
# Xperia 5 (Android 11) -> Xperia XZ2 (akari / H8216) TWRP A/B Flasher
# Streams system directly to active A/B slot (0 bytes /tmp overflow on 4GB RAM)
# NEVER touches vendor, oem, modem, dsp, or dtbo!
# ==============================================================================

OUTFD="\$2"
ZIPFILE="\$3"
EXPECTED_SYS_BYTES="${sys_bytes}"
EXPECTED_BOOT_BYTES="${boot_bytes}"
PORT_VARIANT="${VARIANT}"
PORT_SELINUX="${SELINUX_MODE}"

ui_print() {
  if [ -n "\$OUTFD" ] && [ "\$OUTFD" -gt 0 ] 2>/dev/null; then
    echo "ui_print \$1" >&"\$OUTFD"
    echo "ui_print" >&"\$OUTFD"
  else
    echo "\$1"
  fi
}

abort() {
  ui_print " "
  ui_print "[ERROR] \$1"
  ui_print "Aborting safely - no further writes performed."
  exit 1
}

ui_print "================================================"
ui_print " Xperia 5 (A11) -> Xperia XZ2 (akari) Port"
ui_print " Variant : \${PORT_VARIANT} | SELinux: \${PORT_SELINUX}"
ui_print " Safety  : Keeps stock XZ2 vendor/oem/modem!"
ui_print "================================================"

# 1. Verify target device is Xperia XZ2 (akari)
DEV="\$(getprop ro.product.device 2>/dev/null) \$(getprop ro.build.product 2>/dev/null) \$(getprop ro.product.vendor.device 2>/dev/null) \$(getprop ro.product.model 2>/dev/null)"
case "\$DEV" in
  *akari*|*H8216*|*H8266*|*H8276*|*H8296*|*SOV37*|*SO-03K*|*702SO*)
    ui_print "[OK] Target device verified: \$DEV"
    ;;
  *)
    abort "Device mismatch! Detected '\$DEV' (expected Xperia XZ2 / akari)."
    ;;
esac

# 2. Verify required recovery binaries
for bin in unzip gzip dd; do
  command -v "\$bin" >/dev/null 2>&1 || abort "Missing required recovery tool: \$bin"
done

# 3. Detect active A/B slot
SLOT="\$(getprop ro.boot.slot_suffix 2>/dev/null)"
if [ -z "\$SLOT" ]; then
  SLOT="\$(sed -n 's/.*androidboot.slot_suffix=\(_[ab]\).*/\1/p' /proc/cmdline 2>/dev/null)"
fi
case "\$SLOT" in
  _a|_b)
    ui_print "[OK] Active A/B slot: \$SLOT"
    ;;
  *)
    abort "Could not detect valid A/B slot_suffix (got '\$SLOT')."
    ;;
esac

# 4. Locate by-name block directory
BYNAME=""
for d in /dev/block/bootdevice/by-name /dev/block/platform/soc/1d84000.ufshc/by-name; do
  if [ -d "\$d" ]; then
    BYNAME="\$d"
    break
  fi
done
[ -n "\$BYNAME" ] || abort "Could not locate UFS by-name partition directory."

SYS_DEV="\${BYNAME}/system\${SLOT}"
BOOT_DEV="\${BYNAME}/boot\${SLOT}"
VBMETA_A="\${BYNAME}/vbmeta_a"
VBMETA_B="\${BYNAME}/vbmeta_b"

[ -e "\$SYS_DEV" ]  || abort "Missing block device: \$SYS_DEV"
[ -e "\$BOOT_DEV" ] || abort "Missing block device: \$BOOT_DEV"

# 5. Verify GPT system partition size >= system_ported.img
if command -v blockdev >/dev/null 2>&1; then
  PART_BYTES="\$(blockdev --getsize64 "\$SYS_DEV" 2>/dev/null || echo 0)"
  if [ "\$PART_BYTES" -gt 0 ] && [ "\$PART_BYTES" -lt "\$EXPECTED_SYS_BYTES" ]; then
    abort "Target \$SYS_DEV (\$PART_BYTES B) is smaller than system image (\$EXPECTED_SYS_BYTES B)!"
  fi
  ui_print "[OK] Target system\${SLOT} size: \$PART_BYTES bytes"
fi

# 6. Unmount system mountpoints cleanly before block write
for mp in /system_root /system /product /system_ext; do
  umount "\$mp" 2>/dev/null || true
done

# 7. Flash AVB-disabled vbmeta to both slots
ui_print "-> Flashing AVB-disabled vbmeta (slot a & b)..."
if [ -e "\$VBMETA_A" ]; then
  unzip -p "\$ZIPFILE" images/vbmeta_disabled.img | dd of="\$VBMETA_A" bs=4096 2>/dev/null || abort "Failed flashing vbmeta_a"
fi
if [ -e "\$VBMETA_B" ]; then
  unzip -p "\$ZIPFILE" images/vbmeta_disabled.img | dd of="\$VBMETA_B" bs=4096 2>/dev/null || abort "Failed flashing vbmeta_b"
fi

# 8. Flash ported akari Kernel 4.9 boot image to active slot
ui_print "-> Flashing akari boot image to boot\${SLOT}..."
unzip -p "\$ZIPFILE" images/boot_akari_ported.img | dd of="\$BOOT_DEV" bs=1048576 2>/dev/null || abort "Failed flashing boot\${SLOT}"

# 9. Stream system_ported.img.gz directly to system slot (zero /tmp usage!)
ui_print "-> Streaming Xperia 5 A11 system to system\${SLOT}..."
ui_print "   (Takes ~1-2 minutes, please do NOT power off)"
STATUS_FILE="/tmp/.akari_flash_rc"
rm -f "\$STATUS_FILE"
(
  unzip -p "\$ZIPFILE" images/system_ported.img.gz | gzip -dc
  echo \$? > "\$STATUS_FILE"
) | dd of="\$SYS_DEV" bs=1048576 2>/dev/null || abort "dd failed writing system\${SLOT}!"

GZ_RC="\$(cat "\$STATUS_FILE" 2>/dev/null || echo 1)"
rm -f "\$STATUS_FILE"
[ "\$GZ_RC" = "0" ] || abort "Decompression failed during system stream (rc=\$GZ_RC)!"

sync
ui_print "================================================"
ui_print " FLASH COMPLETE (slot \${SLOT})!"
ui_print " - Stock XZ2 vendor/oem/modem kept UNTOUCHED."
ui_print " - If coming from Stock/another ROM:"
ui_print "   Go to Wipe -> Format Data -> type 'yes'"
ui_print "   before Reboot -> System."
ui_print "================================================"
exit 0
EOF
  chmod 755 "${stage_dir}/META-INF/com/google/android/update-binary"

  # 4. Pack into ZIP32-compatible TWRP archive using Python zipfile
  log "Packing TWRP ZIP -> ${OUT_ZIP}..."
  python3 - "${stage_dir}" "${OUT_ZIP}" <<'PYEOF'
import os, sys, zipfile

stage_dir, out_zip = sys.argv[1], sys.argv[2]
os.makedirs(os.path.dirname(os.path.abspath(out_zip)), exist_ok=True)
tmp_zip = out_zip + ".tmp"

with zipfile.ZipFile(tmp_zip, "w", allowZip64=False) as zf:
    # Small metadata/scripts compressed
    for rel in (
        "META-INF/com/google/android/update-binary",
        "META-INF/com/google/android/updater-script",
        "images/vbmeta_disabled.img",
    ):
        fp = os.path.join(stage_dir, rel)
        zi = zipfile.ZipInfo(rel)
        zi.compress_type = zipfile.ZIP_DEFLATED
        zi.external_attr = (0o755 if rel.endswith("update-binary") else 0o644) << 16
        with open(fp, "rb") as f:
            zf.writestr(zi, f.read())

    # Boot image (deflate) and pre-gzipped system image (STORE for fast TWRP streaming!)
    zf.write(os.path.join(stage_dir, "images/boot_akari_ported.img"), "images/boot_akari_ported.img", compress_type=zipfile.ZIP_DEFLATED)
    zf.write(os.path.join(stage_dir, "images/system_ported.img.gz"), "images/system_ported.img.gz", compress_type=zipfile.ZIP_STORED)

os.replace(tmp_zip, out_zip)
sz = os.path.getsize(out_zip)
print(f"[INFO] Created TWRP ZIP: {out_zip} ({sz} bytes / {sz/1048576:.2f} MiB)")
PYEOF

  log "Verifying ZIP integrity (unzip -t)..."
  unzip -t "${OUT_ZIP}"
  log "=== TWRP ZIP ready: ${OUT_ZIP} ==="
}

main "$@"
