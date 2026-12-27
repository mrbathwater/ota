#!/usr/bin/env bash

# Requires git, jq, and curl

KEY_AVB=${KEY_AVB:-avb.key}
KEY_OTA=${KEY_OTA:-ota.key}
CERT_OTA=${CERT_OTA:-ota.crt}
# Or else, set these env vars
KEY_AVB_BASE64=${KEY_AVB_BASE64:-''}
KEY_OTA_BASE64=${KEY_OTA_BASE64:-''}
CERT_OTA_BASE64=${CERT_OTA_BASE64:-''}

# Set these env vars, or else these params will be queries interactively
# PASSPHRASE_AVB
# PASSPHRASE_OTA

# Enable debug output only after sensitive vars have been set, to reduce risk of leak
DEBUG=${DEBUG:-''}
if [[ -n "${DEBUG}" ]]; then set -x; fi

# Mandatory params
DEVICE_ID=${DEVICE_ID:-} # See here for device IDs https://grapheneos.org/releases
GITHUB_TOKEN=${GITHUB_TOKEN:-''}
GITHUB_REPO=${GITHUB_REPO:-''}

# Optional
# If you want an OTA patched with magisk, set the preinit for your device
MAGISK_PREINIT_DEVICE=${MAGISK_PREINIT_DEVICE:-}
# Skip creation of rootless OTA by setting to "true"
SKIP_ROOTLESS=${SKIP_ROOTLESS:-'true'}
# Create an OTA with a self-built kernel containing a KernelSU variant and SUSFS, by setting to the name of the
# flavor: "ksun" (KernelSU-Next). One per run. See kernel-flavor/README.md
KERNEL_FLAVOR=${KERNEL_FLAVOR:-}
# https://grapheneos.org/releases#stable-channel
OTA_VERSION=${OTA_VERSION:-'latest'}

# It's recommended to pin magisk version in combination with AVB_ROOT_VERSION.
# Breaking changes in magisk might need to be adapted in new avbroot version
# Find latest magisk version here: https://github.com/topjohnwu/Magisk/releases, or:
# curl --fail -sL -I -o /dev/null -w '%{url_effective}' https://github.com/topjohnwu/Magisk/releases/latest | sed 's/.*\/tag\///;'
# renovate: datasource=github-releases packageName=topjohnwu/Magisk versioning=semver-coerced
DEFAULT_MAGISK_VERSION=v31.1
MAGISK_VERSION=${MAGISK_VERSION:-${DEFAULT_MAGISK_VERSION}}

# What goes into the kernel of the flavors with a self-built kernel. Everything is pinned by commit: SUSFS consists
# of a kernel half (patch from SUSFS_REPO) and a KernelSU half (inside KSU_REPO) that only fit together when they
# are from the same point in time. The manager app on the device has to be the one of the KernelSU variant.
case "$KERNEL_FLAVOR" in
  ksun)
    # KernelSU-Next with SUSFS built in, as maintained by pershoot on top of KernelSU-Next's dev branch.
    # That branch is rebased (force pushed) regularly. To update, take the head of dev-susfs as KSU_COMMIT, the
    # head of gki-android14-6.1-dev as SUSFS_COMMIT and find the other two with:
    #   git merge-base "$KSU_COMMIT" origin/dev    and    git describe --tags --abbrev=0 "$KSU_VERSION_BASE"
    export KSU_NAME=${KSU_NAME:-KernelSU-Next}
    export KSU_REPO=${KSU_REPO:-https://github.com/pershoot/KernelSU-Next.git}
    export KSU_COMMIT=${KSU_COMMIT:-ca03c0f9b08dbf74694f3f5480bb39c9df3c43f2}
    export KSU_VERSION_BASE=${KSU_VERSION_BASE:-637c18ba359ea6e63bb7d32e1876853513dc447c}
    export KSU_TAG=${KSU_TAG:-v3.4.2}
    export SUSFS_REPO=${SUSFS_REPO:-https://gitlab.com/pershoot/susfs4ksu.git}
    export SUSFS_COMMIT=${SUSFS_COMMIT:-11a98915f8273cc5f4e2e680b791db7886432551}
    ;;
  '') ;;
  *)
    echo "Unknown KERNEL_FLAVOR '$KERNEL_FLAVOR'" >&2
    exit 1
    ;;
esac

SKIP_CLEANUP=${SKIP_CLEANUP:-''}

# For committing to GH pages in different repo, clone it to a different folder and set this var
PAGES_REPO_FOLDER=${PAGES_REPO_FOLDER:-''}

# Set asset released by this script to latest version, even when OTA_VERSION already exists for this device
FORCE_OTA_SERVER_UPLOAD=${FORCE_OTA_SERVER_UPLOAD:-'false'}
# Forces the artifacts to be built (and uploaded to a release)
# even it a release already contains the combination of device and flavor.
# This will lead to multiple artifacts with different commits on the release (that are not linked in the OTA server and thus are likely never used).
# However, except for test builds, we want the changes to be rolled out with new version.
# So these artifacts are just a waste of storage resources. Example
# shiba-2025020500-3e0add9-rootless.zip
# shiba-2025020500-6718632-rootless.zip
FORCE_BUILD=${FORCE_BUILD:-'false'}
# Skip setting asset released by this script to latest version, even when OTA_VERSION is latest for this device
# Takes precedence over FORCE_OTA_SERVER_UPLOAD
SKIP_OTA_SERVER_UPLOAD=${SKIP_OTA_SERVER_UPLOAD:-'false'}
# Skip patching modules (custota and oemunlockunboot) into OTA
SKIP_MODULES=${SKIP_MODULES:-'false'}
# Upload OTA to test folder on OTA server
UPLOAD_TEST_OTA=${UPLOAD_TEST_OTA:-false}

OTA_CHANNEL=${OTA_CHANNEL:-stable-security-preview} # Alternative: 'stable' or 'alpha'
NO_COLOR=${NO_COLOR:-''}
OTA_BASE_URL="https://releases.grapheneos.org"

