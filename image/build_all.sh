#!/bin/bash
# Builds the FlexRAN L1 images of all the ISAs (see isa_profiles.sh), one image per ISA, with build_image.sh.
#
# Each ISA is built from its own FlexRAN tree, with its own environment script. By default, the trees are looked for
# in the directory that holds the tree of this script, as <root>/<isa>/env or <root>/<isa>/env_<isa>, e.g. with the
# layout 26.11/{avx2,avx512,snc,spr,gnrd}/. Another environment script is given with -e <isa>=<file>. The build continues
# with the next ISA when one fails, and the exit status is not 0 if any of them failed.
#
# Usage: build_all.sh [-r <root>] [-e <isa>=<env file>]... [-l <isa>[,<isa>...]] [-- <build_image.sh options>]
#   -r <root>  directory holding one FlexRAN tree per ISA. Default: the current directory;
#   -e <spec>  environment script of an ISA. Can be repeated;
#   -l <list>  ISAs to build, comma separated. Default: all of them;
#   --         the following options are passed to build_image.sh, e.g. -- -n -E docker.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_DIR="$(cd "${SCRIPT_DIR}/../common" && pwd)"
# shellcheck source=../common/isa_profiles.sh
source "${COMMON_DIR}/isa_profiles.sh"
# shellcheck source=../common/unit.sh
source "${COMMON_DIR}/unit.sh"

usage() {
  sed -n '/^# Usage:/,/^set -/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'
  exit "${1:-0}"
}

# Each <root>/<isa> directory is a FlexRAN source/build tree.
ROOT="$PWD"
declare -A ENV_FILES=()
SELECTED=("${ISA_LIST[@]}")

while getopts "r:e:l:h" opt; do
  case "$opt" in
    r) ROOT="$(cd "$OPTARG" && pwd)" ;;
    e)
      isa="${OPTARG%%=*}"
      if ! isa_is_valid "$isa" || [[ "$OPTARG" != *=* ]]; then
        error_msg "invalid environment script '$OPTARG', expected <isa>=<file> with an ISA of: ${ISA_LIST[*]}"
      fi
      ENV_FILES[$isa]="${OPTARG#*=}"
      ;;
    l) IFS=',' read -r -a SELECTED <<<"$OPTARG" ;;
    h) usage 0 ;;
    *) usage 1 ;;
  esac
done
shift $((OPTIND - 1))
[[ "${1:-}" == "--" ]] && shift

for isa in "${SELECTED[@]}"; do
  if ! isa_is_valid "$isa"; then
    error_msg "unknown ISA '$isa', expected one of: ${ISA_LIST[*]}"
  fi
done

built=()
failed=()
for isa in "${SELECTED[@]}"; do
  env_file="${ENV_FILES[$isa]:-}"
  if [[ -z "$env_file" ]]; then
    for candidate in "${ROOT}/${isa}/env_${isa}" "${ROOT}/${isa}/env"; do
      if [[ -f "$candidate" ]]; then
        env_file="$candidate"
        break
      fi
    done
  fi
  echo "=== ${isa}: $(isa_image_tag "$isa")"
  if [[ -z "$env_file" || ! -f "$env_file" ]]; then
    echo "error: no FlexRAN environment script found for the ISA ${isa}, give one with -e ${isa}=<file>" >&2
    failed+=("$isa")
    continue
  fi
  source_dir="$(cd "$(dirname "$env_file")" && pwd)"
  if "${SCRIPT_DIR}/build_image.sh" -e "$env_file" -i "$isa" -s "$source_dir" "$@"; then
    built+=("$isa")
  else
    failed+=("$isa")
  fi
done

echo
echo "Built: ${built[*]:-none}"
if [[ ${#failed[@]} -gt 0 ]]; then
  echo "Failed: ${failed[*]}" >&2
  exit 1
fi
