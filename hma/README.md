# HMA-OSS build

Builds the [HMA-OSS](https://github.com/frknkrc44/HMA-OSS) module from upstream's newest release tag plus the
patches in `hma/patches`, signs its manager app with a key of the fleet and publishes the zip as a release of this
repository.

Why: an app can find out whether a package is installed through `PackageInstaller`, also when HMA-OSS hides that
package from it. Upstream has no hook there (as of `oss-179`). Patch 1 adds one.

This is not part of the OTA. It is a regular module zip, installed in the KernelSU manager like any other, and it
updates itself from there afterwards.

## The patches

`patches/0001-hide-packages-from-installer-sessions.patch` adds `InstallerSessionHook`. A session of mode
`MODE_INHERIT_EXISTING` (adds or replaces splits of an installed app) is checked against the existing package in
`PackageInstallerSession.validateApkInstallLocked()`. The system looks that package up as itself, without the
visibility filter, and fails the session with `INSTALL_FAILED_INVALID_APK` "Missing existing base package" when
there is none. For an installed package the session fails later and differently (or succeeds), so the answer tells
whether the package exists. The hook runs before that method: when HMA-OSS hides the session's target from the app
that owns the session (the same `shouldHide` decision as everywhere else in HMA-OSS, so the same templates and
lists apply), it throws that very exception. Sessions of other modes, sessions of apps HMA-OSS is not enabled for
and sessions for targets that are not hidden from their owner are not touched.

`patches/0002-version-and-update-url-from-local-properties.patch` only changes the build files, so that
`build-hma.sh` can set three things: a suffix for the version name (`oss-179-p<patch ID>`, in the app and in the
module, so that a build from here can not be mistaken for upstream's), a revision in the version code (below) and
the URL the module asks for updates.

## The signing key

The module only accepts a manager app that is signed with the key the module was built with (upstream's
`Magic.magicNumbers`), and Android only updates an app in place when the signing key stays the same. So every
build has to be signed with one and the same key, and that key is not upstream's.

* `HMA_KEYSTORE_BASE64`: repository secret, the keystore (JKS, alias `hma`) as base64 in one line
* `HMA_KEYSTORE_PASSWORD`: repository secret, password of the keystore and of the key

`build-hma.sh` knows the SHA-256 of the key's certificate (`HMA_EXPECTED_CERT_SHA256`) and fails when the manager
app is signed with anything else. Losing the key means a new key, a new expected certificate and the first
installation below once more on every device. It is unrelated to the AVB and OTA keys.

Without the secrets a pull request still builds, with a key that is made up for that one build and thrown away:
that shows that the patches apply and compile. Its zip is named `...-THROWAWAY-KEY-do-not-install.zip` and is never
published. Builds on `main`
fail without the secrets.

## Versions and updates

* Version name: upstream's with the patch ID appended, e.g. `oss-179-peddb134`
* Version code: upstream's times 100 plus the patch revision, which is the number of commits in this repository
  that changed `hma/patches`. A change of the patches alone therefore is an update, too.
* Release: `hma-<upstream tag>-<patch ID>`, with the zip, its checksum and `hma-info.json`
* `update.json` in the release `hma-oss-update` always points to the newest build. The module's `updateJson`
  points there, so the KernelSU manager offers every new build as an update of the module. Installing that update
  also updates the manager app (the module's installer does that), then reboot.

The workflow runs daily and builds when upstream has a new `oss-<number>` tag for which there is no release here
yet. When a patch does not apply to a new upstream release the run fails and the devices stay on the last build
until the patch is adapted.

## First installation on a device that has upstream's HMA-OSS

The configuration is kept by the service in `/data/misc/hide_my_applist_*`, not by the app, so it should survive
this. Export a backup in the app first all the same.

1. Uninstall the HMA-OSS app (it is signed with upstream's key, the one from here can not replace it).
   Leave the module installed.
2. Install the zip from the release in the KernelSU manager. Its installer installs the manager app.
3. Reboot.

## Status

* The build is checked for: the hook being in the module's code, the manager app being signed with the expected
  key, version and update URL in `module.prop`.
* Not tested on a device yet: whether the hook is applied by the system server of GrapheneOS 17 QPR2
  (HMA-OSS logs `@validateApkInstallLocked: session from <app>` at info level when it fires, and
  `Invalid hook removed` when it could not be placed), whether the configuration survives the first installation,
  and whether the KernelSU manager follows the update URL.
* The hook closes what the session reports back. A difference in how long the two cases take is still there.

## Running it locally

```shell
ANDROID_HOME=/path/to/sdk hma/build-hma.sh                  # newest upstream tag, throwaway key
HMA_TAG=oss-179 HMA_KEYSTORE_BASE64=... HMA_KEYSTORE_PASSWORD=... hma/build-hma.sh
```

Needs a full clone of this repository (the patch revision is counted in its history) or `HMA_PATCH_REVISION`.