# Must support DEFAULT_MAGISK_VERSION: Magisk v31.1 (version code 31100) needs avbroot >= 3.37.1
# renovate: datasource=github-releases packageName=chenxiaolong/avbroot versioning=semver
AVB_ROOT_VERSION=3.37.1
# renovate: datasource=github-releases packageName=chenxiaolong/Custota versioning=semver-coerced
CUSTOTA_VERSION=6.8
# Must be kept in sync with AFSR_VERSION: afsr 2.0.0 changed the TOML written by "afsr unpack",
# which patch.py only understands from commit 9161b3e ("Add support for afsr 2.0.0") or later.
# renovate: datasource=git-refs packageName=https://github.com/chenxiaolong/my-avbroot-setup currentValue=master
PATCH_PY_COMMIT=4c7d09c0eda8cb03c859d8315ea748e1978a8a35
# renovate: datasource=docker packageName=python
PYTHON_VERSION=3.14.8-alpine
# renovate: datasource=github-releases packageName=chenxiaolong/OEMUnlockOnBoot versioning=semver-coerced
OEMUNLOCKONBOOT_VERSION=1.4
# renovate: datasource=github-releases packageName=chenxiaolong/afsr versioning=semver
AFSR_VERSION=2.0.0

# Where to find the OTA of the stock OS a release is based on, see findStockKernelIdentity
STOCK_BUILD_INDEX_REPO=${STOCK_BUILD_INDEX_REPO:-'https://github.com/GrapheneOS/adevtool.git'}
STOCK_OTA_URL=${STOCK_OTA_URL:-'https://dl.google.com/dl/android/aosp'}

CHENXIAOLONG_PK='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDOe6/tBnO7xZhAWXRj3ApUYgn+XZ0wnQiXM8B7tPgv4'
GIT_PUSH_RETRIES=10

set -o nounset -o pipefail -o errexit

declare -A POTENTIAL_ASSETS

function generateKeys() {
  downloadAvBroot
  # https://github.com/chenxiaolong/avbroot/tree/077a80f4ce7233b0e93d4a1477d09334af0da246#generating-keys
  # Generate the AVB and OTA signing keys.
  .tmp/avbroot key generate-key -o $KEY_AVB
  .tmp/avbroot key generate-key -o $KEY_OTA

  # Convert the public key portion of the AVB signing key to the AVB public key metadata format.
  # This is the format that the bootloader requires when setting the custom root of trust.
  .tmp/avbroot key extract-avb -k $KEY_AVB -o avb_pkmd.bin

  # Generate a self-signed certificate for the OTA signing key. This is used by recovery to verify OTA updates when sideloading.
  .tmp/avbroot key generate-cert -k $KEY_OTA -o $CERT_OTA

  echo Upload these to your CI server, if necessary.
  echo The script takes these values as env or file
  key2base64
}

function key2base64() {
  KEY_AVB_BASE64=$(base64 -w0 "$KEY_AVB") && echo "KEY_AVB_BASE64=$KEY_AVB_BASE64"
  KEY_OTA_BASE64=$(base64 -w0 "$KEY_OTA") && echo "KEY_OTA_BASE64=$KEY_OTA_BASE64"
  CERT_OTA_BASE64=$(base64 -w0 "$CERT_OTA") && echo "CERT_OTA_BASE64=$CERT_OTA_BASE64"
  export KEY_AVB_BASE64 KEY_OTA_BASE64 CERT_OTA_BASE64
}

function createAndReleaseRootedOta() {
  createRootedOta
  releaseOta

  createOtaServerData
  uploadOtaServerData
}

function createRootedOta() {
  [[ "$SKIP_CLEANUP" != 'true' ]] && trap cleanup EXIT ERR

  findLatestVersion
  checkBuildNecessary
  downloadAndroidDependencies
  if [[ -n "$KERNEL_FLAVOR" && "${POTENTIAL_ASSETS[$KERNEL_FLAVOR]+isset}" ]]; then
    # No-op if the images already exist, e.g. because another CI job built them
    createKernelImages
  fi
  patchOTAs
}

function cleanup() {
  print "Cleaning up..."
  rm -rf .tmp
  unset KEY_AVB_BASE64 KEY_OTA_BASE64 CERT_OTA_BASE64
  print "Cleanup complete."
}

function checkBuildNecessary() {
  local currentCommit
  currentCommit=$(git rev-parse --short HEAD)
  POTENTIAL_ASSETS=()
    
  if [[ -n "$MAGISK_PREINIT_DEVICE" ]]; then 
    # e.g. oriole-2023121200-magisk-v26.4-4647f74-dirty.zip
    POTENTIAL_ASSETS['magisk']="${DEVICE_ID}-${OTA_VERSION}-${currentCommit}-magisk-${MAGISK_VERSION}$(createAssetSuffix).zip"
  else 
    printGreen "MAGISK_PREINIT_DEVICE not set for device, not creating magisk OTA"
  fi
  
  if [[ "$SKIP_ROOTLESS" != 'true' ]]; then
    POTENTIAL_ASSETS['rootless']="${DEVICE_ID}-${OTA_VERSION}-${currentCommit}-rootless$(createAssetSuffix).zip"
  else
    printGreen "SKIP_ROOTLESS set, not creating rootless OTA"
  fi

  if [[ -n "$KERNEL_FLAVOR" ]]; then
    # e.g. bluejay-2026121601-4647f74-ksun-v3.4.2-ca03c0f.zip
    POTENTIAL_ASSETS[$KERNEL_FLAVOR]="${DEVICE_ID}-${OTA_VERSION}-${currentCommit}-${KERNEL_FLAVOR}-${KSU_TAG}-${KSU_COMMIT:0:7}$(createAssetSuffix).zip"
  fi

  RELEASE_ID=''
  local response

  if [[ -z "$GITHUB_REPO" ]]; then print "Env Var GITHUB_REPO not set, skipping check for existing release" && return; fi

  print "Potential release: ${OTA_VERSION}"

  local params=()
  local url="https://api.github.com/repos/${GITHUB_REPO}/releases"

  if [ -n "${GITHUB_TOKEN}" ]; then
    params+=("-H" "Authorization: token ${GITHUB_TOKEN}")
  fi

  params+=("-H" "Accept: application/vnd.github.v3+json")
  response=$(
    curl --fail -sL "${params[@]}" "${url}" |
      jq --arg release_tag "${OTA_VERSION}" '.[] | select(.tag_name == $release_tag) | {id, tag_name, name, published_at, assets}'
  )

  if [[ -n ${response} ]]; then
    RELEASE_ID=$(echo "${response}" | jq -r '.id')
    print "Release ${OTA_VERSION} exists. ID=$RELEASE_ID"
    
    for flavor in "${!POTENTIAL_ASSETS[@]}"; do
      local selectedAsset POTENTIAL_ASSET_NAME="${POTENTIAL_ASSETS[$flavor]}"
      print "Checking if asset exists ${POTENTIAL_ASSET_NAME}"
      
      # Save some storage by not building and uploading every new commit as asset
      selectedAsset=$(echo "${response}" | jq -r --arg assetPrefix "${DEVICE_ID}-${OTA_VERSION}" \
        '.assets[] | select(.name | startswith($assetPrefix)) | .name' \
          | grep "${flavor}" || true)
  
      if [[ -n "${selectedAsset}" ]] && [[ "$FORCE_BUILD" != 'true' ]] && [[ "$UPLOAD_TEST_OTA" != 'true' ]]; then
        printGreen "Skipping build of asset name '$POTENTIAL_ASSET_NAME'. Because this flavor already is released with a different commit." \
          "Set FORCE_BUILD or UPLOAD_TEST_OTA to force. Assets found on release: ${selectedAsset//$'\n'/ }"
        unset "POTENTIAL_ASSETS[$flavor]"
      else
        print "No asset found with name '$POTENTIAL_ASSET_NAME'."
      fi
    done
    
    if [ "${#POTENTIAL_ASSETS[@]}" -eq 0 ]; then
      printGreen "All potential assets already exist. Exiting"
      exit 0
    fi
  else
    print "Release ${OTA_VERSION} does not exist."
  fi

  if [ "${#POTENTIAL_ASSETS[@]}" -eq 0 ]; then
    printGreen "No flavor is enabled for $DEVICE_ID in this run. Exiting"
    exit 0
  fi
}

