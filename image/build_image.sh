#!/usr/bin/env bash
# Builds the FlexRAN L1 image for one ISA from bom/BOM_flexran_l1.txt.
# The ISA comes from the WIRELESS_SDK_TARGET_ISA of the FlexRAN environment (-e or -w).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
COMMON_DIR="${REPO_DIR}/common"
BIN_DIR="${REPO_DIR}/bin"
# shellcheck source=../common/isa_profiles.sh
source "${COMMON_DIR}/isa_profiles.sh"
# shellcheck source=../common/unit.sh
source "${COMMON_DIR}/unit.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") -e <flexran env script> [options]

Options:
  -e <file>    FlexRAN environment script of the ISA to build, sourced to locate the FlexRAN tree, SDK and oneAPI
               (required unless -w). Its WIRELESS_SDK_TARGET_ISA is the ISA of the image.
  -w           Use the FlexRAN environment already set in the shell instead of sourcing a script.
  -i <isa>     Expected ISA (${ISA_LIST[*]}), checked against the one of the environment script.
  -s <dir>     FlexRAN source/build directory containing the already-built L1 and SDK (required).
  -b <file>    Bill of materials. Default: ${BOM_DEFAULT}.
  -c <dir>     Directory holding a phycfg_xran.xml and an xrancfg_sub6.xml that replace the ones of the bill of
               materials (<flexran-l1-sw>/bin/nr5g/gnb/l1/base) as the default configuration baked into the image.
  -t <tag>     Image tag. Default: ${POD_IMAGE_BASE}-<isa>.
  -E <engine>  Container engine, podman or docker. Default: podman if installed, otherwise docker.
  -f <image>   Base image. Its glibc must be the same as or newer than the one of the build host. Default: docker.io/library/ubuntu:26.04.
  -g           Keep the debug information and symbols of the binaries in the image (debug image, l1app is about
               2.6 GB). By default they are stripped and saved in the debug directory.
  -D <dir>     Debug directory, where the stripped debug information and symbols are saved.
               Default: ${SCRIPT_DIR}/.debug/<image tag>.
  -I           Ignore the bill of materials entries and l1app tables without a matching file instead of failing.
  -n           Only stage the build context in ${SCRIPT_DIR}/.build/<isa>, do not build the image.
  -h           Show this help.
EOF
  exit "${1:-0}"
}

FLEXRAN_ENV=""
USE_CURRENT_ENV=0
BOM_DEFAULT="${REPO_DIR}/bom/BOM_flexran_l1.txt"
FLEXRAN_L1_SW=""
BOM_FILE=""
CONFIG_DIR=""
IMAGE_TAG=""
EXPECTED_ISA=""
ENGINE=""
BASE_IMAGE="docker.io/library/ubuntu:26.04"
NO_BUILD=0
KEEP_DEBUG=0
IGNORE_MISSING=0
DEBUG_DIR=""

while getopts "e:i:s:b:c:t:E:f:gD:Inwh" opt; do
  case "$opt" in
    e) FLEXRAN_ENV="$OPTARG" ;;
    w) USE_CURRENT_ENV=1 ;;
    i) EXPECTED_ISA="$OPTARG" ;;
    s) FLEXRAN_L1_SW="$OPTARG" ;;
    b) BOM_FILE="$OPTARG" ;;
    c) CONFIG_DIR="$OPTARG" ;;
    t) IMAGE_TAG="$OPTARG" ;;
    E) ENGINE="$OPTARG" ;;
    f) BASE_IMAGE="$OPTARG" ;;
    g) KEEP_DEBUG=1 ;;
    D) DEBUG_DIR="$OPTARG" ;;
    I) IGNORE_MISSING=1 ;;
    n) NO_BUILD=1 ;;
    h) usage 0 ;;
    *) usage 1 ;;
  esac
done

if [[ "$USE_CURRENT_ENV" -eq 0 && ( -z "$FLEXRAN_ENV" || ! -f "$FLEXRAN_ENV" ) ]]; then
  echo "error: the FlexRAN environment script must be given with -e, or use -w" >&2
  usage 1
