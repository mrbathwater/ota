# wksus: status, lessons, next steps

Written 2026-12-23 as a handover. Read this before changing the flavor.

## Status

- Works on a real Pixel 6a (bluejay), GrapheneOS 2026121601, installed through Custota from
  `https://mrbathwater.github.io/ota/wksus`.
- Manager shows `Working, BUILT-IN (GKI2), v3.1.2 (33208)`, SuSFS `v2.0.0`, SELinux enforcing,
  kernel `6.1.194-android14-11-g514632557abd` (same string as stock).
- NeoZygisk 2.4, Vector 2.2 (LSPosed) with 8 Xposed modules, the SUSFS module and root grants all work.
- dmesg from the device: no CFI failure, BUG, Oops, module signature or symbol errors.
- First CI release run was green: kernel job 31 min, release job 7 min.

## What to install on the device

- Manager: `Wild_KSU_v3.1.2_33208-release.apk` from the Wild_KSU v3.1.2 release
  (sha256 `c3709257dea869eb7ce5464037c93bd49619cb9aca5246b1a32b4441dc451dde`). Its signing certificate hash
  `52d52d8c...c2e4` is the one in `kernel/manager_hash.h`, no other manager is accepted by this kernel.
- SUSFS module: sidex15 `ksu_module_susfs_1.5.2+.zip`, R28. Since R27 it has a universal `ksu_susfs` binary
  that adapts to the kernel's SUSFS version. Checked in QEMU against this kernel and on the device.

## Lessons (things that cost time)

1. A KernelSU flavor is a kernel build, not a boot image patch. On bluejay the kernel is in three
   partitions: `boot`, `vendor_boot` (202 modules in ramdisk fragment 1), `vendor_dlkm` (315 modules).
   The stock kernel has `MODULE_SIG_FORCE`, so all modules must be rebuilt with the kernel and all three
   partitions replaced together.
2. `MODULE_SIG_FORCE` also means prebuilt LKM variants of KernelSU or SUSFS cannot load on GrapheneOS.
   Built in is the only route.
3. Two patch passes are needed: `avbroot ota patch --rootless --replace ...` for the kernel partitions, then
   `patch.py` on the result with `--verify-public-key-avb/--verify-cert-ota` of the own keys, because
   patch.py also modifies `vendor_boot`.
4. Kernel release string: the build needs `KLEAF_REPO_MANIFEST=aosp_manifest.xml` to get the `-g<commit>`
   suffix, and patched tracked files must be marked `git update-index --assume-unchanged`, otherwise the
   stamp is `-dirty`. A `.scmversion` file is wrong, it gets appended a second time.
5. KernelSU's Kbuild detects its version with git, which does not exist in the Bazel sandbox. The version
   and tag are written into the Kbuild instead. Version = 30000 + commit count.
6. The SUSFS kernel side and the KernelSU side must come from the same point in time. Pin both by commit.
7. The SUSFS patch does not apply cleanly to the GrapheneOS kernel. For v2.0.0 three context-only hunks
   differ (`fs/exec.c`, two in `fs/namespace.c`), handled in `adapt-susfs-patch.py`. The patch is applied
   strictly on purpose.
8. GrapheneOS only tags kernel sources for `...00` releases. Security preview releases (`...01`) are built
   from the matching `...00` tag.
9. The host needs `rsync` for the Kleaf build, a missing one shows up as `realpath: missing operand`.
10. The QEMU smoke test (`-machine virt`, GKI Image) catches a kernel where KSU or SUSFS do not answer.
    It says nothing about gs101 drivers.
11. Do not use `.tmp/<flavor>` as a work directory, `createOtaServerData` uses it for the flavor's JSON.
12. Kernel build needs disk space freed on the GitHub runner, and the result is cached per OS version and
    hash of `wksus/**` plus `rooted-ota.sh`.

## Decided next step

Wild KSU has been inactive since April 2026 and is stuck at SUSFS v2.0.0 (upstream is v2.4.0). Agreed plan:

1. Move to `pershoot/KernelSU-Next`, branch `dev-susfs`: KernelSU-Next with built in SUSFS v2.4.0, rebased
   on KernelSU-Next dev (last 2026-12-18, integration commit `4700b065`). Its kernel side SUSFS patches are
   in `gitlab.com/pershoot/susfs4ksu`, branch `gki-android14-6.1-dev`. The branch gets force pushed, so pin
   commits. Manager becomes the KernelSU-Next one, check which signatures the kernel accepts
   (`kernel/apk_sign.c`, there is a commit "Allow for more signature pairs").
2. Fallback if that goes quiet: `tiann/KernelSU` plus `simonpunk/susfs4ksu` (also needs
   `kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch` applied to KernelSU).

Not suitable for GrapheneOS: KernelSU-Next's SUSFS LKM (runtime inline hooking, and cannot load anyway),
SukiSU-Nova (renamed SukiSU-Ultra, has the KPM loader), anything LKM based.

Work to expect: new values for the three pins and the integration function in `build-kernel.sh`, more
entries in `adapt-susfs-patch.py` (the v2.4.0 patch failed in 4 files in a first test), new expected
versions for the smoke test, new manager and docs. Consider a second flavor name so `wksus` keeps working
while the new one is tested. Before switching on the device: uninstall the Wild KSU manager, modules in
`/data/adb` carry over.

## Open points

- Only bluejay is supported, other devices need their own entry in `deviceConfig` (partition layout and
  build script differ).
- A failing SUSFS patch stalls the flavor on the old version until the adapt list is updated. There is no
  notification for that besides the red workflow run.