function checkMandatoryVariable() {
  for var_name in "$@"; do
    local var_value="${!var_name}"

    if [[ -z "$var_value" ]]; then
      printRed "Missing mandatory param $var_name"
      exit 1
    fi
  done
}

function createAssetSuffix() {
  local suffix=''
  if [[ "${SKIP_MODULES}" == 'true' ]]; then
    suffix+='-minimal'
  fi 
  if [[ "${UPLOAD_TEST_OTA}" == 'true' ]]; then
    suffix+='-test'
  fi
  if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
    suffix+='-dirty'
  fi
  echo "$suffix"
}

function downloadAndroidDependencies() {
  checkMandatoryVariable 'MAGISK_VERSION' 'OTA_TARGET'

  mkdir -p .tmp
  if ! ls ".tmp/magisk-$MAGISK_VERSION.apk" >/dev/null 2>&1 && [[ "${POTENTIAL_ASSETS['magisk']+isset}" ]]; then
    curl --fail -sLo ".tmp/magisk-$MAGISK_VERSION.apk" "https://github.com/topjohnwu/Magisk/releases/download/$MAGISK_VERSION/Magisk-$MAGISK_VERSION.apk"
  fi

  if ! ls ".tmp/$OTA_TARGET.zip" >/dev/null 2>&1; then
    curl --fail -sLo ".tmp/$OTA_TARGET.zip" "$OTA_URL"
  fi
}