fi

# The FlexRAN environment script sources the Intel oneAPI setup, which is not compatible with 'set -e' or 'set -u'.
load_flexran_env() {
  [[ "$USE_CURRENT_ENV" -eq 1 ]] && return 0
  # shellcheck disable=SC1090
  source "$FLEXRAN_ENV" >/dev/null
}
set +eu
load_flexran_env
set -eu

for var in DIR_WIRELESS_SDK CMPLR_ROOT IPPROOT MKLROOT; do
  if [[ -z "${!var:-}" ]]; then
    error_msg "$var is not set by ${FLEXRAN_ENV:-the environment}"
  fi
done

ISA="${WIRELESS_SDK_TARGET_ISA:-}"
if ! isa_is_valid "$ISA"; then
  error_msg "WIRELESS_SDK_TARGET_ISA='${ISA}' set by ${FLEXRAN_ENV:-the environment} is not one of: ${ISA_LIST[*]}"
fi
if [[ -n "$EXPECTED_ISA" && "$EXPECTED_ISA" != "$ISA" ]]; then
  error_msg "${FLEXRAN_ENV:-the environment} is for the ISA '$ISA', not '$EXPECTED_ISA'"
fi
IMAGE_TAG="${IMAGE_TAG:-$(isa_image_tag "$ISA")}"

if [[ -z "$FLEXRAN_L1_SW" || ! -d "$FLEXRAN_L1_SW" ]]; then
  error_msg "-s <flexran-source-dir> must point to the FlexRAN source and build tree"
fi
FLEXRAN_L1_SW="$(cd "$FLEXRAN_L1_SW" && pwd)"
BOM_FILE="${BOM_FILE:-$BOM_DEFAULT}"

files=("$BOM_FILE")
if [[ -n "$CONFIG_DIR" ]]; then
  files+=("${CONFIG_DIR}/phycfg_xran.xml" "${CONFIG_DIR}/xrancfg_sub6.xml")
fi
for f in "${files[@]}"; do
  if [[ ! -f "$f" ]]; then
    error_msg "$f not found"
  fi
done

if [[ -z "$ENGINE" ]]; then
  if command -v podman >/dev/null 2>&1; then
    ENGINE=podman
  elif command -v docker >/dev/null 2>&1; then
    ENGINE=docker
  elif [[ "$NO_BUILD" -eq 0 ]]; then
    error_msg "neither podman nor docker is installed"
  fi
fi

# Libraries provided by the base image, which must not be copied from the build host.
BASE_IMAGE_LIBRARIES=(linux-vdso.so.1 ld-linux-x86-64.so.2 libc.so.6 libm.so.6 libdl.so.2 librt.so.1 libpthread.so.0
  libgcc_s.so.1 libstdc++.so.6)

BUILD_DIR="${SCRIPT_DIR}/.build/${ISA}"
ROOTFS="${BUILD_DIR}/rootfs"
FLEXRAN_ROOT="/opt/flexran"
STAGE="${ROOTFS}${FLEXRAN_ROOT}"
LIB_DIR="${STAGE}/lib"

rm -rf "$BUILD_DIR"
mkdir -p "$LIB_DIR"

nof_copied=0
nof_missing=0

