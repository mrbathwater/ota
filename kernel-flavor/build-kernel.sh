#!/usr/bin/env bash
#
# Builds the GrapheneOS kernel of a Pixel with a KernelSU variant and SUSFS built in.
#
# The result (kernel image and every kernel module, all built and signed together) is written to
# ${KERNEL_FLAVOR_OUT_DIR}. repack-images.py turns it into partition images for "avbroot ota patch --replace".
# This script never touches AVB or OTA signing keys, so it can run in a job without secrets.
#
# Requires git, python3 and what the Pixel kernel build needs on the host (libssl-dev for sign-file).

set -o nounset -o pipefail -o errexit

# Mandatory
DEVICE_ID=${DEVICE_ID:-}
# GrapheneOS release the kernel is built for, e.g. 2026121600 or 2026121601 (see kernelTag below)
OTA_VERSION=${OTA_VERSION:-}

KERNEL_FLAVOR_WORK_DIR=${KERNEL_FLAVOR_WORK_DIR:-"$PWD/.tmp/kernel-build"}
KERNEL_FLAVOR_OUT_DIR=${KERNEL_FLAVOR_OUT_DIR:-"$KERNEL_FLAVOR_WORK_DIR/out"}
# Extra arguments for bazel, e.g. "--jobs=2 --local_cpu_resources=2" on small machines
KERNEL_FLAVOR_BAZEL_ARGS=${KERNEL_FLAVOR_BAZEL_ARGS:-}

# KernelSU variant and SUSFS. They are pinned (and explained) per flavor in rooted-ota.sh, which calls this script.
KSU_NAME=${KSU_NAME:-}
KSU_REPO=${KSU_REPO:-}
KSU_TAG=${KSU_TAG:-}
KSU_COMMIT=${KSU_COMMIT:-}
# Commit whose number of ancestors is the KernelSU version. For forks that carry their changes on top of an
# upstream branch this is the upstream commit they are based on, so the version matches upstream's managers.
KSU_VERSION_BASE=${KSU_VERSION_BASE:-$KSU_COMMIT}
SUSFS_REPO=${SUSFS_REPO:-}
SUSFS_COMMIT=${SUSFS_COMMIT:-}

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

function print() {
  echo -e "$(date '+%Y-%m-%d %H:%M:%S'): $*"
}

function fail() {
  echo -e "\e[31m$(date '+%Y-%m-%d %H:%M:%S'): $*\e[0m" >&2
  exit 1
}

# Sets KERNEL_REPO, SUSFS_PATCH and KERNEL_DIST for the device.
# Only devices that have actually been built and booted belong here.
function deviceConfig() {
  case "$DEVICE_ID" in
    bluejay) # Pixel 6a (gs101), android14-6.1 GKI
      KERNEL_REPO=https://gitlab.com/grapheneos/kernel_pixel_6.1.git
      KERNEL_BUILD_TARGET=bluejay
      SUSFS_PATCH=50_add_susfs_in_gki-android14-6.1.patch
      ;;
    tokay) # Pixel 9 (zumapro), android14-6.1 GKI. One build for the whole "caimito" family (tokay, caiman, komodo)
      KERNEL_REPO=https://gitlab.com/grapheneos/kernel_pixel_6.1.git
      KERNEL_BUILD_TARGET=caimito
      SUSFS_PATCH=50_add_susfs_in_gki-android14-6.1.patch
      ;;
    panther) # Pixel 7 (gs201), android14-6.1 GKI. One build for the "pantah" family (panther, cheetah)
      KERNEL_REPO=https://gitlab.com/grapheneos/kernel_pixel_6.1.git
      KERNEL_BUILD_TARGET=pantah
      SUSFS_PATCH=50_add_susfs_in_gki-android14-6.1.patch
      ;;
    tangorpro) # Pixel Tablet (gs201), android14-6.1 GKI
      KERNEL_REPO=https://gitlab.com/grapheneos/kernel_pixel_6.1.git
      KERNEL_BUILD_TARGET=tangorpro
      SUSFS_PATCH=50_add_susfs_in_gki-android14-6.1.patch
      ;;
    *)
      fail "Device '$DEVICE_ID' is not supported by the self-built kernel flavors (yet)"
      ;;
  esac
  KERNEL_DIST="$KERNEL_FLAVOR_WORK_DIR/kernel/out/$KERNEL_BUILD_TARGET/dist"
}