function findLatestVersion() {
  checkMandatoryVariable DEVICE_ID

  if [[ "$MAGISK_VERSION" == 'latest' ]]; then
    MAGISK_VERSION=$(curl --fail -sL -I -o /dev/null -w '%{url_effective}' https://github.com/topjohnwu/Magisk/releases/latest | sed 's/.*\/tag\///;')
  fi
  print "Magisk version: $MAGISK_VERSION"

  # Search for a new version grapheneos.
  # e.g. https://releases.grapheneos.org/shiba-stable

  if [[ "$OTA_VERSION" == 'latest' ]]; then
    OTA_VERSION=$(curl --fail -sL "$OTA_BASE_URL/$DEVICE_ID-$OTA_CHANNEL" | head -n1 | awk '{print $1;}')
  fi
  GRAPHENE_TYPE=${GRAPHENE_TYPE:-'ota_update'} # Other option: factory
  OTA_TARGET="$DEVICE_ID-$GRAPHENE_TYPE-$OTA_VERSION"
  OTA_URL="$OTA_BASE_URL/$OTA_TARGET.zip"
  # e.g.  shiba-ota_update-2023121200
  print "OTA target: $OTA_TARGET; OTA URL: $OTA_URL"
}

function downloadAvBroot() {
  downloadAndVerifyFromChenxiaolong 'avbroot' "$AVB_ROOT_VERSION"
}

function downloadAndVerifyFromChenxiaolong() {
  local repo="$1"
  local version="$2"
  local artifact="${3:-$1}" # optional: If not set, use repo name
  
  local url="https://github.com/chenxiaolong/${repo}/releases/download/v${version}/${artifact}-${version}-x86_64-unknown-linux-gnu.zip"
  local downloadedZipFile
  downloadedZipFile="$(mktemp)"
  
  mkdir -p .tmp

  if ! ls ".tmp/${artifact}" >/dev/null 2>&1; then
    curl --fail -sL "${url}" > "${downloadedZipFile}"
    curl --fail -sL "${url}.sig" > "${downloadedZipFile}.sig"
    
    # Validate against author's public key
    ssh-keygen -Y verify -I chenxiaolong -f <(echo "chenxiaolong $CHENXIAOLONG_PK") -n file \
      -s "${downloadedZipFile}.sig" < "${downloadedZipFile}"
    
    echo N | unzip "${downloadedZipFile}" -d .tmp
    rm "${downloadedZipFile}"*
    chmod +x ".tmp/${artifact}" # e.g. .tmp/custota-tool
  fi
}

function patchOTAs() {

  downloadAvBroot
  downloadAndVerifyFromChenxiaolong 'afsr' "$AFSR_VERSION"
  if ! ls ".tmp/custota.zip" >/dev/null 2>&1; then
    curl --fail -sL "https://github.com/chenxiaolong/Custota/releases/download/v${CUSTOTA_VERSION}/Custota-${CUSTOTA_VERSION}-release.zip" > .tmp/custota.zip
    curl --fail -sL "https://github.com/chenxiaolong/Custota/releases/download/v${CUSTOTA_VERSION}/Custota-${CUSTOTA_VERSION}-release.zip.sig" > .tmp/custota.zip.sig
  fi
  if ! ls ".tmp/oemunlockonboot.zip" >/dev/null 2>&1; then
    curl --fail -sL "https://github.com/chenxiaolong/OEMUnlockOnBoot/releases/download/v${OEMUNLOCKONBOOT_VERSION}/OEMUnlockOnBoot-${OEMUNLOCKONBOOT_VERSION}-release.zip" > .tmp/oemunlockonboot.zip
    curl --fail -sL "https://github.com/chenxiaolong/OEMUnlockOnBoot/releases/download/v${OEMUNLOCKONBOOT_VERSION}/OEMUnlockOnBoot-${OEMUNLOCKONBOOT_VERSION}-release.zip.sig" > .tmp/oemunlockonboot.zip.sig
  fi
  if ! ls ".tmp/my-avbroot-setup" >/dev/null 2>&1; then
    git clone https://github.com/chenxiaolong/my-avbroot-setup .tmp/my-avbroot-setup
    (cd .tmp/my-avbroot-setup && git checkout ${PATCH_PY_COMMIT})
  fi

  base642key

  for flavor in "${!POTENTIAL_ASSETS[@]}"; do
    local targetFile=".tmp/${POTENTIAL_ASSETS[$flavor]}"

    if ls "$targetFile" >/dev/null 2>&1; then
      printGreen "File $targetFile already exists locally, not patching."
    else
      local args=()

      args+=("--output" "$targetFile")
      if [[ "$flavor" == "$KERNEL_FLAVOR" ]]; then
        # patch.py reads the images it modifies (e.g. vendor_boot) from its input OTA. The kernel modules live in
        # some of those very images, so they have to be in the OTA before patch.py runs.
        replaceKernelInOta ".tmp/$OTA_TARGET-$flavor.zip"
        args+=("--input" ".tmp/$OTA_TARGET-$flavor.zip")
        # That OTA is signed with our keys already, make sure that it really is what goes in
        args+=("--verify-public-key-avb" ".tmp/kernel-flavor-avb_pkmd.bin")
        args+=("--verify-cert-ota" "$CERT_OTA")
      else
        args+=("--input" ".tmp/$OTA_TARGET.zip")
      fi
      args+=("--sign-key-avb" "$KEY_AVB")
      args+=("--sign-key-ota" "$KEY_OTA")
      args+=("--sign-cert-ota" "$CERT_OTA")
      if [[ "$flavor" == 'magisk' ]]; then
        args+=("--patch-arg=--magisk" "--patch-arg" ".tmp/magisk-$MAGISK_VERSION.apk")
        args+=("--patch-arg=--magisk-preinit-device" "--patch-arg" "$MAGISK_PREINIT_DEVICE")
      fi

      # If env vars not set, passphrases will be queried interactively
      if [ -v PASSPHRASE_AVB ]; then
        args+=("--pass-avb-env-var" "PASSPHRASE_AVB")
      fi

      if [ -v PASSPHRASE_OTA ]; then
        args+=("--pass-ota-env-var" "PASSPHRASE_OTA")
      fi

      if [[ "${SKIP_MODULES}" != 'true' ]]; then
        args+=("--module-custota" ".tmp/custota.zip")
        args+=("--module-oemunlockonboot" ".tmp/oemunlockonboot.zip")
      fi
      # We create csig and device JSON for OTA later if necessary
      args+=("--skip-custota-tool")

      # We need to add .tmp to PATH, but we can't use $PATH: because this would be the PATH of the host not the container
      # Python image is designed to run as root, so chown the files it creates back at the end
      # ... room for improvement
      # my-avbroot-setup declares its python dependencies in pyproject.toml + uv.lock (no more requirements.txt),
      # so run patch.py via uv, which installs exactly the locked versions into .tmp/my-avbroot-setup/.venv.
      # --project only selects the pyproject/lock to use; relative paths in ${args} still resolve against /app.
      # shellcheck disable=SC2046
      docker run --rm -i $(tty &>/dev/null && echo '-t') -v "$PWD:/app"  -w /app \
        -e PATH='/bin:/usr/local/bin:/sbin:/usr/bin/:/app/.tmp' \
        --env-file <(env) \
        python:${PYTHON_VERSION} sh -c \
          "apk add openssh && \
           pip install uv && \
           uv run --locked --project .tmp/my-avbroot-setup .tmp/my-avbroot-setup/patch.py ${args[*]} ; result=\$?; \
           chown -R $(id -u):$(id -g) .tmp; exit \$result"
    
       printGreen "Finished patching file ${targetFile}"
    fi
    
  done
}

# Folder containing the partition images with the self-built kernel of KERNEL_FLAVOR and its modules
function kernelImagesDir() {
  echo ".tmp/kernel-images/${KERNEL_FLAVOR}-${DEVICE_ID}-${OTA_VERSION}-${KSU_COMMIT:0:7}"
}

# Partitions of DEVICE_ID that carry the kernel or kernel modules. All of them are replaced together, a kernel only
# loads the modules of its own build. Find them for a new device with: avbroot ota extract --all, then look for
# the kernel (boot) and for *.ko files in the ramdisks of the boot images and in the *_dlkm images.
function kernelPartitions() {
  case "$DEVICE_ID" in
    bluejay) echo "boot vendor_boot vendor_dlkm" ;;
    tokay | panther | tangorpro) echo "boot vendor_kernel_boot vendor_dlkm system_dlkm" ;;
    *)
      printRed "Device '$DEVICE_ID' is not supported by the self-built kernel flavors (yet)"
      exit 1
      ;;
  esac
}