# Copies the files matching the given glob pattern to the given directory, keeping symbolic links.
copy_glob() {
  local pattern="$1" dst_dir="$2" matches=() candidates=() candidate
  shopt -s nullglob
  # shellcheck disable=SC2206
  candidates=($pattern)
  shopt -u nullglob
  # A pattern without wildcards expands to itself even if the file does not exist.
  for candidate in "${candidates[@]}"; do
    [[ -e "$candidate" || -L "$candidate" ]] && matches+=("$candidate")
  done
  if [[ ${#matches[@]} -eq 0 ]]; then
    if [[ "$IGNORE_MISSING" -eq 0 ]]; then
      error_msg "no file matches the bill of materials entry '$pattern', use -I to ignore it"
    fi
    echo_yellow "warning: no file matches '$pattern'"
    nof_missing=$((nof_missing + 1))
    return
  fi
  mkdir -p "$dst_dir"
  cp -a "${matches[@]}" "$dst_dir/"
  nof_copied=$((nof_copied + ${#matches[@]}))
}

# Maps a BOM source path to the path in the FlexRAN tree and the destination directory in the image.
map_generic() {
  local src="$1" rel
  if [[ "$src" =~ ^\./sdk/(\$\{SDK_BUILD\}|build-[^/]+)/(.*)$ ]]; then
    rel="${BASH_REMATCH[2]}"
    echo "${DIR_WIRELESS_SDK}/${rel}|${STAGE}/sdk/$(dirname "$rel")"
  elif [[ "$src" == ./* ]]; then
    rel="${src#./}"
    echo "${FLEXRAN_L1_SW}/${rel}|${STAGE}/$(dirname "$rel")"
  else
    echo "$(eval echo "$src")|${STAGE}/$(dirname "$src")"
  fi
}

echo "Staging the FlexRAN L1 files of the ISA ${ISA} from ${BOM_FILE}"
declare -A seen
section=""
while read -r line || [[ -n "$line" ]]; do
  line="${line%%#*}"
  line="$(echo "$line" | xargs)"
  [[ -z "$line" ]] && continue
  if [[ "$line" =~ ^\[(.*)\]$ ]]; then
    section="${BASH_REMATCH[1]}"
    continue
  fi
  src="${line%% *}"
  case "$section" in
    generic)
      IFS='|' read -r path dst <<<"$(map_generic "$src")"
      [[ -n "${seen[$path]:-}" ]] && continue
      seen[$path]=1
      copy_glob "$path" "$dst"
      ;;
    library)
      if [[ "$src" == ./* ]]; then
        path="${FLEXRAN_L1_SW}/${src#./}"
      else
        path="$(eval echo "$src")"
      fi
      copy_glob "$path" "$LIB_DIR"
      ;;
    extra)
      ;;
    *)
      error_msg "unknown BOM section '$section'"
      ;;
  esac
done <"$BOM_FILE"

L1_DIR="${STAGE}/bin/nr5g/gnb/l1"
if [[ ! -x "${L1_DIR}/l1app" ]]; then
  error_msg "l1app was not staged, check the BOM"
fi


# The BASE launcher and configuration files come from the bill of materials, unless replaced with -c.
BASE_DIR="${L1_DIR}/base"
if [[ -n "$CONFIG_DIR" ]]; then
  mkdir -p "$BASE_DIR"
  cp "${CONFIG_DIR}/phycfg_xran.xml" "${CONFIG_DIR}/xrancfg_sub6.xml" "$BASE_DIR/"
fi
for f in l1.sh phycfg_xran.xml xrancfg_sub6.xml; do
  if [[ ! -f "${BASE_DIR}/${f}" ]]; then
    error_msg "${BASE_DIR}/${f} was not staged, check the BOM"
  fi
done
install -m 0755 "${SCRIPT_DIR}/entrypoint.sh" "${BIN_DIR}/apply_config_overrides.sh" \
  "${COMMON_DIR}/isa_profiles.sh" "${STAGE}/"
echo "$ISA" >"${STAGE}/isa"

# The bill of materials is shared by the ISAs: check that the SDK tables loaded by this l1app are all staged.
echo "Checking the SDK tables loaded by l1app"
nof_tables_missing=0
while read -r table; do
  if [[ ! -e "${STAGE}/sdk/${table}" ]]; then
    echo "error: l1app loads ${table}, which is not in the bill of materials or not provided by the SDK build" >&2
    nof_tables_missing=$((nof_tables_missing + 1))
  fi
done < <(grep -aoE "source/phy/lib_[a-z0-9_]+/[A-Za-z0-9_.]+\.(bin|dat)" "${L1_DIR}/l1app" | sort -u)
if [[ "$nof_tables_missing" -ne 0 && "$IGNORE_MISSING" -eq 0 ]]; then
  error_msg "${nof_tables_missing} SDK tables missing, add them to the bill of materials or use -I to ignore them"
fi

# Copies the shared libraries needed by the staged binaries and libraries that are neither staged nor provided by
# the base image, until all the dependencies are resolved.
echo "Resolving the shared library dependencies of l1app"
while true; do
  added=0
  while IFS= read -r elf; do
    while read -r name arrow path _; do
      [[ "$arrow" != "=>" ]] && continue
      if [[ "$path" == "not" ]]; then
        error_msg "$elf needs $name, which is not found"
      fi
      [[ " ${BASE_IMAGE_LIBRARIES[*]} " == *" $name "* ]] && continue
      [[ -e "${LIB_DIR}/${name}" ]] && continue
      cp -L "$path" "${LIB_DIR}/${name}"
      added=$((added + 1))
    done < <(LD_LIBRARY_PATH="$LIB_DIR" ldd "$elf" 2>/dev/null)
  done < <(find "${L1_DIR}/l1app" "$LIB_DIR" -type f \( -name 'l1app' -o -name '*.so*' \))
  [[ "$added" -eq 0 ]] && break
  nof_copied=$((nof_copied + added))
done

# Saves the debug information and symbols of a staged ELF binary in the debug directory, strips them from the binary
# and links the binary to its debug file (GNU debuglink), so that debuggers find it.
strip_binary() {
  local file="$1" strip_option="$2" debug_file
  # Saved under the path of the binary in the image, as expected by the debug-file-directory setting of gdb.
  debug_file="${DEBUG_DIR}${FLEXRAN_ROOT}/${file#"${STAGE}/"}.debug"
  mkdir -p "$(dirname "$debug_file")"
  objcopy --only-keep-debug "$file" "$debug_file"
  strip "$strip_option" "$file"
  # Libraries of the distribution already link to their debug packages.
  objcopy --remove-section=.gnu_debuglink "$file"
  objcopy --add-gnu-debuglink="$debug_file" "$file"
}

if [[ "$KEEP_DEBUG" -eq 0 ]]; then
  DEBUG_DIR="${DEBUG_DIR:-${SCRIPT_DIR}/.debug/${IMAGE_TAG//[\/:]/_}}"
  rm -rf "$DEBUG_DIR"
  mkdir -p "$DEBUG_DIR"
  DEBUG_DIR="$(cd "$DEBUG_DIR" && pwd)"
  echo "Stripping the binaries, saving their debug information and symbols in ${DEBUG_DIR}"
  if readelf -h "${L1_DIR}/l1app" | grep -q "Number of section headers: *0$"; then
    echo "l1app is already stripped (no section headers), copying it as is"
  else
    strip_binary "${L1_DIR}/l1app" --strip-all
  fi
  while IFS= read -r lib; do
    readelf -h "$lib" >/dev/null 2>&1 || continue
    strip_binary "$lib" --strip-unneeded
  done < <(find "$LIB_DIR" -type f -name '*.so*')
else
  echo "Keeping the debug information and symbols of the binaries"
fi

cp "${SCRIPT_DIR}/Containerfile" "$BUILD_DIR/"

echo "Staged $nof_copied files ($(du -sh "$ROOTFS" | cut -f1)), $nof_missing bill of materials entries without a match"

if [[ "$NO_BUILD" -eq 1 ]]; then
  echo "Build context ready in $BUILD_DIR"
  exit 0
fi

FLEXRAN_VERSION="$(grep -oP '(?<=<version>)[^<]+' "${BASE_DIR}/phycfg_xran.xml" | head -1)"

"$ENGINE" build \
  --build-arg BASE_IMAGE="$BASE_IMAGE" \
  --build-arg FLEXRAN_VERSION="${FLEXRAN_VERSION:-unknown}" \
  --build-arg ISA="$ISA" \
  -f "${BUILD_DIR}/Containerfile" \
  -t "$IMAGE_TAG" \
  "$BUILD_DIR"

echo_green "Built image $IMAGE_TAG (ISA $ISA)"
