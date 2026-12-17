#!/bin/bash
# Container entrypoint: starts the FlexRAN L1 application in xRAN mode, as 'bin/nr5g/gnb/l1/base/l1.sh' does on the host.
#
# The configuration files baked into the image are replaced by the phycfg_xran.xml and xrancfg_sub6.xml files found
# in FLEXRAN_CONFIG_DIR (default /config), if any. Then, the PHYCFG_<tag> and XRANCFG_<tag> environment variables
# override single parameters of the configuration files (cores, PCIe addresses, MAC addresses, etc.), see
# apply_config_overrides.sh. Extra arguments are passed to l1app, bypassing the launcher.
#
# The host settings applied by the FlexRAN bin/nr5g/gnb/l1/l1.sh (real-time throttling, IRQ affinity, etc.) are not
# namespaced, so they must be applied on the host with bin/base_l1_host_setup.sh. Without arguments, the launcher
# of the BASE directory is run, which does not apply them.
set -euo pipefail

FLEXRAN_DIR="${FLEXRAN_ROOT:-/opt/flexran}"
L1_DIR="${FLEXRAN_DIR}/bin/nr5g/gnb/l1"
CONFIG_DIR="${FLEXRAN_CONFIG_DIR:-/config}"
# The launcher and the default configuration files are the ones of bin/nr5g/gnb/l1/base of the FlexRAN tree.
BASE_SUBDIR="base"
PHYCFG_FILE="phycfg_xran.xml"
XRANCFG_FILE="xrancfg_sub6.xml"

# Refuse to start on a CPU that does not support the ISA the l1app of this image was built for, instead of failing
# later with an illegal instruction. check_platform.sh, run on the host, tells which image to use.
if [[ "${FLEXRAN_SKIP_ISA_CHECK:-0}" != "1" && -f "${FLEXRAN_DIR}/isa" && -f "${FLEXRAN_DIR}/isa_profiles.sh" ]]; then
  # shellcheck disable=SC1091
  source "${FLEXRAN_DIR}/isa_profiles.sh"
  IMAGE_ISA="$(cat "${FLEXRAN_DIR}/isa")"
  missing="$(isa_missing_flags "$IMAGE_ISA" | tr '\n' ' ')"
  if [[ -n "$missing" ]]; then
    echo "error: this image is built for the ISA '${IMAGE_ISA}' (${ISA_DESC[$IMAGE_ISA]}), which this CPU does not support:" >&2
    echo "       missing CPU features: ${missing}" >&2
    best="$(isa_best_supported || true)"
    if [[ -n "$best" ]]; then
      echo "       use the image of the ISA '${best}' (tag ${POD_IMAGE_BASE}-${best}), or a lower one" >&2
    fi
    exit 1
  fi
  echo "ISA ${IMAGE_ISA}: supported by this CPU"
fi

cd "$L1_DIR"

for f in "$PHYCFG_FILE" "$XRANCFG_FILE"; do
  if [[ -f "${CONFIG_DIR}/${f}" ]]; then
    echo "Using ${CONFIG_DIR}/${f}"
    cp -f "${CONFIG_DIR}/${f}" "${BASE_SUBDIR}/${f}"
  else
    echo "Using the default ${f} of the image"
  fi
done

# The L1 logs (PhyStats, phy_tracelog, ...) are written to a directory that the host mounts, so that they outlive the
# container. They are disabled in the BASE configuration: the L1 only writes to L1LogPath when TimePathEnable is 1, and
# then adds the start time to the file names. Set before the overrides, so that PHYCFG_L1LogPath can still replace them.
L1_LOG_DIR="${L1_LOG_DIR:-/var/log/flexran-l1}"
mkdir -p "$L1_LOG_DIR"

# Sets a <tag> element of the phycfg file, adding it to <PhyLogs> if the file does not have it.
set_phycfg_element() {
  local tag="$1" file="${BASE_SUBDIR}/${PHYCFG_FILE}" value
  value="$(printf '%s' "$2" | sed -e 's/[\\&|]/\\&/g')"
  if grep -q "^[[:space:]]*<${tag}>" "$file"; then
    sed -i "s|^\([[:space:]]*\)<${tag}>[^<]*</${tag}>|\1<${tag}>${value}</${tag}>|" "$file"
  elif grep -q "^[[:space:]]*<PhyLogs>" "$file"; then
    sed -i "/^[[:space:]]*<PhyLogs>/a\\        <${tag}>${value}</${tag}>" "$file"
  else
    sed -i "/^[[:space:]]*<PhyConfig>/a\\    <${tag}>${value}</${tag}>" "$file"
  fi
}
set_phycfg_element TimePathEnable 1
set_phycfg_element L1LogPath "$L1_LOG_DIR"
echo "L1 logs saved in ${L1_LOG_DIR}"

"${FLEXRAN_DIR}/apply_config_overrides.sh" "${BASE_SUBDIR}/${PHYCFG_FILE}" "${BASE_SUBDIR}/${XRANCFG_FILE}"

if ! grep -q " hugetlbfs " /proc/mounts; then
  echo "error: no hugetlbfs mount found. Mount the host huge page directory (e.g. /dev/hugepages) at the same path" >&2
  exit 1
fi
if [[ ! -e /dev/vfio/vfio ]]; then
  echo "error: /dev/vfio/vfio not found. Pass the VFIO container and the fronthaul and FEC VF group devices" >&2
  exit 1
fi

ulimit -c unlimited

# Without arguments, run the same launcher as on the host (it pins the main thread to the system thread core, and
# PRINT_VERBOSE=1 enables the start-up and shutdown prints of l1app, they are muted by default).
if [[ $# -eq 0 ]]; then
  exec "./${BASE_SUBDIR}/l1.sh"
fi

# With arguments, l1app is started directly with them, as l1.sh does.
L1_CMD=()
core="$(grep -o -P '(?<=systemThread>).*(?=, \d+, \d+)' "${BASE_SUBDIR}/${PHYCFG_FILE}" || true)"
if [[ -n "$core" ]]; then
  L1_CMD=(taskset -c "$core")
fi
L1_CMD+=(./l1app "--cfgfile=${BASE_SUBDIR}/${PHYCFG_FILE}" "--xranfile=${BASE_SUBDIR}/${XRANCFG_FILE}" "--printverbose=${PRINT_VERBOSE:-0}" "$@")

echo ">> Running... ${L1_CMD[*]}"
exec "${L1_CMD[@]}"
