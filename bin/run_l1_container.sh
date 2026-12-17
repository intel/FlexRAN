#!/usr/bin/env bash
# Runs the FlexRAN L1 image with podman or docker. The O-DU runs outside the container, on the host or in another
# container, and attaches to the L1 as a DPDK secondary process. For that, the container shares with the host:
#  - the huge page directory, mounted at the same path, holding the DPDK memory and the WLS shared memory;
#  - the DPDK runtime directory /var/run/dpdk, holding the DPDK configuration of the L1 (file prefix).
# The L1 runs as root, as the DPDK runtime and huge page files are only accessible to their owner, which must be the
# same user as the O-DU.
#
# The image is the one of the ISA given with -I, or else the one of the highest ISA that the CPU supports among the
# images that are built (see check_platform.sh). An image of an ISA that the CPU does not support is not started.
#
# Single parameters of the L1 configuration files (cores, PCIe addresses, MAC addresses, etc.) are overridden with
# PHYCFG_<tag>=<value> and XRANCFG_<tag>=<value> settings, given with -o or in a file given with -f (see
# apply_config_overrides.sh). The VFIO devices of the vfio-pci bound devices found in the resulting configuration
# (fronthaul VFs, FEC VF, DPDK ports) are passed to the container.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_DIR="$(cd "${SCRIPT_DIR}/../common" && pwd)"
# shellcheck source=../common/isa_profiles.sh
source "${COMMON_DIR}/isa_profiles.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] [-- <l1app arguments>]

Options:
  -I <isa>     ISA of the image to run (${ISA_LIST[*]}), tag $(isa_image_tag "<isa>"). Default: the highest ISA
               that the CPU supports among the built images, see check_platform.sh.
  -i <image>   Image, instead of the one of an ISA.
  -c <dir>     Directory holding phycfg_xran.xml and xrancfg_sub6.xml, mounted in the container. Default: the
               configuration baked into the image.
  -x <dir>     Copy the default phycfg_xran.xml and xrancfg_sub6.xml of the image to <dir>, to use as a reference
               or as the start of a configuration for -c, and exit.
  -o <k>=<v>   Configuration parameter override, PHYCFG_<tag>=<value> or XRANCFG_<tag>=<value>. Can be repeated,
               e.g. -o PHYCFG_systemThread="10, 0, 0" -o XRANCFG_PciBusAddoRu0Vf0=0000:3f:19.0.
  -f <file>    File with configuration parameter overrides, one <name>=<value> per line, '#' starts a comment.
  -n <name>    Container name. Default: flexran-l1.
  -E <engine>  Container engine, podman or docker. Default: podman if installed, otherwise docker.
  -H <dir>     Host huge page directory. Default: /dev/hugepages.
  -l <dir>     Host directory receiving the L1 logs, mounted in the container. Default: /var/log/flexran-l1.
  -p           Run a privileged container instead of passing the VFIO devices and capabilities.
  -d           Run detached instead of attached to the terminal.
  -h           Show this help.
EOF
  exit "${1:-0}"
}

IMAGE=""
ISA=""
CONFIG_DIR=""
EXPORT_DIR=""
NAME="flexran-l1"
ENGINE=""
HUGEPAGE_DIR="/dev/hugepages"
LOG_DIR="/var/log/flexran-l1"
PRIVILEGED=0
DETACH=0
OVERRIDES=()

# Adds a configuration parameter override, checking its name.
add_override() {
  if [[ ! "$1" =~ ^(PHYCFG|XRANCFG)_[A-Za-z][A-Za-z0-9_]*= ]]; then
    echo "error: invalid configuration override '$1', expected PHYCFG_<tag>=<value> or XRANCFG_<tag>=<value>" >&2
    exit 1
  fi
  OVERRIDES+=("$1")
}