# GrapheneOS tags its kernel sources with the OS release. Security preview releases (suffix 01) are built from
# sources that are not public yet, so there is no kernel tag for them. Their public counterpart (suffix 00) is the
# same release without the embargoed patches, which is the closest kernel that can be built from source.
function kernelTag() {
  local tag="$OTA_VERSION"
  if ! git ls-remote --exit-code --tags "$KERNEL_REPO" "refs/tags/$tag" >/dev/null 2>&1; then
    tag="${OTA_VERSION/%01/00}"
    git ls-remote --exit-code --tags "$KERNEL_REPO" "refs/tags/$tag" >/dev/null ||
      fail "Neither tag $OTA_VERSION nor $tag exists in $KERNEL_REPO"
    print "No kernel tag $OTA_VERSION (security preview), building public kernel sources of $tag instead" >&2
  fi
  echo "$tag"
}

# Clone a single commit without history
function fetchCommit() {
  local url="$1" commit="$2" dest="$3"
  git init -q "$dest"
  git -C "$dest" remote add origin "$url"
  git -C "$dest" fetch -q --depth 1 origin "$commit"
  git -C "$dest" checkout -q --detach FETCH_HEAD
  [[ "$(git -C "$dest" rev-parse HEAD)" == "$commit" ]] || fail "$url: checkout is not $commit"
}

function fetchSources() {
  KERNEL_TAG=$(kernelTag)
  KERNEL_ROOT="$KERNEL_FLAVOR_WORK_DIR/kernel"
  KERNEL_SRC="$KERNEL_ROOT/common/ack"

  if [[ ! -d "$KERNEL_ROOT" ]]; then
    print "Cloning $KERNEL_REPO at $KERNEL_TAG"
    git clone -q --depth 1 --branch "$KERNEL_TAG" --no-recurse-submodules "$KERNEL_REPO" "$KERNEL_ROOT"
    git -C "$KERNEL_ROOT" submodule update -q --init --depth 1 common/ack
  fi
  [[ "$(git -C "$KERNEL_ROOT" describe --tags --exact-match)" == "$KERNEL_TAG" ]] ||
    fail "$KERNEL_ROOT is not at tag $KERNEL_TAG. Delete it to start over."
  # Always start from pristine kernel sources, so the script can be re-run.
  # Files hidden from git by keepStockKernelRelease would survive a reset, so unhide them first.
  git -C "$KERNEL_SRC" ls-files -v | sed -n 's/^h //p' |
    xargs -r -d '\n' git -C "$KERNEL_SRC" update-index --no-assume-unchanged
  git -C "$KERNEL_SRC" reset -q --hard
  git -C "$KERNEL_SRC" clean -q -fdx

  local ksu="$KERNEL_FLAVOR_WORK_DIR/ksu" susfs="$KERNEL_FLAVOR_WORK_DIR/susfs4ksu" commit
  # The work dir is shared by all flavors, sources of another flavor are replaced
  if [[ -d "$ksu" && "$(git -C "$ksu" config --get remote.origin.url)" != "$KSU_REPO" ]]; then rm -rf "$ksu"; fi
  if [[ -d "$susfs" && "$(git -C "$susfs" rev-parse HEAD)" != "$SUSFS_COMMIT" ]]; then rm -rf "$susfs"; fi
  if [[ ! -d "$ksu" ]]; then
    # Full history: the KernelSU version is derived from the number of commits
    print "Cloning $KSU_REPO"
    git clone -q "$KSU_REPO" "$ksu"
  fi
  for commit in "$KSU_COMMIT" "$KSU_VERSION_BASE"; do
    # A pinned commit of a branch that was force pushed since is on no branch any more, ask for it by ID
    git -C "$ksu" cat-file -e "$commit^{commit}" 2> /dev/null || git -C "$ksu" fetch -q --tags origin "$commit" ||
      fail "Commit $commit is gone from $KSU_REPO. Pin a newer one in rooted-ota.sh."
  done
  git -C "$ksu" checkout -q --detach "$KSU_COMMIT"
  git -C "$ksu" merge-base --is-ancestor "$KSU_VERSION_BASE" "$KSU_COMMIT" ||
    fail "$KSU_VERSION_BASE is not an ancestor of $KSU_COMMIT"
  [[ "$(git -C "$ksu" describe --tags --abbrev=0 "$KSU_VERSION_BASE")" == "$KSU_TAG" ]] ||
    fail "$KSU_NAME tag $KSU_TAG is not the latest tag of $KSU_VERSION_BASE"

  if [[ ! -d "$susfs" ]]; then
    print "Fetching $SUSFS_REPO at $SUSFS_COMMIT"
    fetchCommit "$SUSFS_REPO" "$SUSFS_COMMIT" "$susfs"
  fi
}