# Builds GrapheneOS' kernel for DEVICE_ID with the KernelSU variant of KERNEL_FLAVOR and SUSFS and puts it (and all its modules) into the
# partition images of the OTA. Needs no signing keys, so that CI can run it in a job without secrets.
# Requires findLatestVersion to be run first.
# Finds out how the kernel of the stock OS this release is based on identifies itself (uname), so that our kernel
# can report the same: sets STOCK_BUILD, STOCK_KERNEL_RELEASE and STOCK_KERNEL_VERSION.
# The stock OTA is looked up in the build index GrapheneOS maintains for its own builds and verified against the
# checksum in there. If it cannot be found (e.g. a release based on a build Google has not published), the kernel
# is built without it instead of holding back the release: kernel-info.json then has empty stock_* fields.
function findStockKernelIdentity() {
  local workDir="$1" index entry checksum file kernel
  STOCK_BUILD='' STOCK_KERNEL_RELEASE='' STOCK_KERNEL_VERSION=''
  if [[ "${KERNEL_FLAVOR_SKIP_STOCK_IDENTITY:-}" == 'true' ]]; then return; fi

  STOCK_BUILD=$(unzip -p ".tmp/$OTA_TARGET.zip" META-INF/com/android/metadata |
    sed -n 's|^post-build=[^:]*:[^/]*/\([^/]*\)/.*|\1|p')
  rm -rf "$workDir/stock"
  mkdir -p "$workDir/stock"
  if ! git clone --quiet --depth 1 "$STOCK_BUILD_INDEX_REPO" "$workDir/stock/index"; then
    printRed "Cannot fetch the build index, building without the kernel identity of the stock OS"
    return
  fi
  index="$workDir/stock/index/config/build-index/build-index-main.yml"
  entry=$(awk -v key="$DEVICE_ID $STOCK_BUILD:" \
    '$0 == key { found = 1; next } found && /^[^ ]/ { exit } found && $1 == "ota:" { print $2, $3 }' "$index")
  read -r checksum file <<< "$entry"
  if [[ ! "$checksum" =~ ^[0-9a-f]{64}$ || ! "$file" =~ ^[A-Za-z0-9._-]+\.zip$ ]]; then
    printRed "No stock OTA known for $DEVICE_ID $STOCK_BUILD, building without the kernel identity of the stock OS"
    return
  fi
  if ! curl --fail --silent --show-error --location --retry 3 -o "$workDir/stock/ota.zip" "$STOCK_OTA_URL/$file"; then
    printRed "Cannot download $file, building without the kernel identity of the stock OS"
    return
  fi
  # A wrong checksum is not a reason to carry on without, but one to stop
  echo "$checksum  $workDir/stock/ota.zip" | sha256sum --check --status ||
    { printRed "Checksum of $file does not match the build index"; exit 1; }

  .tmp/avbroot ota extract --input "$workDir/stock/ota.zip" --directory "$workDir/stock" --partition boot
  (cd "$workDir/stock" && "$OLDPWD/.tmp/avbroot" boot unpack --quiet --input boot.img)
  kernel="$workDir/stock/kernel.img"
  lz4 -dc "$kernel" > "$kernel.raw" 2> /dev/null || gzip -dc "$kernel" > "$kernel.raw" 2> /dev/null || cp "$kernel" "$kernel.raw"
  STOCK_KERNEL_RELEASE=$(grep -a -o -m1 'Linux version [^ ]*' "$kernel.raw" | head -n1 | cut -d' ' -f3)
  STOCK_KERNEL_VERSION=$(grep -a -o -m1 -E '#[0-9]+ SMP PREEMPT [A-Za-z0-9: ]+ UTC [0-9]{4}' "$kernel.raw" | head -n1)
  rm -rf "$workDir/stock"
  if [[ -z "$STOCK_KERNEL_RELEASE" || -z "$STOCK_KERNEL_VERSION" ]]; then
    printRed "Cannot read the kernel identity from $file"
    exit 1
  fi
  printGreen "Stock $DEVICE_ID $STOCK_BUILD runs kernel $STOCK_KERNEL_RELEASE $STOCK_KERNEL_VERSION"
}

function createKernelImages() {
  local imagesDir workDir
  imagesDir="$(kernelImagesDir)"
  workDir="$PWD/.tmp/kernel-build" # Not .tmp/<flavor>, that is where createOtaServerData puts the flavor's JSON

  if [[ -f "$imagesDir/kernel-info.json" ]]; then
    printGreen "Kernel images already exist in $imagesDir, not building."
    return
  fi

  downloadAndroidDependencies
  downloadAvBroot
  downloadAndVerifyFromChenxiaolong 'afsr' "$AFSR_VERSION"

  rm -rf "$workDir/original" "$workDir/repack"
  mkdir -p "$workDir"
  local partition extractArgs=()
  for partition in $(kernelPartitions); do extractArgs+=("--partition" "$partition"); done
  .tmp/avbroot ota extract --input ".tmp/$OTA_TARGET.zip" --directory "$workDir/original" "${extractArgs[@]}"

  findStockKernelIdentity "$workDir"
  DEVICE_ID="$DEVICE_ID" OTA_VERSION="$OTA_VERSION" KERNEL_FLAVOR_WORK_DIR="$workDir" KERNEL_FLAVOR_OUT_DIR="$workDir/out" \
    STOCK_BUILD="$STOCK_BUILD" STOCK_KERNEL_RELEASE="$STOCK_KERNEL_RELEASE" STOCK_KERNEL_VERSION="$STOCK_KERNEL_VERSION" \
    kernel-flavor/build-kernel.sh

  # Boot the kernel in QEMU and talk to KernelSU and SUSFS, before it is offered to a device with locked bootloader
  if [[ "${KERNEL_FLAVOR_SKIP_SMOKE_TEST:-}" != 'true' ]]; then
    kernel-flavor/smoke-test.sh "$workDir/out"
  fi

  PATH="$PWD/.tmp:$PATH" python3 kernel-flavor/repack-images.py --original "$workDir/original" --dist "$workDir/out/dist" \
    --work "$workDir/repack" --output "$imagesDir"
  cp "$workDir/out/kernel.config" "$workDir/out/ksu_susfs" "$imagesDir/"
  # Written last: its existence marks the images as complete
  cp "$workDir/out/kernel-info.json" "$imagesDir/"

  printGreen "Created kernel images for $DEVICE_ID $OTA_VERSION in $imagesDir"
}

# Creates an OTA (signed with our keys) that equals the upstream OTA, except for the kernel and its modules
function webviewSeedDir() {
  echo ".tmp/webview-seed/${DEVICE_ID}-${OTA_VERSION}"
}

