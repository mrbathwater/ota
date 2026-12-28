#!/usr/bin/env bash
# Builds the HMA-OSS module (with its manager app inside) from an upstream release tag plus the patches in hma/patches.
# See hma/README.md

set -o nounset -o pipefail -o errexit

HMA_REPO=${HMA_REPO:-'https://github.com/frknkrc44/HMA-OSS.git'}
# An upstream release tag such as oss-179, or "latest" for the newest one
HMA_TAG=${HMA_TAG:-'latest'}
# Applied in order on top of the tag
HMA_PATCHES_DIR=${HMA_PATCHES_DIR:-"$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/patches"}
# Where the module looks for updates of itself
HMA_UPDATE_JSON_URL=${HMA_UPDATE_JSON_URL:-'https://github.com/mrbathwater/ota/releases/download/hma-oss-update/update.json'}
# Where update.json sends the root manager for the zip and the changelog. %TAG% is the release tag, %ZIP% the file.
HMA_ZIP_URL_TEMPLATE=${HMA_ZIP_URL_TEMPLATE:-'https://github.com/mrbathwater/ota/releases/download/%TAG%/%ZIP%'}
HMA_CHANGELOG_URL=${HMA_CHANGELOG_URL:-'https://raw.githubusercontent.com/mrbathwater/ota/main/hma/CHANGELOG.md'}

# The key the manager app is signed with. The module only talks to a manager app signed with the key it was built
# with, and Android only updates an app in place when the key stays the same, so every build has to use this key.
# Without it the build makes up a key and throws it away: good for checking that the patches compile, nothing else.
HMA_KEYSTORE_BASE64=${HMA_KEYSTORE_BASE64:-''}
HMA_KEYSTORE_PASSWORD=${HMA_KEYSTORE_PASSWORD:-''}
HMA_KEY_ALIAS=${HMA_KEY_ALIAS:-'hma'}
# SHA-256 of the certificate of that key. A build signed with anything else fails.
HMA_EXPECTED_CERT_SHA256=${HMA_EXPECTED_CERT_SHA256:-'f792ebeaf21ca3db4d625be00198d1dc4b34c82b57e90e08ee87550748e6d63d'}

HMA_WORK_DIR=${HMA_WORK_DIR:-"$PWD/.tmp/hma"}
HMA_OUT_DIR=${HMA_OUT_DIR:-"$HMA_WORK_DIR/out"}

function print() {
  echo -e "\033[1m$*\033[0m" >&2
}

function fail() {
  echo -e "\033[1;31mERROR: $*\033[0m" >&2
  exit 1
}

function checkPrerequisites() {
  [[ -n "${ANDROID_HOME:-}" && -d "$ANDROID_HOME" ]] || fail "Building HMA-OSS needs an Android SDK, set ANDROID_HOME"
  local tool
  for tool in git java keytool unzip zip sha256sum base64; do
    command -v "$tool" > /dev/null || fail "Building HMA-OSS needs $tool"
  done
  APKSIGNER=$(find "$ANDROID_HOME/build-tools" -name apksigner | sort -V | tail -n 1)
  [[ -x "$APKSIGNER" ]] || fail "No apksigner in the build tools of $ANDROID_HOME"
}

# Prints "<tag> <commit>" of the release to build
function resolveTag() {
  local tag=$HMA_TAG commit
  if [[ "$tag" == 'latest' ]]; then
    tag=$(git ls-remote --tags --refs "$HMA_REPO" 'oss-*' | sed 's#.*refs/tags/##' | grep -E '^oss-[0-9]+$' | sort -t- -k2 -n | tail -n 1)
    [[ -n "$tag" ]] || fail "Found no oss-<number> tag in $HMA_REPO"
  fi
  [[ "$tag" =~ ^oss-[0-9]+$ ]] || fail "HMA_TAG has to be oss-<number> or latest, got '$tag'"
  commit=$(git ls-remote --tags --refs "$HMA_REPO" "$tag" | cut -f1)
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || fail "Tag $tag not found in $HMA_REPO"
  echo "$tag $commit"
}