function integrateKsu() {
  local ksu="$KERNEL_FLAVOR_WORK_DIR/ksu" count driver="$KERNEL_SRC/drivers/kernelsu"

  # A real directory instead of the symlink KernelSU's setup.sh creates: the Bazel sandbox only sees files
  # that live inside the kernel tree.
  # -L: KernelSU-Next's kernel/include/uapi is a symlink to a directory outside of kernel/
  cp -rL "$ksu/kernel" "$driver"
  if find "$driver" -type l | grep -q .; then fail "Dangling symlinks in $driver"; fi

  # Without a git repository the driver would fall back to version 1, which every manager rejects.
  # Pin the same values its Kbuild computes from git (30000 + number of commits, latest tag).
  count=$(git -C "$ksu" rev-list --count "$KSU_VERSION_BASE")
  KSU_VERSION=$((30000 + count))
  python3 - "$driver/Kbuild" "$count" "$KSU_TAG" <<'PY'
import sys
path, count, tag = sys.argv[1:]
text = open(path).read()
start, end = '# Try to detect Git repo intelligently\n', '# Calculate version if git version is available\n'
if text.count(start) != 1 or text.count(end) != 1 or text.index(start) > text.index(end):
    sys.exit('KernelSU Kbuild: version detection block not found, review integrateKsu')
pinned = (f'# Pinned, the kernel is not built from a KernelSU git checkout\n'
          f'KSU_GIT_VERSION := {count}\nKSU_GIT_TAG := {tag}\nKSU_GIT_VERSION_VALID := 1\n\n')
open(path, 'w').write(text[:text.index(start)] + pinned + text[text.index(end):])
PY

  # shellcheck disable=SC2016 # $(CONFIG_KSU) is for make, not for the shell
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$KERNEL_SRC/drivers/Makefile"
  # Same edit as KernelSU's setup.sh: source the Kconfig right before the final "endmenu"
  [[ "$(grep -c '^endmenu$' "$KERNEL_SRC/drivers/Kconfig")" == 1 ]] || fail "drivers/Kconfig: expected one endmenu"
  sed -i '/^endmenu$/i source "drivers/kernelsu/Kconfig"\n' "$KERNEL_SRC/drivers/Kconfig"
  print "Integrated $KSU_NAME $KSU_TAG (version $KSU_VERSION, commit ${KSU_COMMIT:0:12})"
}

