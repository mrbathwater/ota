# Self-built kernel flavors: status, lessons, next steps

Written 2026-12-23 as a handover. Read this before changing the flavor.

State on 2026-12-28: the flavor in use is `ksun` (pershoot's KernelSU-Next and SUSFS v2.4.0), built for bluejay,
panther, tangorpro and tokay. The owner reported `ksun` booting on bluejay and tokay. There is no such report
in these notes for panther and tangorpro. The build defaults as they are now (lessons 36 to 41) have booted on
tokay only. The sections below are a log in the order things happened, older entries describe the state of
their day, including "NOT yet booted" remarks.

## Status on 2026-12-23 (the first flavor, `wksus`, since removed)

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

## ksun: KernelSU-Next (added 2026-12-23, after wksus worked on the device)

Wild KSU has been inactive since April 2026 and is stuck at SUSFS v2.0.0. `ksun` is the replacement:
`pershoot/KernelSU-Next` branch `dev-susfs` (KernelSU-Next with built in SUSFS v2.4.0, rebased on KernelSU-Next
`dev`) plus the kernel patch from `gitlab.com/pershoot/susfs4ksu` branch `gki-android14-6.1-dev`.

State: builds, config and release string like stock, QEMU smoke test passes (KernelSU 33767, SUSFS v2.4.0),
all 315 modules signed and verified, full signing run with throwaway keys verified, sidex15's `ksu_susfs`
binary talks to the kernel in QEMU. NOT yet booted on a device.

What it took, on top of the lessons above:

13. The scripts are generic now: `KERNEL_FLAVOR` selects a set of pins (`KSU_*`, `SUSFS_*`) in
    `rooted-ota.sh`, CI runs one build + release job pair per flavor (`kernel-flavors` in
    `release-multiple.yaml`). `WKSUS=true` still works.
14. KernelSU-Next's `kernel/include/uapi` is a symlink to `../../uapi`. The driver has to be copied with
    `cp -rL`, otherwise the build fails on missing headers.
15. Its version is 30000 + number of commits of the upstream commit the branch is based on
    (`KSU_VERSION_BASE`), not of the branch head.
16. SUSFS v2.4.0 needs three more context adaptations (two in `fs/stat.c`, one in
    `security/selinux/selinuxfs.c`), the `trace/hooks/blk.h` one is no longer needed. Adaptations that find
    no matching hunk are skipped, the strict apply still decides.
17. The stock build script signs modules with `$(find out/ -name signing_key.pem)`. After moving the work dir
    there were two keys, signing silently did nothing and 258 modules were unsigned. `build-kernel.sh` checks
    for exactly one key now, `repack-images.py` caught it.
18. Kernel manager signatures trusted by this branch: `0x3e6:79e59011...` (official KernelSU-Next manager,
    checked against `KernelSU_Next_v3.4.2_33355-release.apk`) and `0x338:f26471a2...` (not identified).
19. The kernel's manager interface (`KERNEL_SU_UAPI_VERSION`) is 7, the released v3.4.2 manager was built for
    5. The changes are additions, but this is the first thing to suspect if the manager misbehaves.
20. An unmerged pin bump is not built for the current OS version (assets are matched by flavor name), use
    `force-build`.

Fallback if pershoot's branch goes quiet: `tiann/KernelSU` plus `simonpunk/susfs4ksu` (also needs
`kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch` applied to KernelSU).

Not suitable for GrapheneOS: KernelSU-Next's SUSFS LKM (runtime inline hooking, and cannot load anyway),
SukiSU-Nova (renamed SukiSU-Ultra, has the KPM loader), anything LKM based.

## 2026-12-24: ksun on the device, Wild KSU removed, Pixel 9 added

- `ksun` runs on the Pixel 6a: manager shows `Working, BUILT-IN (GKI2), v3.4.2 (33767-7)`, SUSFS v2.4.0, modules
  and NeoZygisk carried over from wksus. The released manager (UAPI 5) is refused by the kernel (UAPI 7), a CI
  build of the manager from KernelSU-Next's `dev` branch is needed (lesson 19 was too optimistic).
- The `wksus` flavor (Wild KSU) and the magisk OTA for bluejay are removed from the pipeline. Everything above
  about Wild KSU is history. The folder is called `kernel-flavor` now. Left over on purpose: the `wksus` folder
  and `magisk/bluejay.json` on the `gh-pages` branch and the old release assets.
- tokay (Pixel 9) added. NOT yet booted on a device. Differences to bluejay:

21. Same kernel repository and release string, but the build target is the family (`build_caimito.sh`, output
    in `out/caimito/dist`) and GrapheneOS builds a separate kernel variant for it (`disable_slab_canary`), so
    nothing is shared with the bluejay build. About 28 minutes on 4 cores, 337 modules.
