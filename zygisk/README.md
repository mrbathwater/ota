# NeoZygisk build

Builds the [NeoZygisk](https://github.com/JingMatrix/NeoZygisk) module from a pinned upstream commit, without any
change to its code, and publishes the zip as a release of this repository.

Why: upstream publishes release zips only for tags. The pinned commit is v2.4 plus 12 commits. Those contain,
among others, "Remove the traces our own unloading leaves behind", "Present a uniform mount view across all isolated
processes" and "Start NeoZygisk on a system that is already running" (which adds `ctl rearm` and `status`).
The GrapheneOS support of v2.4 is part of the history of the pinned commit.

This is not part of the OTA. It is a regular module zip, installed and removed in the KernelSU manager like any other.

## How it works

* `zygisk/build-neozygisk.sh` clones upstream, checks out `NEOZYGISK_COMMIT`, builds with upstream's own Gradle
  build (`zipRelease`) and checks the result: expected files, module id, commit in the version, per-file checksums.
  The Rust toolchain and cargo-ndk are pinned, upstream CI uses whatever nightly is current.
* `.github/workflows/neozygisk.yaml` runs the script
  * on pull requests that touch `zygisk/` (build only, the zip is attached to the workflow run),
  * on `main` and on manual runs: publishes release `neozygisk-<short commit>`, skipped when that release exists.
* The module keeps upstream's `updateJson`. Once upstream releases something newer than the pinned commit, the
  manager offers that update as usual.

## Updating

Set `NEOZYGISK_COMMIT` to the full ID of a newer upstream commit. Bump `NEOZYGISK_RUST_TOOLCHAIN` when a newer
commit needs it.

## Local build

Needs git, a JDK 21, rustup and an Android SDK (`ANDROID_HOME`). The Android Gradle plugin downloads the NDK and
build tools upstream asks for, provided the SDK licenses are accepted.

```shell
ANDROID_HOME=/path/to/sdk zygisk/build-neozygisk.sh
ls .tmp/neozygisk/out
```

## Status

* The build is verified to compile and to produce a complete module zip.
* Nothing built here has run on a device yet. On the first install, keep the previous module zip at hand:
  a Zygisk implementation that does not work on a device can keep it from booting to the lock screen, and is then
  removed through KernelSU's safe mode (volume down during boot) or `adb`.
