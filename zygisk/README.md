# NeoZygisk build

Builds the [NeoZygisk](https://github.com/JingMatrix/NeoZygisk) module from a pinned upstream commit plus the
patches in `zygisk/patches`, and publishes the zip as a release of this repository.

Why: upstream publishes release zips only for tags. The pinned commit is v2.4 plus 12 commits. Those contain,
among others, "Remove the traces our own unloading leaves behind", "Present a uniform mount view across all isolated
processes" and "Start NeoZygisk on a system that is already running" (which adds `ctl rearm` and `status`).
The GrapheneOS support of v2.4 is part of the history of the pinned commit.

This is not part of the OTA. It is a regular module zip, installed and removed in the KernelSU manager like any other.

## The patches

`patches/0001-grapheneos-17-qpr2-zygote-signatures.patch` adds two signatures to NeoZygisk's table of the zygote's
`nativeForkAndSpecialize` and `nativeSpecializeAppProcess`. GrapheneOS 17 QPR2 has `long[] extraLongArgs` in front
(which upstream knows) and additionally `int cgroupUid` after `uid` (which upstream knows for stock Android only).
Without a matching signature the library is loaded into the zygote but hooks nothing: no module runs in apps.
The signatures were read from `Zygote.java` of GrapheneOS tag `2026121600` and are the same two that a working,
hand-patched v2.4 library of the fleet has on top of a clean v2.4 build, where they are the only difference.

`patches/0002-hide-work-directory-with-susfs.patch` changes the module's `service.sh`. Since the pinned commit the
work directory is `/data/system/neozygisk` (v2.4: `/data/adb/neozygisk`), where an app can `stat` it. On every
boot the script now runs `ksu_susfs add_sus_path` on it when `/data/adb/ksu/bin/ksu_susfs` exists. SUSFS applies
that to app UIDs only, so zygote, system_server and the daemon still see the directory. Without SUSFS the script
behaves as upstream's.

`patches/0003-stop-tracing-init-after-boot.patch` extends the same `service.sh`. NeoZygisk keeps a ptrace on init
for as long as the phone runs, to catch a zygote when init starts it. An app can measure that. The script waits for
`sys.boot_completed` and then sends the monitor `ctl stop`, which detaches it from init. The zygotes keep their hooks.
A zygote that dies afterwards comes back without hooks, so the script watches the PIDs of the zygotes init started
(every 10 seconds; a child a zygote has just forked still has its name and must not count). When none of the hooked
zygotes is left and others are there it sends `ctl start`, kills the bare zygotes once so that init starts them under the tracer again,
waits for the new system_server and stops again. It does that once per boot at most, a second restart is left alone
(reboot then). An empty file `keep_tracing` in the module directory switches all of this off.

The stop is checked (`TracerPid` of init) and asked for again when init is still traced. The monitor stops by
interrupting init and detaching when init reports that stop, and the kernel drops a pending interrupt when init
enters another trap first, which leaves the monitor waiting with init still traced. That happened on tokay on one
of three boots with the first version of this patch.

`ctl rearm` is not used for the repair: it hooks a running system_server late, and Vector v2.2 does not start from
that (its daemon is not reachable under the late name).

The first patch changes `gen_jni_hooks.py` and the `jni_hooks.hpp` generated from it. A patched build carries the ID of
the patch set in the zip name, the release tag and the module version (`patched p...`).

## How it works

* `zygisk/build-neozygisk.sh` clones upstream, checks out `NEOZYGISK_COMMIT`, builds with upstream's own Gradle
  build (`zipRelease`) and checks the result: expected files, module id, commit in the version, per-file checksums,
  and that the library knows the signatures in `NEOZYGISK_REQUIRED_SIGNATURES`.
  The Rust toolchain and cargo-ndk are pinned, upstream CI uses whatever nightly is current.
* `.github/workflows/neozygisk.yaml` runs the script
  * on pull requests that touch `zygisk/` (build only, the zip is attached to the workflow run),
  * on `main` and on manual runs: publishes release `neozygisk-<short commit>[-<patch ID>]`, skipped when that release exists.
* The module keeps upstream's `updateJson`. Once upstream releases something newer than the pinned commit, the
  manager offers that update as usual.

## Updating

Set `NEOZYGISK_COMMIT` to the full ID of a newer upstream commit. Bump `NEOZYGISK_RUST_TOOLCHAIN` when a newer
commit needs it. The build fails when a patch no longer applies; delete the patch once upstream has the signatures.
When GrapheneOS changes the signatures again, update the patch and `NEOZYGISK_REQUIRED_SIGNATURES`.

## Local build

Needs git, a JDK 21, rustup and an Android SDK (`ANDROID_HOME`). The Android Gradle plugin downloads the NDK and
build tools upstream asks for, provided the SDK licenses are accepted.

```shell
ANDROID_HOME=/path/to/sdk zygisk/build-neozygisk.sh
ls .tmp/neozygisk/out
```

## Status

* The build is verified to compile and to produce a complete module zip.
* The unpatched build of `cc0bbba` and upstream's v2.4 release both do not work on tokay with GrapheneOS 2026121601:
  the phone boots, but apps carry `libzygisk.so` without hooks, no Zygisk module runs in apps and the Vector manager
  crashes on start. The missing signatures above explain that.
* The patched build runs on tokay (GrapheneOS 2026121601, KernelSU-Next v3.4.2): Zygisk modules load in apps and
  the Vector manager opens. Not tried on bluejay, panther or tangorpro.
* Hiding the work directory with `ksu_susfs add_sus_path`, run by hand on tokay, removed the last finding a
  detector had about Zygisk there. Run from `service.sh` (second patch) it does the same after a reboot.
* `ctl stop` by hand on tokay removed the detector's init ptrace finding, with modules still working. The automatic
  stop works on tokay too. The first version of the watchdog (`p1195103`) took freshly forked children for new
  zygotes and restarted the zygotes about 10 seconds after boot; the repair itself then went through and left the
  phone hooked and untraced. The fixed version (`p5d5aaf1`) boots tokay once, stops the tracer by itself and stays
  in the background. Its repair of a restarted zygote has only been simulated.
* With `p5d5aaf1` and Vector canary 3120 a detector on tokay has no finding about Zygisk, LSPosed or mounts left;
  what remains are its two warnings about the unlocked boot state.
* `p5d5aaf1` did not check its stop: on a later tokay boot init stayed traced. The version with the check and the
  retry was only simulated so far.
* Going back to an installed copy of the working module: replace `/data/adb/modules/zygisksu` with it, restore owner
  root and the labels `system_file` (`system_lib_file` for `lib` and `lib64`), remove `/data/system/neozygisk`, reboot.