# Seeds GrapheneOS' Vanadium WebView a second time into the product image, under the package name the WebView
# has in the stock OS, see kernel-flavor/webview/seed-webview.py. Signed with the OTA key: the image is signed
# with these keys anyway, and whoever updates this WebView later has to hold the same key.
# Needs the Android SDK (build tools and a platform) for aapt2, zipalign and apksigner.
function createWebviewSeed() {
  local seedDir buildTools androidJar sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
  seedDir="$(webviewSeedDir)"
  buildTools=$(find "$sdk/build-tools" -mindepth 1 -maxdepth 1 -type d 2> /dev/null | sort -V | tail -n1)
  androidJar=$(find "$sdk/platforms" -mindepth 2 -maxdepth 2 -name android.jar 2> /dev/null | sort -V | tail -n1)
  if [[ ! -x "$buildTools/apksigner" || ! -f "$androidJar" ]]; then
    printRed "Seeding the WebView needs the build tools and a platform of the Android SDK, set ANDROID_HOME"
    exit 1
  fi

  downloadAndVerifyFromChenxiaolong 'afsr' "$AFSR_VERSION"
  rm -rf "$seedDir" .tmp/webview-seed-work
  mkdir -p "$seedDir" .tmp/webview-seed-work
  .tmp/avbroot ota extract --input ".tmp/$OTA_TARGET.zip" --directory .tmp/webview-seed-work --partition product

  # apksigner wants the key unencrypted. It only ever exists in this file, which is removed right after.
  local key=.tmp/webview-seed-work/key.pk8 passArgs=()
  if [ -v PASSPHRASE_OTA ]; then passArgs=("-passin" "env:PASSPHRASE_OTA"); fi
  (umask 077 && openssl pkcs8 -topk8 -nocrypt -outform DER -in "$KEY_OTA" "${passArgs[@]}" -out "$key")
  local result=0
  PATH="$PWD/.tmp:$PATH" python3 kernel-flavor/webview/seed-webview.py --product .tmp/webview-seed-work/product.img \
    --output "$seedDir" --work .tmp/webview-seed-work/seed --key "$key" --cert "$CERT_OTA" \
    --build-tools "$buildTools" --android-jar "$androidJar" || result=$?
  rm -rf .tmp/webview-seed-work
  if [[ $result -ne 0 ]]; then
    printRed "Seeding the WebView failed"
    exit 1
  fi
  (cd kernel-flavor/webview/module && zip -q -r -X - .) > "$seedDir/webview-swap-module.zip"
}

function replaceKernelInOta() {
  local outputFile="$1" imagesDir partition
  imagesDir="$(kernelImagesDir)"

  if [[ ! -f "$imagesDir/kernel-info.json" ]]; then
    printRed "No kernel images found in $imagesDir. Run createKernelImages first."
    exit 1
  fi

  local args=()
  args+=("--input" ".tmp/$OTA_TARGET.zip")
  args+=("--output" "$outputFile")
  args+=("--key-avb" "$KEY_AVB")
  args+=("--key-ota" "$KEY_OTA")
  args+=("--cert-ota" "$CERT_OTA")
  # Root lives in the kernel, there is nothing avbroot has to patch into the boot image
  args+=("--rootless")
  for partition in $(kernelPartitions); do
    args+=("--replace" "$partition" "$imagesDir/$partition.img")
  done

  local extractArgs=("--key" "$KEY_AVB" "--output" ".tmp/kernel-flavor-avb_pkmd.bin")
  if [ -v PASSPHRASE_AVB ]; then
    args+=("--pass-avb-env-var" "PASSPHRASE_AVB")
    extractArgs+=("--pass-env-var" "PASSPHRASE_AVB")
  fi
  if [ -v PASSPHRASE_OTA ]; then
    args+=("--pass-ota-env-var" "PASSPHRASE_OTA")
  fi

  .tmp/avbroot ota verify --input ".tmp/$OTA_TARGET.zip"
  # Only after the OTA is verified: this takes an APK out of it and signs it
  if [[ "${WEBVIEW_SEED:-true}" == 'true' ]]; then
    createWebviewSeed
    args+=("--replace" "product" "$(webviewSeedDir)/product.img")
  fi
  .tmp/avbroot ota patch "${args[@]}"
  .tmp/avbroot key extract-avb "${extractArgs[@]}"
  printGreen "Replaced kernel in ${outputFile}: $(jq -c . "$imagesDir/kernel-info.json")"
}

function base642key() {
  set +x # Don't expose secrets to log
  if [ -n "$KEY_AVB_BASE64" ]; then
    echo "$KEY_AVB_BASE64" | base64 -d >.tmp/$KEY_AVB
    KEY_AVB=.tmp/$KEY_AVB
  fi

  if [ -n "$KEY_OTA_BASE64" ]; then
    echo "$KEY_OTA_BASE64" | base64 -d >.tmp/$KEY_OTA
    KEY_OTA=.tmp/$KEY_OTA
  fi

  if [ -n "$CERT_OTA_BASE64" ]; then
    echo "$CERT_OTA_BASE64" | base64 -d >.tmp/$CERT_OTA
    CERT_OTA=.tmp/$CERT_OTA
  fi

  if [[ -n "${DEBUG}" ]]; then set -x; fi
}

function releaseOta() {

  createReleaseIfNecessary
  
  for flavor in "${!POTENTIAL_ASSETS[@]}"; do
    local assetName="${POTENTIAL_ASSETS[$flavor]}"
    uploadFile ".tmp/$assetName" "$assetName" "application/zip"
    if [[ "$flavor" == "$KERNEL_FLAVOR" ]]; then
      # Exact sources of the kernel inside this OTA
      uploadFile "$(kernelImagesDir)/kernel-info.json" "${assetName%.zip}.kernel-info.json" "application/json"
      # The tool to configure the SUSFS of this kernel on the device, see kernel-flavor/README.md
      uploadFile "$(kernelImagesDir)/ksu_susfs" "${assetName%.zip}.ksu_susfs" "application/octet-stream"
      if [[ -f "$(webviewSeedDir)/webview-seed.apk" ]]; then
        # The seeded WebView as it is inside this OTA, and the module to put another one in its place
        uploadFile "$(webviewSeedDir)/webview-seed.apk" "${assetName%.zip}.webview-seed.apk" "application/vnd.android.package-archive"
        uploadFile "$(webviewSeedDir)/webview-swap-module.zip" "${assetName%.zip}.webview-swap-module.zip" "application/zip"
      fi
    fi
  done
}