# An ID of the set of patches
function patchId() {
  local patches=("$HMA_PATCHES_DIR"/*.patch)
  [[ -f "${patches[0]}" ]] || fail "No patches in $HMA_PATCHES_DIR. Without patches upstream's own release is the one to use"
  echo "p$(cat "${patches[@]}" | sha256sum | cut -c1-7)"
}

# How often the patches have changed, counted in the history of this repository. It goes into the version code,
# so that a build with changed patches is an update of the build before it, also without a new upstream release.
function patchRevision() {
  local repo revision
  if [[ -n "${HMA_PATCH_REVISION:-}" ]]; then
    echo "$HMA_PATCH_REVISION"
    return 0
  fi
  repo=$(dirname "$HMA_PATCHES_DIR")
  [[ "$(git -C "$repo" rev-parse --is-shallow-repository 2> /dev/null)" == 'false' ]] ||
    fail "The patch revision needs the whole history of this repository (a full clone, fetch-depth 0)"
  revision=$(git -C "$repo" rev-list --count HEAD -- "$HMA_PATCHES_DIR")
  # Patches that are not committed yet count as the next revision
  [[ -z "$(git -C "$repo" status --porcelain -- "$HMA_PATCHES_DIR")" ]] || revision=$((revision + 1))
  [[ "$revision" -ge 1 && "$revision" -le 99 ]] || fail "Patch revision $revision is out of range (1 to 99)"
  echo "$revision"
}

# Name of the release a build of tag $1 is published as
function releaseTag() {
  local id
  id=$(patchId)
  echo "hma-$1-$id"
}

function checkoutSource() {
  local src="$HMA_WORK_DIR/src"
  read -r TAG COMMIT <<< "$(resolveTag)"
  rm -rf "$src"
  mkdir -p "$HMA_WORK_DIR"
  # The whole history is needed: the version code is the number of commits
  git clone --quiet "$HMA_REPO" "$src"
  git -C "$src" -c advice.detachedHead=false checkout --quiet "$COMMIT"
  git -C "$src" submodule update --quiet --init --recursive
  [[ "$(git -C "$src" rev-parse HEAD)" == "$COMMIT" ]] || fail "Checked out something else than $COMMIT"
  # Upstream counts the commits of origin/master for the version. Counting those of the tag instead
  # gives the same build the same version, no matter how far upstream has moved on since.
  git -C "$src" update-ref refs/remotes/origin/master "$COMMIT"
  print "Checked out HMA-OSS $TAG ($COMMIT)"
}

function applyPatches() {
  local src="$HMA_WORK_DIR/src" patch
  APPLIED_PATCHES=()
  for patch in "$HMA_PATCHES_DIR"/*.patch; do
    [[ -f "$patch" ]] || continue
    git -C "$src" apply --whitespace=nowarn "$patch" || fail "Patch $(basename "$patch") does not apply to $TAG"
    APPLIED_PATCHES+=("$(basename "$patch")")
    print "Applied $(basename "$patch")"
  done
}

function writeBuildProperties() {
  local props="$HMA_WORK_DIR/src/local.properties" id revision
  # Not inside the here-document: a failure in there would not stop the script
  id=$(patchId)
  revision=$(patchRevision)
  # officialBuild only decides the name of the version: oss-<number> rather than a commit ID.
  # The suffix marks the build as patched, in the app and in the module.
  cat > "$props" << EOF
officialBuild=true
versionSuffix=-$id
versionCodeRevision=$revision
updateJsonUrl=$HMA_UPDATE_JSON_URL
EOF
  # Outside of the checkout, so that it can not end up in anything that is built or uploaded
  local password=$HMA_KEYSTORE_PASSWORD
  KEYSTORE="$HMA_WORK_DIR/signing.jks"
  rm -f "$KEYSTORE"
  if [[ -n "$HMA_KEYSTORE_BASE64" ]]; then
    [[ -n "$password" ]] || fail "HMA_KEYSTORE_BASE64 is set but HMA_KEYSTORE_PASSWORD is not"
    (umask 077 && base64 --decode <<< "$HMA_KEYSTORE_BASE64" > "$KEYSTORE") || fail "HMA_KEYSTORE_BASE64 is not valid base64"
    SIGNED_WITH='fleet key'
  else
    # A key that exists for this one build only. A fresh machine has no debug key either, and the build needs one.
    password=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')
    (umask 077 && keytool -genkeypair -keystore "$KEYSTORE" -storetype JKS -alias "$HMA_KEY_ALIAS" -keyalg RSA -keysize 2048 \
      -validity 1 -storepass "$password" -keypass "$password" -dname 'CN=throwaway' > /dev/null 2>&1) ||
      fail "Could not create a throwaway key"
    SIGNED_WITH='throwaway key'
  fi
  (umask 077 && cat >> "$props" << EOF
fileDir=$KEYSTORE
storePassword=$password
keyAlias=$HMA_KEY_ALIAS
keyPassword=$password
EOF
  )
}

function buildModule() {
  local src="$HMA_WORK_DIR/src" status=0
  (cd "$src" && ./gradlew --no-daemon :zygote:assembleRelease > "$HMA_WORK_DIR/gradle.log" 2>&1) || status=$?
  rm -f "$HMA_WORK_DIR/signing.jks"
  sed -i '/^storePassword=/d; /^keyPassword=/d; /^fileDir=/d' "$src/local.properties"
  [[ $status -eq 0 ]] || { tail -n 80 "$HMA_WORK_DIR/gradle.log" >&2; fail "Building HMA-OSS failed"; }
}

function verifyAndPublish() {
  local src="$HMA_WORK_DIR/src" zips zip check="$HMA_WORK_DIR/check" id number
  id=$(patchId)
  number=${TAG#oss-}
  zips=("$src"/zygote/build/outputs/magisk/release/*.zip)
  [[ ${#zips[@]} -eq 1 && -s "${zips[0]}" ]] || fail "Expected one release zip, found: ${zips[*]}"
  zip=${zips[0]}

  rm -rf "$check"
  mkdir -p "$check"
  unzip -q "$zip" -d "$check"
  local file
  for file in module.prop customize.sh manager.apk action.sh; do
    [[ -s "$check/$file" ]] || fail "The module zip has no $file"
  done
  grep -q "^id=hma_oss_zygisk$" "$check/module.prop" || fail "Unexpected module id in module.prop"
  grep -q "^version=oss-$number-$id$" "$check/module.prop" || fail "module.prop does not name version oss-$number-$id"
  grep -qF "updateJson=$HMA_UPDATE_JSON_URL" "$check/module.prop" || fail "module.prop does not point to $HMA_UPDATE_JSON_URL for updates"
  # The hook of patch 1 has to be in the code that is loaded into the system server
  grep -qa 'validateApkInstallLocked' "$check/classes.dex" || fail "The module's code has no installer session hook"

  # The manager app has to be signed with the expected key, and the module has to trust exactly that key
  local cert
  cert=$("$APKSIGNER" verify --print-certs "$check/manager.apk" 2> /dev/null | sed -n 's/.*certificate SHA-256 digest: //p' | sort -u)
  [[ "$cert" =~ ^[0-9a-f]{64}$ ]] || fail "Could not read the signing certificate of manager.apk"
  if [[ "$SIGNED_WITH" == 'fleet key' ]]; then
    [[ "$cert" == "$HMA_EXPECTED_CERT_SHA256" ]] ||
      fail "manager.apk is signed with $cert, expected $HMA_EXPECTED_CERT_SHA256. Wrong keystore in HMA_KEYSTORE_BASE64?"
  fi

  rm -rf "$HMA_OUT_DIR"
  mkdir -p "$HMA_OUT_DIR"
  local name versionCode
  name="HMA-OSS-ZYGISK-oss-$number-$id.zip"
  [[ "$SIGNED_WITH" == 'fleet key' ]] || name="HMA-OSS-ZYGISK-oss-$number-$id-THROWAWAY-KEY-do-not-install.zip"
  cp "$zip" "$HMA_OUT_DIR/$name"
  (cd "$HMA_OUT_DIR" && sha256sum "$name" > "$name.sha256")
  versionCode=$(grep '^versionCode=' "$check/module.prop" | cut -d= -f2-)

  local release zipUrl
  release=$(releaseTag "$TAG")
  zipUrl=${HMA_ZIP_URL_TEMPLATE//%TAG%/$release}
  zipUrl=${zipUrl//%ZIP%/$name}
  cat > "$HMA_OUT_DIR/update.json" << EOF
{
  "version": "oss-$number-$id",
  "versionCode": $versionCode,
  "zipUrl": "$zipUrl",
  "changelog": "$HMA_CHANGELOG_URL"
}
EOF
  cat > "$HMA_OUT_DIR/hma-info.json" << EOF
{
  "repo": "$HMA_REPO",
  "tag": "$TAG",
  "commit": "$COMMIT",
  "module_version": "oss-$number-$id",
  "module_version_code": "$versionCode",
  "patches": "${APPLIED_PATCHES[*]}",
  "signed_with": "$SIGNED_WITH",
  "manager_cert_sha256": "$cert",
  "release": "$release",
  "zip": "$name",
  "zip_sha256": "$(sha256sum "$HMA_OUT_DIR/$name" | cut -d' ' -f1)"
}
EOF
  print "Built $name"
  cat "$HMA_OUT_DIR/hma-info.json"
}

function main() {
  checkPrerequisites
  checkoutSource
  applyPatches
  writeBuildProperties
  buildModule
  verifyAndPublish
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
