#!/bin/bash
# Applies parameter overrides, given as environment variables, to the FlexRAN L1 configuration files:
#   PHYCFG_<tag>=<value>    replaces the value of the <tag> element of phycfg_xran.xml;
#   XRANCFG_<tag>=<value>   replaces the value of the <tag> element of xrancfg_sub6.xml.
# For example:
#   PHYCFG_systemThread="10, 0, 0"  PHYCFG_dpdkBasebandDevice=0000:f7:00.1  XRANCFG_PciBusAddoRu0Vf0=0000:3f:19.0
#
# The element names are unique in each configuration file. An override of an element that is not found, or found more
# than once, is an error, so that a misspelled override is not silently ignored.
#
# Usage: apply_config_overrides.sh <phycfg_xran.xml> <xrancfg_sub6.xml>
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $(basename "$0") <phycfg_xran.xml> <xrancfg_sub6.xml>" >&2
  exit 1
fi

declare -A CONFIG_FILES=([PHYCFG]="$1" [XRANCFG]="$2")

# Escapes a string to be used as the replacement of a sed substitution.
escape_replacement() {
  printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}

nof_errors=0
while IFS='=' read -r name value; do
  prefix="${name%%_*}"
  tag="${name#*_}"
  file="${CONFIG_FILES[$prefix]}"

  if [[ ! "$tag" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]]; then
    echo "error: invalid configuration override name '$name'" >&2
    nof_errors=$((nof_errors + 1))
    continue
  fi

  # Only elements at the beginning of a line are considered, which skips the examples given in comments.
  pattern="^\([[:space:]]*\)<${tag}>[^<]*</${tag}>"
  count="$(grep -c "$pattern" "$file" || true)"
  if [[ "$count" -ne 1 ]]; then
    echo "error: $name: element <$tag> found $count times in $(basename "$file"), expected once" >&2
    nof_errors=$((nof_errors + 1))
    continue
  fi

  old="$(sed -n "s|${pattern}.*|&|p" "$file" | sed -E "s|.*<${tag}>([^<]*)</${tag}>.*|\1|")"
  # Values may retain quotes when loaded from an environment file.
  if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then
    value="${BASH_REMATCH[1]}"
  fi
  sed -i "s|${pattern}|\1<${tag}>$(escape_replacement "$value")</${tag}>|" "$file"
  echo "$(basename "$file"): <$tag> '$old' -> '$value'"
done < <(env | grep -E '^(PHYCFG|XRANCFG)_[^=]+=' | sort)

if [[ "$nof_errors" -ne 0 ]]; then
  exit 1
fi