while getopts "I:i:c:x:o:f:n:E:H:l:pdh" opt; do
  case "$opt" in
    I) ISA="$OPTARG" ;;
    i) IMAGE="$OPTARG" ;;
    c) CONFIG_DIR="$OPTARG" ;;
    x) EXPORT_DIR="$OPTARG" ;;
    o) add_override "$OPTARG" ;;
    f)
      if [[ ! -f "$OPTARG" ]]; then
        echo "error: $OPTARG not found" >&2
        exit 1
      fi
      while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(echo "${line%%#*}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        [[ -z "$line" ]] && continue
        # Values may be quoted, e.g. PHYCFG_systemThread="10, 0, 0".
        value="${line#*=}"
        if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then
          value="${BASH_REMATCH[1]}"
        fi
        add_override "${line%%=*}=${value}"
      done <"$OPTARG"
      ;;
    n) NAME="$OPTARG" ;;
    E) ENGINE="$OPTARG" ;;
    H) HUGEPAGE_DIR="$OPTARG" ;;
    l) LOG_DIR="$OPTARG" ;;
    p) PRIVILEGED=1 ;;
    d) DETACH=1 ;;
    h) usage 0 ;;
    *) usage 1 ;;
  esac
done
shift $((OPTIND - 1))

if [[ "$EUID" -ne 0 ]]; then
  echo "error: run as root" >&2
  exit 1
fi

if [[ -z "$ENGINE" ]]; then
  if command -v podman >/dev/null 2>&1; then
    ENGINE=podman
  elif command -v docker >/dev/null 2>&1; then
    ENGINE=docker
  else
    echo "error: neither podman nor docker is installed" >&2
    exit 1
  fi
fi

# Tests whether the image of the given tag is in the local image store.
image_present() {
  case "$ENGINE" in
    podman) podman image exists "$1" 2>/dev/null ;;
    *) docker image inspect "$1" >/dev/null 2>&1 ;;
  esac
}

if [[ -n "$ISA" && -n "$IMAGE" ]]; then
  echo "error: give an ISA (-I) or an image (-i), not both" >&2
  exit 1
fi
if [[ -n "$ISA" ]]; then
  if ! isa_is_valid "$ISA"; then
    echo "error: unknown ISA '$ISA', expected one of: ${ISA_LIST[*]}" >&2
    exit 1
  fi
  IMAGE="$(isa_image_tag "$ISA")"