22. Other partitions: `boot`, `vendor_kernel_boot` (215 modules in its ramdisk, `vendor_boot` has none),
    `vendor_dlkm` (66), `system_dlkm` (57 generic modules). `init_boot` has the generic ramdisk and is not
    touched. `kernelPartitions` in `rooted-ota.sh` has the list per device, `repack-images.py` handles each
    image by its name.
23. Adding a device: entry in `deviceConfig` (`build-kernel.sh`) and `kernelPartitions` (`rooted-ota.sh`),
    `kernel-flavors` in `release-multiple.yaml`. To find the partitions: `avbroot ota extract --all`, unpack
    the boot images and look for `*.ko` in their ramdisks and in the `*_dlkm` images.
24. `build-device` for a device without `magisk-preinit-device` and without rootless has nothing to do and
    exits early.

## 2026-12-24 (later): tokay runs on the device, panther and tangorpro added

- `ksun` on the Pixel 9 works on the device.
- panther (Pixel 7) and tangorpro (Pixel Tablet) added, magisk stays for both. NOT yet booted on a device.

25. Both are gs201 and have the same partition layout as tokay (`boot`, `vendor_kernel_boot`, `vendor_dlkm`,
    `system_dlkm`). panther is built as the family `pantah`, tangorpro as itself. Same release string again.

## 2026-12-27: what an app sees, defaults in the kernel, matching ksu_susfs

Pixel 9 with ksun, NeoZygisk, Vector, HMA-OSS, checked with Duck Detector as a normal app: mounts, root, SELinux
policy, kernel, properties clean. Left: ptrace on init (NeoZygisk's monitor, nothing a setting can hide), a
borderline binder timing heuristic (hooks in system_server), self-signed boot state in the key attestation
(hardware, stays).

26. Not GrapheneOS's kernel alone gives the OS away, also not looking like Google's: stock tokay CP4A.261205.008.B2
    runs `6.1.172-android14-11-g685790ab5382-ab16614533`, ours reports `6.1.194-android14-11-g<GrapheneOS commit>`
    without `-ab<build>`. The build now looks up Google's OTA for the base build (GrapheneOS adevtool build index,
    checksum verified, dl.google.com) and compiles its uname in as SUSFS default.
