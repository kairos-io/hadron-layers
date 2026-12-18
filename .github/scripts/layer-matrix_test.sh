#!/usr/bin/env bash
# Tests for layer-matrix.rb. docker is stubbed: the bake output comes from
# fixture files and `imagetools inspect` answers from a directory of published
# images, so this runs anywhere ruby and jq do.

set -euo pipefail

script=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/layer-matrix.rb
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

mkdir -p bin published git drbd zfs .github
printf 'ARG HADRON_TOOLCHAIN_VERSION=v0.8.1\nARG GIT_VERSION=2.52.0\n' > git/Dockerfile
printf 'ARG HADRON_TOOLCHAIN_VERSION=v0.6.6\nFROM scratch\nARG DRBD_VERSION=9.3.5\n' > drbd/Dockerfile
printf 'ARG ZFS_VERSION=2.4.5\nARG HADRON_VERSION=v0.8.1\n' > zfs/Dockerfile
cat > .github/runners.yaml <<'EOF'
light: {amd64: small-x86, arm64: small-arm}
heavy: {amd64: big-x86, arm64: big-arm}
heavy_layers: [zfs]
EOF

# Published images live in published/<image>:<tag> as the JSON
# `imagetools inspect --format '{{json .Image}}'` prints. A missing file is an
# image that does not exist.
cat > bin/docker <<'EOF'
#!/usr/bin/env bash
if [[ "$1 $2 $3" == "buildx imagetools inspect" ]]; then
  file="$PUBLISHED/$(tr '/' '_' <<<"$4")"
  [[ -f "$file" ]] || { echo "not found" >&2; exit 1; }
  cat "$file"
  exit 0
fi
echo "unexpected docker call: $*" >&2
exit 2
EOF
chmod +x bin/docker
export PATH="$work/bin:$PATH" PUBLISHED="$work/published"

kernel_target() { # layer kernel hadron
  printf '"%s-k%s":{"context":"%s","args":{"HADRON_TOOLCHAIN_VERSION":"%s","KERNEL_VERSION":"%s"},"labels":{"io.kairos.hadron.layer.kernel-version":"%s"},"platforms":["linux/amd64","linux/arm64"],"tags":["ghcr.io/x/%s:latest-k%s"]}' \
    "$1" "${2//./-}" "$1" "$3" "$2" "$2" "$1" "$2"
}
cat > bake.json <<EOF
{"target":{
  "git":{"context":"git","tags":["ghcr.io/x/git:latest"]},
  $(kernel_target drbd 7.3.8 v0.8.1),
  $(kernel_target drbd 7.3.7 v0.8.0),
  $(kernel_target zfs 7.3.7 v0.8.0)
}}
EOF
cat > variables.json <<'EOF'
[{"name":"KERNELS","value":"[{\"version\":\"7.3.8\",\"hadron\":\"v0.8.1\"},{\"version\":\"7.3.7\",\"hadron\":\"v0.8.0\"}]"},
 {"name":"KERNEL_LAYERS","value":"{\"drbd\":\"*\",\"zfs\":\"<= 7.3.7\"}"}]
EOF
export BAKE_PRINT_FILE="$work/bake.json" BAKE_VARIABLES_FILE="$work/variables.json"
export LAYERS='["drbd","git","zfs"]' RUNNERS=.github/runners.yaml

matrix() { ruby "$script" | tee out.txt | sed -n "s/^$1=//p"; }
fail() { echo "FAIL: $*" >&2; cat out.txt >&2; exit 1; }

# Nothing published yet: every kernel build is built, the newest kernel of
# each layer carries the plain tag, and the kernel zfs does not support is a
# warning, not a build.
build=$(matrix build_matrix)
merge=$(sed -n 's/^merge_matrix=//p' out.txt)
[[ $(jq length <<<"$build") == 8 ]] || fail "expected 8 build jobs (git, drbd x2, zfs x1, two arches each)"
jq -e 'map(select(.id == "drbd-k7.3.8" and .arch == "arm64" and .target == "drbd-k7-3-8"
  and .tag == "9.3.5-k7.3.8" and .alias == true and .runner == "small-arm" and (.recipe | length) == 16)) | length == 1' <<<"$build" >/dev/null ||
  fail "drbd 7.3.8 arm64 job is wrong"
jq -e 'map(select(.id == "drbd-k7.3.7")) | all(.alias == false and .tag == "9.3.5-k7.3.7")' <<<"$build" >/dev/null ||
  fail "drbd 7.3.7 must not take the plain tag"
jq -e 'map(select(.id == "zfs-k7.3.7")) | all(.alias == true and (.runner == "big-x86" or .runner == "big-arm"))' <<<"$build" >/dev/null ||
  fail "zfs 7.3.7 is its newest kernel, so it takes the plain tag, on the heavy runners"
