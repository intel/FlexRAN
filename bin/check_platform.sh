#!/bin/bash
# Checks the platform and tells which FlexRAN L1 pods (one per ISA, see isa_profiles.sh) can run on it, so that the
# appropriate one is chosen. The pod to use is the one of the highest ISA that the CPU supports.
#
# Usage: check_platform.sh [-b] [-c <isa>] [-t <image base>] [-E <engine>] [-C <cpuinfo file>]
#   no option  prints the platform, the pods that can run on it and the recommended one;
#   -b         prints only the ISA of the recommended pod, to be used by scripts;
#   -c <isa>   prints the result when run in a terminal; exits with 0 if the ISA can run on the platform;
#   -t <base>  image tag base. Default: ${POD_IMAGE_BASE} of isa_profiles.sh, the image tag being <base>-<isa>;
#   -E <eng>   container engine used to look for the images, podman or docker. Default: podman if installed;
#   -C <file>  CPU information file. Default: /proc/cpuinfo.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_DIR="$(cd "${SCRIPT_DIR}/../common" && pwd)"
# shellcheck source=../common/isa_profiles.sh
source "${COMMON_DIR}/isa_profiles.sh"

usage() {
  sed -n '/^# Usage:/,/^set -/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'
  exit "${1:-0}"
}

BEST_ONLY=0
CHECK_ISA=""
ENGINE=""

while getopts "bc:t:E:C:h" opt; do
  case "$opt" in
    b) BEST_ONLY=1 ;;
    c) CHECK_ISA="$OPTARG" ;;
    t) POD_IMAGE_BASE="$OPTARG" ;;
    E) ENGINE="$OPTARG" ;;
    C) export CPUINFO_FILE="$OPTARG" ;;
    h) usage 0 ;;
    *) usage 1 ;;
  esac
done

if [[ -n "${CPUINFO_FILE:-}" && ! -r "$CPUINFO_FILE" ]]; then
  echo "error: $CPUINFO_FILE not found" >&2
  exit 1
fi

if [[ -n "$CHECK_ISA" ]]; then
  if ! isa_is_valid "$CHECK_ISA"; then
    echo "error: unknown ISA '$CHECK_ISA', expected one of: ${ISA_LIST[*]}" >&2
    exit 2
  fi
  mapfile -t missing_list < <(isa_missing_flags "$CHECK_ISA")
  if [[ ${#missing_list[@]} -eq 0 ]]; then
    [[ ! -t 1 ]] || echo "ISA $CHECK_ISA: supported by this CPU"
    exit 0
  fi
  if [[ -t 1 ]]; then
    echo "ISA $CHECK_ISA: not supported by this CPU"
    echo "Missing CPU features: ${missing_list[*]}"
  fi
  exit 1
fi

BEST="$(isa_best_supported || true)"

if [[ "$BEST_ONLY" -eq 1 ]]; then
  if [[ -z "$BEST" ]]; then
    echo "error: this CPU does not support any ISA of the FlexRAN L1 pods (needs ${ISA_LIST[0]} at least)" >&2
    exit 1
  fi
  echo "$BEST"
  exit 0
fi

if [[ -z "$ENGINE" ]]; then
  if command -v podman >/dev/null 2>&1; then
    ENGINE=podman
  elif command -v docker >/dev/null 2>&1; then
    ENGINE=docker
  fi
fi

# Tests whether the image of the given tag is in the local image store of the engine.
image_present() {
  case "$ENGINE" in
    podman) podman image exists "$1" 2>/dev/null ;;
    docker) docker image inspect "$1" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

cpuinfo="${CPUINFO_FILE:-/proc/cpuinfo}"
model="$(grep -m1 '^model name' "$cpuinfo" | cut -d: -f2- | sed 's/^[[:space:]]*//' || true)"
cpus="$(grep -c '^processor' "$cpuinfo" || true)"
echo "Platform: ${model:-unknown CPU}, ${cpus} logical CPUs"
echo
printf '%-8s %-30s %-10s %-9s %s\n' "ISA" "Pod image" "Runs here" "Built" "Missing CPU features"
for isa in "${ISA_LIST[@]}"; do
  tag="$(isa_image_tag "$isa")"
  mapfile -t missing_list < <(isa_missing_flags "$isa")
  if [[ ${#missing_list[@]} -eq 0 ]]; then
    runs="yes"
    missing="-"
  else
    runs="no"
    missing="${missing_list[*]:0:5}"
    [[ ${#missing_list[@]} -gt 5 ]] && missing+=" (+$((${#missing_list[@]} - 5)) more)"
  fi
  if [[ -z "$ENGINE" ]]; then
    built="n/a"
  elif image_present "$tag"; then
    built="yes"
  else
    built="no"
  fi
  printf '%-8s %-30s %-10s %-9s %s\n' "$isa" "$tag" "$runs" "$built" "$missing"
done
echo
for isa in "${ISA_LIST[@]}"; do
  printf '  %-8s %s\n' "$isa" "${ISA_DESC[$isa]}"
done
echo

if [[ -z "$BEST" ]]; then
  echo "No pod of this version can run on this platform: it needs at least ${ISA_LIST[0]} (${ISA_DESC[${ISA_LIST[0]}]})."
  exit 1
fi

echo "Recommended pod: $(isa_image_tag "$BEST") (the highest ISA this CPU supports, $BEST)"
echo "The pods of the lower ISAs also run here, but slower."
if ! grep -q " hugetlbfs " /proc/mounts 2>/dev/null; then
  echo "Note: no huge page mount found, the pod needs 1 GB huge pages mounted on /dev/hugepages."
fi
if [[ ! -e /dev/vfio/vfio ]]; then
  echo "Note: /dev/vfio/vfio not found, the fronthaul and FEC VFs must be bound to vfio-pci."
fi