function createReleaseIfNecessary() {
  checkMandatoryVariable 'GITHUB_REPO' 'GITHUB_TOKEN'

  local response changelog src_repo current_commit 

  if [[ -z "$RELEASE_ID" ]]; then
    src_repo=$(extractGithubRepo "$(git config --get remote.origin.url)")

    # Security-preview releases end in suffix 01,but anchor links on release page always end in 00
    # e.g. 25092501 -> 25092500
    OTA_VERSION_ANCHOR="${OTA_VERSION/%01/00}"
    if [[ "${GITHUB_REPO}" == "${src_repo}" ]]; then
      changelog=$(curl -sL -X POST -H "Authorization: token $GITHUB_TOKEN" \
        -d "{
                \"tag_name\": \"$OTA_VERSION\",
                \"target_commitish\": \"main\"
              }" \
        "https://api.github.com/repos/$GITHUB_REPO/releases/generate-notes" | jq -r '.body // empty')
      # Replace \n by \\n to keep them as chars
      changelog="Update to [GrapheneOS ${OTA_VERSION}](https://grapheneos.org/releases#${OTA_VERSION_ANCHOR}).\n\n$(echo "${changelog}" | sed ':a;N;$!ba;s/\n/\\n/g')"
    else 
      # When pushing to different repo's GH pages, generating notes does not make too much sense. Refer to the used repo's "version" instead. 
      current_commit=$(git rev-parse --short HEAD)
      changelog="Update to [GrapheneOS ${OTA_VERSION}](https://grapheneos.org/releases#${OTA_VERSION_ANCHOR}).\n\nRelease created using ${src_repo}@${current_commit}. See [Changelog](https://github.com/${src_repo}/blob/${current_commit}/README.md#notable-changelog)."
    fi
    
    response=$(curl -sL -X POST -H "Authorization: token $GITHUB_TOKEN" \
      -d "{
              \"tag_name\": \"$OTA_VERSION\",
              \"target_commitish\": \"main\",
              \"name\": \"$OTA_VERSION\",
              \"body\": \"${changelog}\"
            }" \
      "https://api.github.com/repos/$GITHUB_REPO/releases")
    RELEASE_ID=$(echo "${response}" | jq -r '.id // empty')
    if [[ -n "${RELEASE_ID}" ]]; then
      printGreen "Release created successfully with ID: ${RELEASE_ID}"
    elif echo "${response}" | jq -e '.status == "422"' > /dev/null; then
      # In case release has been created in the meantime (e.g. matrix job for multiple devices concurrently).
      # When the jobs collide in the same second, GitHub answers 422 ("already_exists" or "Published releases must
      # have a valid tag") before the other job's release is visible via the API, so retry the lookup for a while.
      local attempt
      for attempt in 1 2 3 4 5 6 7 8; do
        RELEASE_ID=$(curl -sL \
          -H "Authorization: token $GITHUB_TOKEN" \
          -H "Accept: application/vnd.github.v3+json" \
              "https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${OTA_VERSION}" | \
              jq -r '.id // empty' || true)
        [[ -n "${RELEASE_ID}" ]] && break
        print "Release ${OTA_VERSION} not visible yet (attempt ${attempt}), retrying..."
        sleep 5
      done
      if [[ -n "${RELEASE_ID}" ]]; then
        printGreen "Cannot create release but found existing release for ${OTA_VERSION}. ID=$RELEASE_ID"
      else
        printRed "Cannot create release for ${OTA_VERSION} because it seems to exist but still cannot find ID."
        exit 1
      fi
    else
      errors=$(echo "${response}" | jq -r '.errors')
      printRed "Failed to create release for ${OTA_VERSION}. Errors: ${errors}"
      exit 1
    fi
  fi
}

function uploadFile() {
  local sourceFileName="$1"
  local targetFileName="$2"
  local contentType="$3"

  # Note that --data-binary might lead to out of memory
  curl --fail -X POST -H "Authorization: token $GITHUB_TOKEN" \
    -H "Content-Type: $contentType" \
    --upload-file "$sourceFileName" \
    "https://uploads.github.com/repos/$GITHUB_REPO/releases/$RELEASE_ID/assets?name=$targetFileName"
}

function createOtaServerData() {
  downloadCusotaTool

  for flavor in "${!POTENTIAL_ASSETS[@]}"; do
    local POTENTIAL_ASSET_NAME="${POTENTIAL_ASSETS[$flavor]}"
    local targetFile=".tmp/${POTENTIAL_ASSET_NAME}"
    
    local args=()
  
    args+=("--input" "${targetFile}")
    args+=("--output" "${targetFile}.csig")
    args+=("--key" "$KEY_OTA")
    args+=("--cert" "$CERT_OTA")
  
    # If env vars not set, passphrases will be queried interactively
    if [ -v PASSPHRASE_OTA ]; then
      args+=("--passphrase-env-var" "PASSPHRASE_OTA")
    fi
  
    .tmp/custota-tool gen-csig "${args[@]}"
  
    mkdir -p ".tmp/${flavor}"
    
    local args=()
    args+=("--file" ".tmp/${flavor}/${DEVICE_ID}.json")
    # e.g. https://github.com/schnatterer/rooted-graphene/releases/download/2023121200-v26.4-e54c67f/oriole-ota_update-2023121200.zip
    # Instead of constructing the location we could also parse it from the upload response
    args+=("--location" "https://github.com/$GITHUB_REPO/releases/download/$OTA_VERSION/$POTENTIAL_ASSET_NAME")
  
    .tmp/custota-tool gen-update-info "${args[@]}"
  done
}

function downloadCusotaTool() {
  downloadAndVerifyFromChenxiaolong 'Custota' "$CUSTOTA_VERSION" 'custota-tool'
}