jq -e 'map(select(.id == "git")) | all(.kernel == "" and .tag == "2.52.0" and .recipe == "")' <<<"$build" >/dev/null ||
  fail "git is built as before"
grep -q '^::warning title=zfs skips kernel 7.3.8::' out.txt || fail "no warning for the zfs kernel out of range"
[[ $(jq 'map(select(.build)) | length' <<<"$merge") == 4 ]] || fail "expected 4 merge jobs"
echo 'unpublished kernel builds are built and tagged'

# Publish drbd 7.3.8 and 7.3.7 from the current recipe: neither is built
# again, and only the newest is merged, to set the plain tag again.
recipe_of() { jq -r --arg id "$1" 'map(select(.id == $id)) | first | .recipe' <<<"$build"; }
publish() { # image:tag recipe
  printf '{"linux/amd64":{"config":{"Labels":{"io.kairos.hadron.layer.recipe":"%s"}}},"linux/arm64":{"config":{"Labels":{"io.kairos.hadron.layer.recipe":"%s"}}}}' \
    "$2" "$2" > "published/$(tr '/' '_' <<<"$1")"
}
publish ghcr.io/x/drbd:9.3.5-k7.3.8 "$(recipe_of drbd-k7.3.8)"
publish ghcr.io/x/drbd:9.3.5-k7.3.7 "$(recipe_of drbd-k7.3.7)"
build=$(matrix build_matrix)
merge=$(sed -n 's/^merge_matrix=//p' out.txt)
jq -e 'map(select(.layer == "drbd")) | length == 0' <<<"$build" >/dev/null || fail "published drbd builds were rebuilt"
jq -e 'map(select(.layer == "drbd")) == [{"id":"drbd-k7.3.8","layer":"drbd","version":"9.3.5","kernel":"7.3.8","tag":"9.3.5-k7.3.8","alias":true,"build":false}]' <<<"$merge" >/dev/null ||
  fail "the newest drbd build must still be merged to move the plain tag, and only that one"
grep -q '^::notice title=drbd 9.3.5-k7.3.7 is up to date::' out.txt || fail "no notice for the skipped build"
echo 'published kernel builds are skipped'

# A change to the layer changes the recipe, so every kernel is rebuilt even
# though the tags exist.
echo '# a fix' >> drbd/Dockerfile
build=$(matrix build_matrix)
[[ $(jq 'map(select(.layer == "drbd")) | length' <<<"$build") == 4 ]] || fail "a changed recipe must rebuild every drbd kernel"
echo 'a changed recipe rebuilds every kernel'

# An image published for one architecture only is incomplete and rebuilt.
sed -i '$d' drbd/Dockerfile
build=$(matrix build_matrix)
recipe=$(jq -r '.[0].recipe' <<<"$(sed -n 's/^build_matrix=//p' out.txt | jq 'map(select(.layer == "zfs"))')")
printf '{"linux/amd64":{"config":{"Labels":{"io.kairos.hadron.layer.recipe":"%s"}}}}' "$recipe" > published/ghcr.io_x_zfs:2.4.5-k7.3.7
build=$(matrix build_matrix)
[[ $(jq 'map(select(.layer == "zfs")) | length' <<<"$build") == 2 ]] || fail "a single-arch zfs image must be rebuilt"
[[ $(jq 'map(select(.layer == "drbd")) | length' <<<"$build") == 0 ]] || fail "restoring the recipe must make drbd up to date again"
echo 'an incomplete image is rebuilt'

# REBUILD=true builds everything.
build=$(REBUILD=true matrix build_matrix)
[[ $(jq length <<<"$build") == 8 ]] || fail "REBUILD=true must build every kernel build"
echo 'REBUILD forces every kernel build'

# The opt-in is KERNEL_LAYERS alone: a kernel-labelled target outside it, or a
# name in it with no layer directory, is refused.
jq 'map(if .name == "KERNEL_LAYERS" then .value = "{\"zfs\":\"<= 7.3.7\"}" else . end)' variables.json > variables-nodrbd.json
if BAKE_VARIABLES_FILE="$work/variables-nodrbd.json" ruby "$script" >out.txt 2>&1; then
  fail "a kernel-labelled target outside KERNEL_LAYERS was accepted"
fi
grep -q 'not in KERNEL_LAYERS' out.txt || fail "wrong error for a target outside KERNEL_LAYERS"
if LAYERS='["git","zfs"]' ruby "$script" >out.txt 2>&1; then
  fail "KERNEL_LAYERS naming a missing layer was accepted"
fi
grep -q 'names a layer that does not exist: drbd' out.txt || fail "wrong error for a missing layer"
echo 'KERNEL_LAYERS is checked against the layers and the bake targets'
