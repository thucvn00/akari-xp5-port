#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# scripts/gh_kernel_build.sh
# Trigger, watch, and download akari Kernel 4.9 GitHub Actions build via `gh` CLI
# Optional: Repack XZ2 boot.img with newly built Image.gz-dtb and bring-up cmdline.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${ROOT_DIR}/config/port.env"

DRY_RUN=0
REPACK_BOOT=0
SELINUX_PERMISSIVE_OVERRIDE=""

usage() {
  cat <<'EOF'
Usage: scripts/gh_kernel_build.sh [OPTIONS]

Options:
  --dry-run                  Validate gh CLI, config inputs, and print commands without triggering
  --selinux-permissive       Override workflow input selinux_permissive=true (BRING-UP ONLY)
  --selinux-enforcing        Override workflow input selinux_permissive=false (default)
  --repack-boot              After download, repack work/unpacked/xz2/boot.img -> out/boot_akari_ported.img (requires magiskboot)
  -h, --help                 Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --selinux-permissive) SELINUX_PERMISSIVE_OVERRIDE="true"; shift ;;
    --selinux-enforcing) SELINUX_PERMISSIVE_OVERRIDE="false"; shift ;;
    --repack-boot) REPACK_BOOT=1; shift ;;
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
LOG_FILE="${LOG_PATH}/gh_kernel_build_${TIMESTAMP}.log"
exec > >(tee -a "${LOG_FILE}") 2>&1

log()  { echo "[$(date +%H:%M:%S)] [INFO]  $*"; }
warn() { echo "[$(date +%H:%M:%S)] [WARN]  $*"; }
err()  { echo "[$(date +%H:%M:%S)] [ERROR] $*" >&2; }

repack_boot_image() {
  local kernel_dir="$1"
  local base_boot="${ROOT_DIR}/${WORK_DIR}/unpacked/xz2/boot.img"
  local new_kernel="${kernel_dir}/Image.gz-dtb"
  local out_boot="${ROOT_DIR}/${OUT_DIR}/boot_akari_ported.img"

  if [[ ! -f "${base_boot}" ]]; then
    err "Base XZ2 boot.img missing at: ${base_boot}. Run scripts/unpack_sony.sh first."
    return 1
  fi
  if [[ ! -f "${new_kernel}" ]]; then
    err "Built Image.gz-dtb not found in: ${kernel_dir}"
    return 1
  fi
  if ! command -v magiskboot >/dev/null 2>&1; then
    err "'magiskboot' not found in PATH. Provide magiskboot to repack boot.img safely."
    return 1
  fi

  local tmp_boot="${ROOT_DIR}/${WORK_DIR}/boot_repack_${TIMESTAMP}"
  mkdir -p "${tmp_boot}"
  (
    cd "${tmp_boot}"
    cp -f "${base_boot}" boot.img
    magiskboot unpack -h boot.img
    cp -f "${new_kernel}" kernel

    if [[ -f "${kernel_dir}/boot_repack_metadata.env" ]]; then
      # shellcheck disable=SC1090
      source "${kernel_dir}/boot_repack_metadata.env"
      if [[ -n "${EXTRA_CMDLINE:-}" ]] && [[ -f header ]]; then
        warn "Appending bring-up cmdline '${EXTRA_CMDLINE}' to boot header!"
        sed -i "s|^cmdline=\(.*\)|cmdline=\1 ${EXTRA_CMDLINE}|" header
      fi
    fi

    magiskboot repack boot.img "${out_boot}"
  )
  log "Repacked boot image ready: ${out_boot}"
  local bsz
  bsz="$(stat -c%s "${out_boot}")"
  if (( bsz > BOOT_MAX_BYTES )); then
    err "Repacked boot.img (${bsz} bytes) exceeds XZ2 boot partition limit (${BOOT_MAX_BYTES} bytes)!"
    return 1
  fi
  log "Boot image size verified: ${bsz} / ${BOOT_MAX_BYTES} bytes."
}

