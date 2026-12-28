#!/usr/bin/env bash
# Builds the NeoZygisk module from a pinned upstream commit, without any changes to its code.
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
  for tool in git java rustup cargo unzip sha256sum; do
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
  [[ -z "$(git -C "$src" status --porcelain)" ]] || fail "The build changed tracked files of NeoZygisk"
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
  # Every file of the module comes with its own checksum, which the installer compares
  local sum
  while IFS= read -r -d '' sum; do
    [[ "$(sha256sum "${sum%.sha256}" | cut -d' ' -f1)" == "$(cat "$sum")" ]] || fail "Checksum mismatch for ${sum%.sha256}"
  done < <(find "$check" -name '*.sha256' -print0)

  mkdir -p "$NEOZYGISK_OUT_DIR"
  cp "$zip" "$NEOZYGISK_OUT_DIR/"
  (cd "$NEOZYGISK_OUT_DIR" && sha256sum "$(basename "$zip")" > "$(basename "$zip").sha256")
  cat > "$NEOZYGISK_OUT_DIR/neozygisk-info.json" << EOF
{
  "repo": "$NEOZYGISK_REPO",
  "commit": "$NEOZYGISK_COMMIT",
  "describe": "$(git -C "$src" describe --tags --always)",
  "module_version": "$(grep '^version=' "$check/module.prop" | cut -d= -f2-)",
  "module_version_code": "$(grep '^versionCode=' "$check/module.prop" | cut -d= -f2-)",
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
  setupRust
  buildModule
  verifyAndPublish
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