function uploadOtaServerData() {

  # Update OTA server (github pages)
  local current_branch current_commit base_dir src_repo
  current_commit=$(git rev-parse --short HEAD)
  folderPrefix=''
  
  if [[ "${UPLOAD_TEST_OTA}" == 'true' ]]; then
    folderPrefix='test/'
  fi

  (
    base_dir="$(pwd)"
    src_repo=$(extractGithubRepo "$(git config --get remote.origin.url)")
    if [[ -n "${PAGES_REPO_FOLDER}" ]]; then
      cd "${PAGES_REPO_FOLDER}"
    fi
    
    current_branch=$(git rev-parse --abbrev-ref HEAD)
    git checkout gh-pages
    
    for flavor in "${!POTENTIAL_ASSETS[@]}"; do
      local POTENTIAL_ASSET_NAME="${POTENTIAL_ASSETS[$flavor]}"
      local targetFile="${folderPrefix}${flavor}/${DEVICE_ID}.json"
  
      uploadFile "${base_dir}/.tmp/${POTENTIAL_ASSET_NAME}.csig" "$POTENTIAL_ASSET_NAME.csig" "application/octet-stream"
      
      mkdir -p "${folderPrefix}${flavor}"
      if [[ -z "${folderPrefix}" ]] && [[ "$SKIP_OTA_SERVER_UPLOAD" != 'true' ]]; then
        addFlavorToOtaServerPage "${flavor}"
      fi
      # update only, if current $DEVICE_ID.json does not contain $OTA_VERSION
      # We don't want to trigger users to upgrade on new commits from this repo or new magisk versions
      # They can manually upgrade by downloading the OTAs from the releases and "adb sideload" them
      # Exception: if the asset the JSON currently points to is gone from the release (e.g. release deleted and
      # recreated, assets renamed), Custota fails with FileNotFoundException, so re-point it to the asset just uploaded.
      if [[ "$SKIP_OTA_SERVER_UPLOAD" == 'true' ]]; then
        printGreen "Skipping update of OTA server, because SKIP_OTA_SERVER_UPLOAD is true."
      elif [[ ! -f "${targetFile}" ]] || ! grep -q "$OTA_VERSION" "${targetFile}" || [[ "$FORCE_OTA_SERVER_UPLOAD" == 'true' ]]; then
        cp "${base_dir}/.tmp/${flavor}/$DEVICE_ID.json" "${targetFile}"
        git add "${targetFile}"
      elif otaServerAssetMissing "${targetFile}"; then
        printGreen "Updating OTA server, because the asset referenced in ${folderPrefix}${flavor}/${DEVICE_ID}.json no longer exists on release ${OTA_VERSION}."
        cp "${base_dir}/.tmp/${flavor}/$DEVICE_ID.json" "${targetFile}"
        git add "${targetFile}"
      else
        printGreen "Skipping update of OTA server, because ${OTA_VERSION} already in ${folderPrefix}${flavor}/${DEVICE_ID}.json and FORCE_OTA_SERVER_UPLOAD is false."
      fi
    done
    
    if ! git diff-index --quiet HEAD; then
      # Commit and push only when there are changes
      git config user.name "GitHub Actions" && git config user.email "actions@github.com"
      git commit \
          --message "Update device ${DEVICE_ID} basing on ${src_repo}@${current_commit}" \
    
      gitPushWithRetries
    fi
  
    # Switch back to the original branch
    git checkout "$current_branch"
  )
}

# Makes a flavor that is published for the first time show up on the OTA server's web page:
# https://<user>.github.io/<repo>/ lists it and https://<user>.github.io/<repo>/<flavor> shows its Custota URL.
# Has to be called in the root of the gh-pages branch. No-op for flavors that are on the page already.
function addFlavorToOtaServerPage() {
  local flavor="$1" owner pagesUrl
  # e.g. mrbathwater/ota -> https://mrbathwater.github.io/ota
  owner="${GITHUB_REPO%%/*}"
  pagesUrl="https://${owner,,}.github.io/${GITHUB_REPO#*/}"

  if [[ ! -f "${flavor}/README.md" ]]; then
    printf '# %s\n\nCustota OTA URL: `%s/%s`\n' "${flavor}" "${pagesUrl}" "${flavor}" > "${flavor}/README.md"
    git add "${flavor}/README.md"
  fi
  if [[ -f README.md ]] && ! grep -qF "* [${flavor}](${flavor})" README.md; then
    # Make sure the list entry starts on its own line, even if the file does not end with a newline
    [[ -z "$(tail -c1 README.md)" ]] || echo >> README.md
    echo "* [${flavor}](${flavor})" >> README.md
    git add README.md
  fi
}

# Returns 0 (true) if the OTA referenced by the given device JSON is not (or no longer) an asset of the current release
function otaServerAssetMissing() {
  local jsonFile="$1"
  local referencedAsset releaseAssets

  referencedAsset=$(jq -r '.full.location_ota // empty' "${jsonFile}" 2>/dev/null | sed 's|.*/||')
  if [[ -z "${referencedAsset}" ]]; then
    # Unparseable JSON or no location: treat as missing so it gets rewritten
    return 0
  fi

  if [[ -z "${RELEASE_ID}" ]] || [[ -z "${GITHUB_REPO}" ]]; then
    # Without a release to check against, keep the existing behaviour (no rewrite)
    return 1
  fi

  local params=("-H" "Accept: application/vnd.github.v3+json")
  if [[ -n "${GITHUB_TOKEN}" ]]; then
    params+=("-H" "Authorization: token ${GITHUB_TOKEN}")
  fi
  if ! releaseAssets=$(curl --fail -sL "${params[@]}" \
      "https://api.github.com/repos/${GITHUB_REPO}/releases/${RELEASE_ID}/assets?per_page=100" | jq -r '.[].name'); then
    printRed "Could not list assets of release ${RELEASE_ID}; leaving ${jsonFile} untouched."
    return 1
  fi

  ! grep -qxF "${referencedAsset}" <<< "${releaseAssets}"
}

extractGithubRepo() {
  # Works for both HTTPS and SSH, e.g.
  # https://github.com/schnatterer/rooted-graphene
  # git@github.com:schnatterer/rooted-graphene.git

  local remote_url="$1"
  local repo

  # Remove the protocol and .git suffix
  remote_url=$(echo "$remote_url" | sed -e 's/.*:\/\/\|.*@//' -e 's/\.git$//')

  # Extract the owner/repo part
  repo=$(echo "$remote_url" | sed -e 's/.*[:\/]\([^\/]*\/[^\/]*\)$/\1/')

  echo "$repo"
}

function gitPushWithRetries() {
  local count=0

  while [ $count -lt $GIT_PUSH_RETRIES ]; do
    git pull --rebase
    if git push origin gh-pages; then
      break
    else
      count=$((count + 1))
      printGreen "Retry $count/$GIT_PUSH_RETRIES failed. Retrying..."
      sleep 2
    fi
  done
  
  if [ $count -eq $GIT_PUSH_RETRIES ]; then
    printRed "Failed to push to gh-pages after $GIT_PUSH_RETRIES attempts."
    exit 1
  fi
}

function print() {
  echo -e "$(date '+%Y-%m-%d %H:%M:%S'): $*"
}

function printGreen() {
  if [[ -z "${NO_COLOR}" ]]; then
    echo -e "\e[32m$(date '+%Y-%m-%d %H:%M:%S'): $*\e[0m"
  else
      print "$@"
  fi
}

function printRed() {
  if [[ -z "${NO_COLOR}" ]]; then
   echo -e "\e[31m$(date '+%Y-%m-%d %H:%M:%S'): $*\e[0m"
  else
      print "$@"
  fi
}