main() {
  log "=== GitHub Actions Kernel Builder for ${TARGET_CODENAME} (${VARIANT}) ==="

  local selinux_perm="false"
  if [[ -n "${SELINUX_PERMISSIVE_OVERRIDE}" ]]; then
    selinux_perm="${SELINUX_PERMISSIVE_OVERRIDE}"
  elif [[ "${SELINUX_MODE}" == "permissive" ]]; then
    selinux_perm="true"
  fi
  local bbr_bool="false"
  [[ "${ENABLE_BBR}" == "1" ]] && bbr_bool="true"

  if ! command -v gh >/dev/null 2>&1; then
    err "GitHub CLI ('gh') is not installed or not in PATH."
    [[ "${DRY_RUN}" -eq 1 ]] && exit 0 || exit 2
  fi

  # Validate required user-provided URLs (never fabricate URLs)
  local missing_cfg=()
  [[ -z "${GH_WORKFLOW_REPO}" ]] && missing_cfg+=("GH_WORKFLOW_REPO")
  [[ -z "${KERNEL_REPO_URL}" ]]  && missing_cfg+=("KERNEL_REPO_URL")
  [[ -z "${KERNEL_BRANCH}" ]]    && missing_cfg+=("KERNEL_BRANCH")
  [[ -z "${KERNEL_DEFCONFIG}" ]] && missing_cfg+=("KERNEL_DEFCONFIG")

  if [[ "${#missing_cfg[@]}" -gt 0 ]]; then
    err "Missing required configuration in config/port.env: ${missing_cfg[*]}"
    err "Set GH_WORKFLOW_REPO, KERNEL_REPO_URL, KERNEL_BRANCH, and KERNEL_DEFCONFIG to your actual repositories."
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      exit 1
    else
      warn "[DRY-RUN] Showing exact gh commands that would execute once config/port.env is filled."
    fi
  fi

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] gh auth status"
    log "[DRY-RUN] gh workflow run \"${GH_WORKFLOW_FILE}\" --repo \"${GH_WORKFLOW_REPO:-<GH_WORKFLOW_REPO>}\" --ref \"${GH_WORKFLOW_REF}\" \\"
    log "            -f kernel_repo_url=\"${KERNEL_REPO_URL:-<KERNEL_REPO_URL>}\" \\"
    log "            -f kernel_branch=\"${KERNEL_BRANCH:-<KERNEL_BRANCH>}\" \\"
    log "            -f defconfig=\"${KERNEL_DEFCONFIG}\" \\"
    log "            -f variant=\"${VARIANT}\" \\"
    log "            -f zram_algo=\"${ZRAM_COMP_ALGO}\" \\"
    log "            -f enable_bbr=\"${bbr_bool}\" \\"
    log "            -f selinux_permissive=\"${selinux_perm}\" \\"
    log "            -f toolchain_repo_url=\"${TOOLCHAIN_REPO_URL}\" \\"
    log "            -f toolchain_branch=\"${TOOLCHAIN_BRANCH}\""
    log "[DRY-RUN] gh run watch <RUN_ID> --repo \"${GH_WORKFLOW_REPO:-<GH_WORKFLOW_REPO>}\" --exit-status"
    log "[DRY-RUN] gh run download <RUN_ID> --repo \"${GH_WORKFLOW_REPO:-<GH_WORKFLOW_REPO>}\" --dir \"${ROOT_DIR}/${OUT_DIR}/kernel\""
    [[ "${REPACK_BOOT}" -eq 1 ]] && log "[DRY-RUN] Would repack work/unpacked/xz2/boot.img -> out/boot_akari_ported.img using magiskboot."
    exit 0
  fi

  log "Checking GitHub CLI authentication..."
  if ! gh auth status; then
    err "Not authenticated with GitHub CLI. Run 'gh auth login' first."
    exit 2
  fi

  if [[ "${selinux_perm}" == "true" ]]; then
    warn "Building BRING-UP kernel with selinux_permissive=true. Switch back to enforcing once boot/logcat is stabilized!"
  fi

  log "Dispatching workflow '${GH_WORKFLOW_FILE}' on repo '${GH_WORKFLOW_REPO}' (ref=${GH_WORKFLOW_REF})..."
  gh workflow run "${GH_WORKFLOW_FILE}" \
    --repo "${GH_WORKFLOW_REPO}" \
    --ref "${GH_WORKFLOW_REF}" \
    -f "kernel_repo_url=${KERNEL_REPO_URL}" \
    -f "kernel_branch=${KERNEL_BRANCH}" \
    -f "defconfig=${KERNEL_DEFCONFIG}" \
    -f "variant=${VARIANT}" \
    -f "zram_algo=${ZRAM_COMP_ALGO}" \
    -f "enable_bbr=${bbr_bool}" \
    -f "selinux_permissive=${selinux_perm}" \
    -f "toolchain_repo_url=${TOOLCHAIN_REPO_URL}" \
    -f "toolchain_branch=${TOOLCHAIN_BRANCH}"

  log "Waiting 5s for GitHub Actions to register the new workflow run..."
  sleep 5

  local run_id
  run_id="$(gh run list --repo "${GH_WORKFLOW_REPO}" --workflow "${GH_WORKFLOW_FILE}" --limit 1 --json databaseId --jq '.[0].databaseId')"
  if [[ -z "${run_id}" ]]; then
    err "Could not resolve triggered workflow run ID. Check GitHub Actions tab manually."
    exit 1
  fi
  log "Watching workflow run ID: ${run_id}"
  gh run watch "${run_id}" --repo "${GH_WORKFLOW_REPO}" --exit-status

  local dl_dir="${ROOT_DIR}/${OUT_DIR}/kernel/run_${run_id}"
  mkdir -p "${dl_dir}"
  log "Downloading artifacts into: ${dl_dir}"
  gh run download "${run_id}" --repo "${GH_WORKFLOW_REPO}" --dir "${dl_dir}"

  # Flatten first artifact subdir for convenience
  local artifact_sub
  artifact_sub="$(find "${dl_dir}" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
  [[ -z "${artifact_sub}" ]] && artifact_sub="${dl_dir}"
  log "Kernel artifacts ready in: ${artifact_sub}"
  ls -lh "${artifact_sub}"

  if [[ "${REPACK_BOOT}" -eq 1 ]]; then
    repack_boot_image "${artifact_sub}"
  fi

  log "=== gh_kernel_build finished successfully ==="
}

main "$@"