27. The default is applied when SUSFS sees the storage being unlocked, not at boot: SUSFS spoofs uname for every
    process, and early boot reads the kernel version (module loading). Same moment for hiding sus mounts.
    This path is not covered by the QEMU smoke test (needs Android's boot events), only the same kernel code
    driven through `ksu_susfs set_uname`. Check `dmesg | grep "build defaults"` on a device.
    Superseded by lesson 36: that moment was too late for uname. Mount hiding is still applied there.
28. sidex15's module binary lacks commands of pershoot's SUSFS (`set_priority_uid_filter`, `add_open_redirect`).
    `ksu_susfs` is now built from the pinned SUSFS sources (static) and published per OTA. With the runner's
    latest NDK, which the disk cleanup therefore keeps: binaries from the NDK r23 inside the kernel checkout
    segfault on this kernel (found by the smoke test, they run fine under qemu-user).
29. Build properties are the bigger tell (`ro.build.version.incremental` 2026121601 vs. Google's 16937301,
    `ro.system.build.fingerprint`, `ro.build.user`/`host`). Do NOT bake Google's values into the images: Custota
    offers an update when the fingerprint of the OTA is not the one of the device, and Google's fingerprint is
    the same for all GrapheneOS releases on one Google build, so those updates would never be offered.
    Has to be solved per app at runtime instead.
30. HMA-OSS: its `custom_rom` preset has no GrapheneOS packages, a template is needed for those. Its
    `input_method` preset claims Gboard is the keyboard, which only holds up when Gboard is installed.

## 2026-12-27: seeded WebView (built, booted, removed again)

Removed on 2026-12-28 at the owner's wish, the code is in the history (`kernel-flavor/webview/`, merged with
PR #12). It worked on a Pixel 9: the framework listed both, the renamed one rendered pages. What it cost: 190 MB
per OTA, and it lagged behind Vanadium between OTAs (the App Store only updates `app.vanadium.webview`).
Also still to rename back then: the label in the manifest ("Vanadium System WebView") and the icon.
A device that has it selected falls back to Vanadium with the first OTA without it.

31. Apps do not ask whether a WebView is installed but which one serves them (one for the whole system), and
    its APK path is in their own maps. Hiding the package does not help, only another provider does.
32. The framework accepts as provider: a package from `config_webview_packages` that is a system app, or whose
    signature is listed there (WebViewUpdateServiceImpl2). GrapheneOS lists only Vanadium, in framework-res
    itself. A static overlay in /product can replace the list, like Google's stock image does.
33. Vanadium's "TrichromeWebView" is self-contained (no static library). Its own name is only in the manifest
    (package, task affinity, three provider authorities) and the resource table. The dex and the names of the
    assets carry it as suffix `+app.vanadium.webview+`, consistently, so both are left alone.
34. A package name belongs to whoever signed the installed copy. The genuine Google WebView and the seed
    cannot both be installed. Google's APK is not put into the (public) OTA. The swap module bind mounts a
    private copy over the seed before the package manager scans. The swap was never tested on a device and
    is removed together with the seed. The seed itself booted and rendered pages on a Pixel 9.
    The 6a ships it as `TrichromeWebViewDualArch` (with a 32 bit library), same package otherwise. Found by
    CI: test what is device specific on every device, not on three of four.
35. The seed costs only ~15 MB in the product image (ext4 shared blocks) but ~190 MB in the OTA: tokay is at
    2.04 GB, GitHub's limit for a release asset is 2 GiB (2.147 GB).

## 2026-12-28: first boot with the build defaults

36. Applying the default uname when the storage is unlocked was too late: the zygote had read the kernel version
    before (os.version of every app) and a detector compares that with uname. KernelSU sees the first zygote
    being executed (`on_post_fs_data`, on the device 4.6 s after boot, the zygote at 5.9 s): applied there.
    The smoke test executes a stand-in for the zygote, so this path is covered now.
37. getpriority(PRIO_USER, uid) tells an app which uids have processes. 14 uids had no package the detector
    could see: exactly the hidden ones (Seedvault, GrapheneOS apps, Auditor, the KernelSU manager, ...).
    SUSFS' priority uid filter is now on for all app uids by default. Root and the own uid are not affected.
    A list (`ksu_susfs set_priority_uid_filter a,b`) would be closer to stock, where running apps do show, but
    has to follow what is hidden on each device.

38. Before moving the uname earlier, check who loads modules after that moment, on every device: on the
    Pixel 9 the device modules (Wi-Fi, touch, audio, haptics) load 1.3 s after the first zygote is executed.
    Read from the OTAs of all four devices: every loader (`/vendor/bin/insmod.sh`, the same file on all four,
    and `init.display.sh` on the three older ones) finds its directory by looking for `modules.dep` and passes
    it with `modprobe -d`. Android's modprobe asks uname only without `-d`, and then only for major.minor,
    which stock and this kernel share. The kernel's own check of a module (vermagic) does not go through the
    spoofed syscall. Still to be seen on a device.
39. SUSFS applies the priority uid filter in four syscalls, and only two of them (getpriority, setpriority)
    leave the asking app's own uid alone. ioprio_get and ioprio_set do not: with the filter for all app uids,
    an app asking about its own uid by number got "no such process". Apps can call both (bionic's seccomp
    allowlist). Corrected by apply-defaults.py, found by a review after the merge, not by the smoke test, which
    only asked getpriority. It now asks all of it: other uid and own uid, by number and as 0, both syscalls.
40. A test for a default has to ask every way in that the kernel code offers, not the one the detector in
    front of us used. Grep the patched kernel for the function that decides (here
    `susfs_is_priority_uid_filtered`) and cover each caller.

41. First boot of all of this on a Pixel 9 (build 57cc408, bug report and detector report of the owner):
    `on_post_fs_data` at 12.87 s with both early defaults, the zygote at 14.01 s, mounts at 38.9 s. The device
    modules loaded after the uname had changed (14.0 to 15.9 s), 326 modules, Wi-Fi firmware up, no version or
    symbol errors. The detector reads the same release from `os.version`, the uname syscall and `uname -r`;
    its kernel finding is gone. Its getpriority check sees 1 uid with tasks (its own) where it saw 80, none
    without a package, and calls that consistent. From 2 red and 3 yellow sections to 1 and 2: what is left
    is ptrace (Zygisk) and attestation (bootloader, TEE). The OTA without the seeded WebView removed that
    package and wiped its data, Vanadium is the only provider again.
    The uprobestats BPF programs fail to load with -22 in this boot and in the one before with the late
    uname alike: not caused by the uname.

## Open points

- A new device needs its own entry in `deviceConfig` (partition layout and build script differ). There are
  entries for bluejay, panther, tangorpro and tokay.
- The build defaults of lessons 36 to 41 have run on tokay only. On the other three the module loaders were
  read from the OTA (lesson 38) but not seen booting with the earlier uname. After their first boot:
  `dmesg | grep "build defaults"`, Wi-Fi, touch, audio and haptics, `uname -r` against an app's `os.version`.
- What still tells an app that this is not the stock OS: the WebView package (Vanadium), build properties and
  fingerprint (Custota needs the real fingerprint), hardware attestation, ptrace based Zygisk if installed.
  `/proc/version` still shows the real kernel, but the SELinux policy of the OS forbids apps to read it
  (`neverallow untrusted_app_all proc_version`), it is visible to the shell and system apps.
- pershoot force pushes `dev-susfs`. A pinned commit that GitHub has garbage collected fails the build with
  `Commit ... is gone`. Mirroring the two repos would remove that dependency.
- A failing SUSFS patch stalls the flavor on the old version until the adapt list is updated. There is no
  notification for that besides the red workflow run.
