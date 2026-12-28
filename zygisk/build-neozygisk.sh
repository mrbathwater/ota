#!/usr/bin/env bash
# Builds the NeoZygisk module from a pinned upstream commit plus the patches in zygisk/patches.
# Upstream publishes release zips only for tags; this gives the fleet a build of a commit in between.
# See zygisk/README.md

set -o nounset -o pipefail -o errexit

NEOZYGISK_REPO=${NEOZYGISK_REPO:-'https://github.com/JingMatrix/NeoZygisk.git'}
# v2.4 plus 12 commits. Has to be a full commit ID, a branch or tag could move.
NEOZYGISK_COMMIT=${NEOZYGISK_COMMIT:-'cc0bbba7c2e0215b0f3fe1fb27e2ee88ade9e688'}
# Upstream CI uses whatever nightly is current. Pinned here so that the compiler does not change between builds.
# The zip is not bit for bit reproducible all the same: two builds of the same commit had different checksums.
NEOZYGISK_RUST_TOOLCHAIN=${NEOZYGISK_RUST_TOOLCHAIN:-'nightly-2026-12-28'}
NEOZYGISK_CARGO_NDK_VERSION=${NEOZYGISK_CARGO_NDK_VERSION:-'4.1.2'}

# Applied in order on top of the pinned commit. An empty or missing directory means an unchanged upstream build.
NEOZYGISK_PATCHES_DIR=${NEOZYGISK_PATCHES_DIR:-"$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/patches"}
# Signatures of the zygote's fork and specialize methods the library has to know, one per line.
# These are the ones of GrapheneOS 17 QPR2 (Zygote.java of tag 2026121600).
NEOZYGISK_REQUIRED_SIGNATURES=${NEOZYGISK_REQUIRED_SIGNATURES:-'([JIII[II[[IILjava/lang/String;Ljava/lang/String;[I[IZLjava/lang/String;Ljava/lang/String;ZZ[Ljava/lang/String;[Ljava/lang/String;ZZZ)I
([JIII[II[[IILjava/lang/String;Ljava/lang/String;ZLjava/lang/String;Ljava/lang/String;Z[Ljava/lang/String;[Ljava/lang/String;ZZZ)V'}

NEOZYGISK_WORK_DIR=${NEOZYGISK_WORK_DIR:-"$PWD/.tmp/neozygisk"}
NEOZYGISK_OUT_DIR=${NEOZYGISK_OUT_DIR:-"$NEOZYGISK_WORK_DIR/out"}

RUST_TARGETS=(aarch64-linux-android x86_64-linux-android i686-linux-android armv7-linux-androideabi)

function print() {
  echo -e "\033[1m$*\033[0m" >&2
}

function fail() {
  echo -e "\033[1;31mERROR: $*\033[0m" >&2
  exit 1
}

function checkPrerequisites() {
  [[ "$NEOZYGISK_COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail "NEOZYGISK_COMMIT has to be a full commit ID, got '$NEOZYGISK_COMMIT'"
  [[ -n "${ANDROID_HOME:-}" && -d "$ANDROID_HOME" ]] || fail "Building NeoZygisk needs an Android SDK, set ANDROID_HOME"
  local tool
  for tool in git java rustup cargo unzip zip sha256sum; do
    command -v "$tool" > /dev/null || fail "Building NeoZygisk needs $tool"
  done
}

function checkoutSource() {
  local src="$NEOZYGISK_WORK_DIR/src"
  rm -rf "$src"
  mkdir -p "$NEOZYGISK_WORK_DIR"
  # The whole history is needed: the module's version code is the number of commits
  git clone --quiet "$NEOZYGISK_REPO" "$src"
  git -C "$src" -c advice.detachedHead=false checkout --quiet "$NEOZYGISK_COMMIT"
  git -C "$src" submodule update --quiet --init --recursive
  [[ "$(git -C "$src" rev-parse HEAD)" == "$NEOZYGISK_COMMIT" ]] || fail "Checked out something else than $NEOZYGISK_COMMIT"
  [[ -z "$(git -C "$src" status --porcelain)" ]] || fail "NeoZygisk checkout is not clean"
  print "Checked out NeoZygisk $(git -C "$src" describe --tags --always)"
}

# Empty for an unchanged upstream build, otherwise an ID of the set of patches
function patchId() {
  local patches=("$NEOZYGISK_PATCHES_DIR"/*.patch)
  [[ -f "${patches[0]}" ]] || return 0
  echo "p$(cat "${patches[@]}" | sha256sum | cut -c1-7)"
}

# Name of the release a build is published as
function releaseTag() {
  local id
  id=$(patchId)
  echo "neozygisk-${NEOZYGISK_COMMIT:0:7}${id:+-$id}"
}

function applyPatches() {
  local src="$NEOZYGISK_WORK_DIR/src" patch
  APPLIED_PATCHES=()
  for patch in "$NEOZYGISK_PATCHES_DIR"/*.patch; do
    [[ -f "$patch" ]] || continue
    git -C "$src" apply --whitespace=nowarn "$patch" || fail "Patch $(basename "$patch") does not apply to $NEOZYGISK_COMMIT"
    APPLIED_PATCHES+=("$(basename "$patch")")
    print "Applied $(basename "$patch")"
  done
  # Kept to tell afterwards whether the build itself changed tracked files
  git -C "$src" diff > "$NEOZYGISK_WORK_DIR/patched.diff"
}

function setupRust() {
  rustup toolchain install "$NEOZYGISK_RUST_TOOLCHAIN" --profile minimal "${RUST_TARGETS[@]/#/--target=}" > /dev/null 2>&1 ||
    fail "Installing Rust toolchain $NEOZYGISK_RUST_TOOLCHAIN failed"
  if [[ "$(cargo ndk --version 2> /dev/null)" != *" $NEOZYGISK_CARGO_NDK_VERSION" ]]; then
    cargo install cargo-ndk --locked --version "$NEOZYGISK_CARGO_NDK_VERSION" > "$NEOZYGISK_WORK_DIR/cargo-ndk.log" 2>&1 ||
      { cat "$NEOZYGISK_WORK_DIR/cargo-ndk.log" >&2; fail "Installing cargo-ndk failed"; }
  fi
}

function buildModule() {
  local src="$NEOZYGISK_WORK_DIR/src"
  # The toolchain is chosen through the environment, the checkout stays untouched
  (cd "$src" && RUSTUP_TOOLCHAIN="$NEOZYGISK_RUST_TOOLCHAIN" ./gradlew --no-daemon zipRelease \
    -Dorg.gradle.jvmargs=-Xmx2048m > "$NEOZYGISK_WORK_DIR/gradle.log" 2>&1) ||
    { tail -n 80 "$NEOZYGISK_WORK_DIR/gradle.log" >&2; fail "Building NeoZygisk failed"; }
  git -C "$src" diff | cmp -s - "$NEOZYGISK_WORK_DIR/patched.diff" || fail "The build changed tracked files of NeoZygisk"
  if git -C "$src" status --porcelain | grep -qv '^ M '; then fail "The build left new files in the NeoZygisk checkout"; fi
}

function verifyAndPublish() {
  local src="$NEOZYGISK_WORK_DIR/src" zips zip short check="$NEOZYGISK_WORK_DIR/check"
  short=$(git -C "$src" rev-parse --verify --short HEAD)
  zips=("$src"/module/build/outputs/release/NeoZygisk-v*-"$short"-release.zip)
  [[ ${#zips[@]} -eq 1 && -s "${zips[0]}" ]] || fail "Expected one release zip for $short, found: ${zips[*]}"
  zip=${zips[0]}

  rm -rf "$check"
  mkdir -p "$check"
  unzip -q "$zip" -d "$check"
  local file
  for file in module.prop customize.sh post-fs-data.sh sepolicy.rule \
    bin/arm64-v8a/zygiskd lib/arm64-v8a/libzygisk.so lib/arm64-v8a/libzygisk_ptrace.so; do
    [[ -s "$check/$file" ]] || fail "The module zip has no $file"
  done
  grep -q "^id=zygisksu$" "$check/module.prop" || fail "Unexpected module id in module.prop"
  grep -q "^version=.*-$short-release)$" "$check/module.prop" || fail "module.prop does not name commit $short"
  local signature
  while IFS= read -r signature; do
    [[ -z "$signature" ]] || grep -qaF -- "$signature" "$check/lib/arm64-v8a/libzygisk.so" ||
      fail "libzygisk.so does not know the zygote signature $signature"
  done <<< "$NEOZYGISK_REQUIRED_SIGNATURES"
  # Every file of the module comes with its own checksum, which the installer compares
  local sum
  while IFS= read -r -d '' sum; do
    [[ "$(sha256sum "${sum%.sha256}" | cut -d' ' -f1)" == "$(cat "$sum")" ]] || fail "Checksum mismatch for ${sum%.sha256}"
  done < <(find "$check" -name '*.sha256' -print0)

  rm -rf "$NEOZYGISK_OUT_DIR"
  mkdir -p "$NEOZYGISK_OUT_DIR"
  if [[ ${#APPLIED_PATCHES[@]} -gt 0 ]]; then
    # A patched build must not be mistaken for upstream's: the patch ID goes into the version and the file name
    local id
    id=$(patchId)
    sed -i "s/^version=\(.*\))$/version=\1, patched $id)/" "$check/module.prop"
    grep -q "^version=.*, patched $id)$" "$check/module.prop" || fail "Could not mark module.prop as patched"
    sha256sum "$check/module.prop" | cut -d' ' -f1 | tr -d '\n' > "$check/module.prop.sha256"
    zip="$NEOZYGISK_OUT_DIR/$(basename "$zip" .zip)-$id.zip"
    (cd "$check" && zip -q -r -X "$zip" .)
  else
    cp "$zip" "$NEOZYGISK_OUT_DIR/"
    zip="$NEOZYGISK_OUT_DIR/$(basename "$zip")"
  fi
  (cd "$NEOZYGISK_OUT_DIR" && sha256sum "$(basename "$zip")" > "$(basename "$zip").sha256")
  cat > "$NEOZYGISK_OUT_DIR/neozygisk-info.json" << EOF
{
  "repo": "$NEOZYGISK_REPO",
  "commit": "$NEOZYGISK_COMMIT",
  "describe": "$(git -C "$src" describe --tags --always)",
  "module_version": "$(grep '^version=' "$check/module.prop" | cut -d= -f2-)",
  "module_version_code": "$(grep '^versionCode=' "$check/module.prop" | cut -d= -f2-)",
  "patches": "${APPLIED_PATCHES[*]}",
  "rust_toolchain": "$NEOZYGISK_RUST_TOOLCHAIN",
  "zip": "$(basename "$zip")",
  "zip_sha256": "$(sha256sum "$zip" | cut -d' ' -f1)"
}
EOF
  print "Built $(basename "$zip")"
  cat "$NEOZYGISK_OUT_DIR/neozygisk-info.json"
}

function main() {
  checkPrerequisites
  checkoutSource
  applyPatches
  setupRust
  buildModule
  verifyAndPublish
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