function integrateSusfs() {
  local patches="$KERNEL_FLAVOR_WORK_DIR/susfs4ksu/kernel_patches" adapted="$KERNEL_FLAVOR_WORK_DIR/susfs-adapted.patch"

  cp "$patches"/fs/* "$KERNEL_SRC/fs/"
  cp "$patches"/include/linux/* "$KERNEL_SRC/include/linux/"

  python3 "$SCRIPT_DIR/adapt-susfs-patch.py" --kernel "$KERNEL_SRC" --patch "$patches/$SUSFS_PATCH" --output "$adapted"
  # Strict: no fuzz, no rejects. --recount only recomputes the line counts of hunks whose context was adapted.
  git -C "$KERNEL_SRC" apply --recount --check "$adapted" ||
    fail "The SUSFS patch does not apply to kernel $KERNEL_TAG. Add the new context drift to adapt-susfs-patch.py."
  git -C "$KERNEL_SRC" apply --recount "$adapted"
  SUSFS_VERSION=$(sed -n 's/^#define SUSFS_VERSION "\(.*\)"/\1/p' "$KERNEL_SRC/include/linux/susfs.h")
  print "Integrated SUSFS $SUSFS_VERSION"

  # Defaults of our own on top, so that they do not depend on a module on the device. See apply-defaults.py.
  local defaults=()
  if [[ -n "${STOCK_KERNEL_RELEASE:-}" && -n "${STOCK_KERNEL_VERSION:-}" ]]; then
    defaults=(--release "$STOCK_KERNEL_RELEASE" --version "$STOCK_KERNEL_VERSION")
  else
    print "No kernel identity of the stock OS given, uname will report this kernel as it is"
  fi
  python3 "$SCRIPT_DIR/apply-defaults.py" --source "$KERNEL_SRC/fs/susfs.c" \
    --boot-event "$KERNEL_SRC/drivers/kernelsu/runtime/boot_event.c" \
    --ioprio "$KERNEL_SRC/block/ioprio.c" "${defaults[@]}"
}

# The userspace tool that configures SUSFS, from the same sources as the kernel side. Modules from elsewhere
# ship one built for another SUSFS and lack commands this kernel has.
# Static, so that the very binary that passed the smoke test is the one that gets published.
function buildKsuSusfs() {
  local source="$KERNEL_FLAVOR_WORK_DIR/susfs4ksu/ksu_susfs" build="$KERNEL_FLAVOR_WORK_DIR/ksu_susfs-build"
  # Not the NDK r23 that comes with the kernel sources: its static binaries crash on this kernel
  local ndkBuild="${ANDROID_NDK_LATEST_HOME:-${ANDROID_NDK_HOME:-}}/ndk-build"
  [[ -x "$ndkBuild" ]] || fail "Building ksu_susfs needs an Android NDK, set ANDROID_NDK_HOME (looked for $ndkBuild)"
  rm -rf "$build"
  "$ndkBuild" -C "$source" NDK_PROJECT_PATH=. APP_BUILD_SCRIPT=jni/Android.mk NDK_APPLICATION_MK=jni/Application.mk \
    NDK_OUT="$build/obj" NDK_LIBS_OUT="$build/libs" APP_LDFLAGS=-static > "$build.log" 2>&1 ||
    { cat "$build.log" >&2; fail "Building ksu_susfs failed"; }
  KSU_SUSFS_BIN="$build/libs/arm64-v8a/ksu_susfs"
  [[ -s "$KSU_SUSFS_BIN" ]] || fail "Building ksu_susfs did not create $KSU_SUSFS_BIN"
  print "Built ksu_susfs for SUSFS $SUSFS_VERSION"
}

# The release string of the official kernel ends with the commit of its sources, e.g. 6.1.194-android14-11-g514632557abd.
# The build asks git for it and appends "-dirty" when tracked files are modified, which would announce the
# modification to everything that calls uname. Our kernel is built from these very sources, so tell git to not look at
# the files we patched. New files (KernelSU, susfs.c) are untracked and ignored by that check anyway.
# What really is in the kernel is recorded in kernel-info.json.
function keepStockKernelRelease() {
  git -C "$KERNEL_SRC" diff --name-only | xargs -r -d '\n' git -C "$KERNEL_SRC" update-index --assume-unchanged
  [[ -z "$(git -C "$KERNEL_SRC" status -uno --porcelain)" ]] || fail "Kernel sources still look modified to git"
  EXPECTED_KERNEL_RELEASE_SUFFIX="-g$(git -C "$KERNEL_SRC" rev-parse --short=12 HEAD)"
}

function buildKernel() {
  print "Building kernel and modules for $DEVICE_ID"
  (
    cd "$KERNEL_ROOT"
    # There is no "repo" checkout, the manifest tells the build which directories to stamp versions from.
    # Without it the kernel would get neither its source commit nor its source date.
    export KLEAF_REPO_MANIFEST=aosp_manifest.xml
    # shellcheck disable=SC2086
    "./build_${KERNEL_BUILD_TARGET}.sh" $KERNEL_FLAVOR_BAZEL_ARGS
    # The build script signs the modules with whatever "find out/ -name signing_key.pem" returns. Outputs of a
    # build in another location (work dir moved) make that two keys and the signing silently does nothing.
    [[ "$(find out/ -type f -name signing_key.pem | wc -l)" == 1 ]] ||
      fail "Expected exactly one module signing key in $KERNEL_ROOT/out. Delete that folder and build again."
  )
  [[ -f "$KERNEL_DIST/Image.lz4" ]] || fail "Build did not produce $KERNEL_DIST/Image.lz4"
}

# Check what was really compiled into the image instead of trusting the configuration
function verifyKernel() {
  local config="$KERNEL_FLAVOR_WORK_DIR/kernel.config" option
  "$KERNEL_SRC/scripts/extract-ikconfig" "$KERNEL_DIST/Image" > "$config"
  # The first two are the point of the exercise. The others are what GrapheneOS ships and what keeps the
  # original modules' expectations (signature enforcement, CFI, struct layout randomization) intact.
  for option in KSU KSU_SUSFS KSU_SUSFS_SUS_MOUNT KSU_SUSFS_SUS_PATH KSU_SUSFS_SUS_KSTAT \
    KSU_SUSFS_SPOOF_UNAME KSU_SUSFS_PRIORITY_UID_FILTER \
    MODULE_SIG_FORCE MODVERSIONS CFI_CLANG RANDSTRUCT_FULL; do
    grep -qx "CONFIG_${option}=y" "$config" || fail "Built kernel does not have CONFIG_${option}=y"
  done
  KERNEL_RELEASE=$(grep -a -o -m1 'Linux version [^ ]*' "$KERNEL_DIST/Image" | head -n1 | cut -d' ' -f3)
  [[ -n "$KERNEL_RELEASE" ]] || fail "Cannot find the kernel release string in the image"
  [[ "$KERNEL_RELEASE" == *"$EXPECTED_KERNEL_RELEASE_SUFFIX" ]] ||
    fail "Kernel release $KERNEL_RELEASE does not end with $EXPECTED_KERNEL_RELEASE_SUFFIX like the official kernel"
  if [[ -n "${STOCK_KERNEL_RELEASE:-}" ]]; then
    grep -a -q -F "$STOCK_KERNEL_RELEASE" "$KERNEL_DIST/Image" && grep -a -q -F "$STOCK_KERNEL_VERSION" "$KERNEL_DIST/Image" ||
      fail "Built kernel does not contain the kernel identity of the stock OS"
  fi
  print "Kernel $KERNEL_RELEASE has $KSU_NAME and SUSFS built in"
}

function collectOutput() {
  rm -rf "$KERNEL_FLAVOR_OUT_DIR"
  mkdir -p "$KERNEL_FLAVOR_OUT_DIR/dist"
  # Everything repack-images.py needs. Never the module signing key: it only exists in Bazel's output
  # directory and is thrown away with it, so nobody can sign further modules for this kernel.
  cp "$KERNEL_DIST/Image" "$KERNEL_DIST/Image.lz4" "$KERNEL_DIST"/*.ko "$KERNEL_FLAVOR_OUT_DIR/dist/"
  cp "$KERNEL_FLAVOR_WORK_DIR/kernel.config" "$KERNEL_FLAVOR_OUT_DIR/kernel.config"
  cp "$KSU_SUSFS_BIN" "$KERNEL_FLAVOR_OUT_DIR/ksu_susfs"
  if find "$KERNEL_FLAVOR_OUT_DIR" \( -name '*.pem' -o -name '*.key' -o -name '*.pk8' \) | grep -q .; then
    fail "Refusing to publish private key material"
  fi
  cat > "$KERNEL_FLAVOR_OUT_DIR/kernel-info.json" <<JSON
{
  "device": "$DEVICE_ID",
  "ota_version": "$OTA_VERSION",
  "kernel_tag": "$KERNEL_TAG",
  "kernel_wrapper_commit": "$(git -C "$KERNEL_ROOT" rev-parse HEAD)",
  "kernel_commit": "$(git -C "$KERNEL_SRC" rev-parse HEAD)",
  "kernel_release": "$KERNEL_RELEASE",
  "ksu_name": "$KSU_NAME",
  "ksu_repo": "$KSU_REPO",
  "ksu_tag": "$KSU_TAG",
  "ksu_commit": "$KSU_COMMIT",
  "ksu_version": $KSU_VERSION,
  "susfs_repo": "$SUSFS_REPO",
  "susfs_commit": "$SUSFS_COMMIT",
  "susfs_version": "$SUSFS_VERSION",
  "ksu_susfs_sha256": "$(sha256sum "$KSU_SUSFS_BIN" | cut -d' ' -f1)",
  "stock_build": "${STOCK_BUILD:-}",
  "stock_kernel_release": "${STOCK_KERNEL_RELEASE:-}",
  "stock_kernel_version": "${STOCK_KERNEL_VERSION:-}"
}
JSON
  cat "$KERNEL_FLAVOR_OUT_DIR/kernel-info.json"
  print "Kernel output written to $KERNEL_FLAVOR_OUT_DIR"
}

function prepareSources() {
  local var
  for var in DEVICE_ID OTA_VERSION KSU_NAME KSU_REPO KSU_TAG KSU_COMMIT SUSFS_REPO SUSFS_COMMIT; do
    [[ -n "${!var}" ]] || fail "Missing mandatory param $var. This script is meant to be called by rooted-ota.sh."
  done
  mkdir -p "$KERNEL_FLAVOR_WORK_DIR"
  deviceConfig
  fetchSources
  integrateKsu
  integrateSusfs
  keepStockKernelRelease
}

function main() {
  prepareSources
  buildKernel
  verifyKernel
  buildKsuSusfs
  collectOutput
}

# Allow sourcing for running single steps, e.g. ". build-kernel.sh && prepareSources"
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main
fi
