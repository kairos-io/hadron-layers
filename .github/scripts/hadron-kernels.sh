#!/usr/bin/env bash
# List the kernels the kernel-module layers are built for, and write them into
# the KERNELS variable of docker-bake.hcl. updatecli.d/toolchain.yaml runs it.
#
#   hadron-kernels.sh
#       Print the list on one line, newest kernel first:
#       7.3.8=v0.8.1,7.3.7=v0.8.0,7.3.6=v0.7.1,7.3.5=v0.7.0
#   hadron-kernels.sh --write <bake file> <list>
#       Rewrite the lines between "# BEGIN KERNELS" and "# END KERNELS" in the
#       bake file from a list printed by the first form. Exits 2 when the file
#       changed (or would change, with DRY_RUN=true, which updatecli sets for a
#       dry run) and 0 when it already holds that list.
#
# The list is built from the Hadron releases, newest release first. Each
# release's kernel is the ARG KERNEL_VERSION of its Dockerfile. A kernel seen
# in a newer release is not listed again, so each kernel names the newest
# release that shipped it, and a kernel no release shipped never appears.
# Drafts and pre-releases are ignored. A kernel.org version with two parts
# (7.3) is written with three (7.3.0), the form the running kernel reports.
#
# Environment:
#   KERNEL_COUNT   how many kernels to list (default 4)
#   HADRON_REPO    owner/repository of Hadron (default kairos-io/hadron)
#   GITHUB_TOKEN   optional, raises the GitHub API rate limit
#   GITHUB_API, GITHUB_RAW   base URLs, overridden by the test

set -euo pipefail

count="${KERNEL_COUNT:-4}"
repo="${HADRON_REPO:-kairos-io/hadron}"
api="${GITHUB_API:-https://api.github.com}"
raw="${GITHUB_RAW:-https://raw.githubusercontent.com}"

list_kernels() {
  local auth=() tags tag kernel seen=" " out=() n=0
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    auth=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  fi
  tags=$(curl -fsSL "${auth[@]}" "${api}/repos/${repo}/releases?per_page=100" |
    jq -r '.[] | select((.draft | not) and (.prerelease | not)) | .tag_name' |
    sort -rV)
  if [[ -z "$tags" ]]; then
    echo "no releases found for ${repo}" >&2
    return 1
  fi
  while read -r tag; do
    kernel=$(curl -fsSL "${raw}/${repo}/${tag}/Dockerfile" |
      sed -n 's/^ARG KERNEL_VERSION=\([0-9][0-9.]*\).*/\1/p' | head -1)
    if [[ -z "$kernel" ]]; then
      echo "skipping ${tag}: no ARG KERNEL_VERSION in its Dockerfile" >&2
      continue
    fi
    [[ "$kernel" == *.*.* ]] || kernel="${kernel}.0"
    [[ "$seen" == *" ${kernel} "* ]] && continue
    seen+="${kernel} "
    out+=("${kernel}=${tag}")
    n=$((n + 1))
    [[ "$n" -lt "$count" ]] || break
  done <<<"$tags"
  if [[ "$n" -lt "$count" ]]; then
    echo "found ${n} distinct kernels, wanted ${count}" >&2
    return 1
  fi
  # Newest kernel first, whatever order the releases came in.
  printf '%s\n' "${out[@]}" | sort -t= -k1,1 -rV | paste -sd, -
}

write_kernels() {
  local file="$1" list="$2" entries="" entry tmp
  if [[ ! "$list" =~ ^[0-9]+\.[0-9]+\.[0-9]+=v[^,=]+(,[0-9]+\.[0-9]+\.[0-9]+=v[^,=]+)*$ ]]; then
    echo "not a kernel list: '${list}'" >&2
    return 1
  fi
  IFS=, read -r -a items <<<"$list"
  for entry in "${items[@]}"; do
    entries+="    { version = \"${entry%%=*}\", hadron = \"${entry#*=}\" },"$'\n'
  done
  tmp=$(mktemp)
  # shellcheck disable=SC2064
  trap "rm -f '$tmp'" RETURN
  awk -v entries="$entries" '
    /^[[:space:]]*# BEGIN KERNELS[[:space:]]*$/ {
      print; print "  default = ["; printf "%s", entries; print "  ]"; skip = 1; begin = 1; next
    }
    /^[[:space:]]*# END KERNELS[[:space:]]*$/ { skip = 0; end = 1 }
    !skip { print }
    END { if (!begin || !end) exit 3 }
  ' "$file" >"$tmp" || {
    echo "${file} has no # BEGIN KERNELS / # END KERNELS block" >&2
    return 1
  }
  if cmp -s "$file" "$tmp"; then
    echo "KERNELS in ${file} already lists ${list}"
    return 0
  fi
  diff -u "$file" "$tmp" || true
  if [[ "${DRY_RUN:-false}" != "true" ]]; then
    cat "$tmp" >"$file"
  fi
  return 2
}

case "${1:-}" in
  --write)
    [[ $# -eq 3 ]] || { echo "usage: $0 --write <bake file> <list>" >&2; exit 1; }
    write_kernels "$2" "$3"
    ;;
  "")
    list_kernels
    ;;
  *)
    echo "usage: $0 [--write <bake file> <list>]" >&2
    exit 1
    ;;
esac