elif [[ -z "$IMAGE" ]]; then
  for ((i = ${#ISA_LIST[@]} - 1; i >= 0; i--)); do
    if isa_is_supported "${ISA_LIST[$i]}" && image_present "$(isa_image_tag "${ISA_LIST[$i]}")"; then
      ISA="${ISA_LIST[$i]}"
      IMAGE="$(isa_image_tag "$ISA")"
      echo "Using the image ${IMAGE}, the highest ISA supported by this CPU among the built images"
      break
    fi
  done
  if [[ -z "$IMAGE" ]]; then
    echo "error: no image of an ISA supported by this CPU is built, see ${SCRIPT_DIR}/check_platform.sh" >&2
    exit 1
  fi
fi

# The ISA of the image, to refuse to start it on a CPU that does not support it.
if [[ -z "$ISA" ]]; then
  ISA="$("$ENGINE" image inspect --format '{{ index .Config.Labels "com.intel.flexran.l1.isa" }}' "$IMAGE" 2>/dev/null || true)"
fi
if [[ -n "$ISA" ]] && isa_is_valid "$ISA" && ! isa_is_supported "$ISA"; then
  echo "error: the image $IMAGE is built for the ISA '$ISA', which this CPU does not support, missing CPU features:" \
    "$(isa_missing_flags "$ISA" | tr '\n' ' ')" >&2
  echo "       run ${SCRIPT_DIR}/check_platform.sh to find the image to use" >&2
  exit 1
fi

if [[ -n "$EXPORT_DIR" ]]; then
  mkdir -p "$EXPORT_DIR"
  for f in phycfg_xran.xml xrancfg_sub6.xml; do
    "$ENGINE" run --rm --entrypoint cat "$IMAGE" "/opt/flexran/bin/nr5g/gnb/l1/base/${f}" >"${EXPORT_DIR}/${f}"
    echo "Wrote ${EXPORT_DIR}/${f}"
  done
  exit 0
fi

if ! grep -q " ${HUGEPAGE_DIR} hugetlbfs " /proc/mounts; then
  echo "error: ${HUGEPAGE_DIR} is not a hugetlbfs mount" >&2
  exit 1
fi
mkdir -p /var/run/dpdk "$LOG_DIR"
LOG_DIR="$(cd "$LOG_DIR" && pwd)"

# The L1 logs go to /var/log/flexran-l1 in the container (L1_LOG_DIR, see entrypoint.sh), kept on the host.
ARGS=(run --rm --name "$NAME" --network none
  -v "${HUGEPAGE_DIR}:${HUGEPAGE_DIR}"
  -v /var/run/dpdk:/var/run/dpdk
  -v "${LOG_DIR}:/var/log/flexran-l1"
  --ulimit memlock=-1:-1
  --ulimit core=-1:-1)

if [[ "$DETACH" -eq 1 ]]; then
  ARGS+=(-d -t)
else
  ARGS+=(-it)
fi

if [[ -n "$CONFIG_DIR" ]]; then
  CONFIG_DIR="$(cd "$CONFIG_DIR" && pwd)"
  for f in phycfg_xran.xml xrancfg_sub6.xml; do
    if [[ ! -f "${CONFIG_DIR}/${f}" ]]; then
      echo "error: ${CONFIG_DIR}/${f} not found" >&2
      exit 1
    fi
  done
  ARGS+=(-v "${CONFIG_DIR}:/config:ro")
fi

for override in "${OVERRIDES[@]}"; do
  ARGS+=(-e "$override")
done

# PRINT_VERBOSE=1 enables the start-up and shutdown prints of l1app, see entrypoint.sh.
if [[ -n "${PRINT_VERBOSE:-}" ]]; then
  ARGS+=(-e "PRINT_VERBOSE=${PRINT_VERBOSE}")
fi

# Configuration used by the L1: the given or baked configuration files, with the overrides applied.
CONFIG_TMP="$(mktemp -d)"
trap 'rm -rf "$CONFIG_TMP"' EXIT
if [[ -n "$CONFIG_DIR" ]]; then
  cp "${CONFIG_DIR}/phycfg_xran.xml" "${CONFIG_DIR}/xrancfg_sub6.xml" "$CONFIG_TMP/"
else
  for f in phycfg_xran.xml xrancfg_sub6.xml; do
    "$ENGINE" run --rm --entrypoint cat "$IMAGE" "/opt/flexran/bin/nr5g/gnb/l1/base/${f}" >"${CONFIG_TMP}/${f}"
  done
fi
if [[ ${#OVERRIDES[@]} -gt 0 ]]; then
  env "${OVERRIDES[@]}" "${SCRIPT_DIR}/apply_config_overrides.sh" "${CONFIG_TMP}/phycfg_xran.xml" \
    "${CONFIG_TMP}/xrancfg_sub6.xml"
fi

if [[ "$PRIVILEGED" -eq 1 ]]; then
  ARGS+=(--privileged)
else
  # Real-time scheduling, memory locking and huge page NUMA policies.
  ARGS+=(--cap-add SYS_NICE --cap-add IPC_LOCK)

  # PCI devices of the configuration (fronthaul VFs, FEC VF, DPDK ports) bound to vfio-pci.
  config_text="$(cat "${CONFIG_TMP}/phycfg_xran.xml" "${CONFIG_TMP}/xrancfg_sub6.xml")"
  ARGS+=(--device /dev/vfio/vfio)
  declare -A groups
  while read -r bdf; do
    dev="/sys/bus/pci/devices/${bdf}"
    [[ -e "$dev" ]] || continue
    [[ "$(basename "$(readlink -f "${dev}/driver" 2>/dev/null)")" == "vfio-pci" ]] || continue
    group="$(basename "$(readlink -f "${dev}/iommu_group")")"
    if [[ -z "${groups[$group]:-}" ]]; then
      groups[$group]="$bdf"
      ARGS+=(--device "/dev/vfio/${group}")
      echo "Passing ${bdf} (VFIO group ${group})"
    fi
  done < <(echo "$config_text" | grep -v "<!--" | grep -oE '>[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]<' |
           tr -d '<>' | grep -v '^0000:00:00\.0$' | sort -u)
  if [[ ${#groups[@]} -eq 0 ]]; then
    echo "error: no vfio-pci device found in the L1 configuration" >&2
    exit 1
  fi
fi

rm -rf "$CONFIG_TMP"
trap - EXIT
exec "$ENGINE" "${ARGS[@]}" "$IMAGE" "$@"
