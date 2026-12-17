#!/bin/bash
# ISA profiles of the FlexRAN L1 pods. One image is built per ISA, with the l1app and SDK built for that ISA
# (WIRELESS_SDK_TARGET_ISA of the FlexRAN environment). This file, sourced by the build, run and check scripts and
# installed in the image for the entrypoint, defines the images and the CPU features each ISA needs.
#
# Each ISA includes the features of the previous one, so a CPU that supports an ISA supports the ones before it. The
# best performance is obtained with the last supported ISA.
#
# The features are the /proc/cpuinfo flags of the instruction sets that the l1app and the SDK of the ISA use, checked on
# the l1app of each ISA, and the run time checks of the SDK (bblib_common_runtime_cpu_supports):
#  - every ISA needs a GenuineIntel CPU;
#  - avx512, snc, spr and gnrd need AVX-512 VNNI and VBMI, otherwise the SDK exits with "Unsupported CPU": the avx512 image
#    compiled for Skylake-SP does not start on a Skylake-SP or Cascade Lake CPU (no VBMI);
#  - spr uses AVX-512 FP16 (14 million instructions in the l1app). It does not use AMX nor AVX-512 BF16: the SDK has AMX
#    code, but the L1 calls it only for the Granite Rapids-D ISA (gnrd, _BBLIB_GNRD_);
#  - gnrd is built with -march=graniterapids-d and needs the AMX units (tile, INT8, BF16, FP16) and AVX-512 BF16 on top
#    of spr. The list comes from the compiler target and the AMX code of the SDK; the l1app of gnrd has not been scanned
#    for instructions like the one of spr. A kernel that does not expose AMX cannot run it.

POD_IMAGE_BASE="${POD_IMAGE_BASE:-flexran-l1:26.11}"

# From the lowest to the highest ISA.
ISA_LIST=(avx2 avx512 snc spr gnrd)

declare -A ISA_DESC=(
  [avx2]="AVX2 (Haswell and later)"
  [avx512]="AVX-512 with VNNI and VBMI (Ice Lake-SP and later)"
  [snc]="AVX-512 with IFMA, VBMI2, GFNI, VAES (Sunny Cove, Ice Lake-SP and later)"
  [spr]="AVX-512 FP16 (Golden Cove, Sapphire Rapids and later)"
  [gnrd]="AMX with INT8, BF16, FP16 and AVX-512 BF16 (Granite Rapids-D and later)"
)

ISA_FLAGS_AVX2="sse4_2 popcnt pclmulqdq aes avx2 fma bmi1 bmi2 f16c movbe abm"
ISA_FLAGS_AVX512="${ISA_FLAGS_AVX2} avx512f avx512cd avx512bw avx512dq avx512vl avx512_vnni avx512vbmi"
ISA_FLAGS_SNC="${ISA_FLAGS_AVX512} avx512ifma avx512_vbmi2 avx512_bitalg avx512_vpopcntdq vaes vpclmulqdq gfni sha_ni rdpid"
ISA_FLAGS_SPR="${ISA_FLAGS_SNC} avx512_fp16 avx_vnni"
ISA_FLAGS_GNRD="${ISA_FLAGS_SPR} avx512_bf16 amx_tile amx_int8 amx_bf16"

declare -A ISA_FLAGS=(
  [avx2]="$ISA_FLAGS_AVX2"
  [avx512]="$ISA_FLAGS_AVX512"
  [snc]="$ISA_FLAGS_SNC"
  [spr]="$ISA_FLAGS_SPR"
  [gnrd]="$ISA_FLAGS_GNRD"
)

# Tests whether the given name is a known ISA.
isa_is_valid() {
  local isa
  for isa in "${ISA_LIST[@]}"; do
    [[ "$isa" == "$1" ]] && return 0
  done
  return 1
}

# Image tag of the pod of the given ISA.
isa_image_tag() {
  echo "${POD_IMAGE_BASE}-$1"
}

# CPU feature flags of the platform, from the file given by CPUINFO_FILE (default /proc/cpuinfo).
isa_cpu_flags() {
  local cpuinfo="${CPUINFO_FILE:-/proc/cpuinfo}"
  grep -m1 -E '^flags[[:space:]]*:' "$cpuinfo" | cut -d: -f2-
}

# Tests whether CPUID leaf 7, subleaf 1, EAX bit 21 (AMX-FP16) is set. 
isa_cpu_has_amx_fp16() {
  local dev="${CPUID_DEVICE:-/dev/cpu/0/cpuid}" eax
  [[ -r "$dev" ]] || return 0
  eax="$(dd if="$dev" bs=16 count=1 skip=$(((1 << 32) | 7)) iflag=skip_bytes status=none 2>/dev/null | od -An -tx4 -N 4 | tr -d '[:space:]')"
  [[ "$eax" =~ ^[0-9a-f]{8}$ ]] || return 0
  (( (16#$eax >> 21) & 1 ))
}

# Prints the CPU features needed by the given ISA that the platform does not have, one per line.
isa_missing_flags() {
  local isa="$1" flags flag vendor
  vendor="$(grep -m1 -E '^vendor_id[[:space:]]*:' "${CPUINFO_FILE:-/proc/cpuinfo}" | cut -d: -f2- | tr -d '[:space:]')"
  [[ -z "$vendor" || "$vendor" == "GenuineIntel" ]] || echo "GenuineIntel_CPU"
  flags=" $(isa_cpu_flags) "
  for flag in ${ISA_FLAGS[$isa]}; do
    [[ "$flags" == *" $flag "* ]] || echo "$flag"
  done
  if [[ "$isa" == gnrd && -z "${CPUINFO_FILE:-}" ]] && ! isa_cpu_has_amx_fp16; then
    echo "amx_fp16"
  fi
}

# Tests whether the platform supports the given ISA.
isa_is_supported() {
  [[ -z "$(isa_missing_flags "$1")" ]]
}

# Prints the highest ISA that the platform supports, if any.
isa_best_supported() {
  local i
  for ((i = ${#ISA_LIST[@]} - 1; i >= 0; i--)); do
    if isa_is_supported "${ISA_LIST[$i]}"; then
      echo "${ISA_LIST[$i]}"
      return 0
    fi
  done
  return 1
}
