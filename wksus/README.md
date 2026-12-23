Flavors with KernelSU + SUSFS in a self-built kernel
===

These flavors are alternatives to the `magisk` flavor: instead of patching Magisk into the boot image, root is
built into the kernel.

| Flavor | Root | SUSFS | Manager app | State |
|---|---|---|---|---|
| `ksun` | [KernelSU-Next](https://github.com/KernelSU-Next/KernelSU-Next), [pershoot's `dev-susfs` branch](https://github.com/pershoot/KernelSU-Next/tree/dev-susfs) | v2.4.0, [pershoot's tree](https://gitlab.com/pershoot/susfs4ksu) | KernelSU-Next | the one to use |
| `wksus` | [Wild KSU](https://github.com/WildKernels/Wild_KSU) v3.1.2 | v2.0.0, [upstream](https://gitlab.com/simonpunk/susfs4ksu) | Wild KSU v3.1.2 | works, but Wild KSU is unmaintained since 04/2026 |

Everything else is the same as in the other flavors: GrapheneOS, signed with this repo's keys for a locked
bootloader, with Custota and OEMUnlockOnBoot built in for OTA updates.

Custota OTA URL: `https://mrbathwater.github.io/ota/<flavor>`

Supported devices: bluejay (Pixel 6a). The flavors are enabled per device in
[`release-multiple.yaml`](../.github/workflows/release-multiple.yaml) (`kernel-flavors: '["ksun"]'`).
(This folder is still called `wksus` after the first of these flavors.)

## How it is built

KernelSU cannot be patched into a finished OTA like Magisk. The kernel has to be compiled with it, and a Pixel
kernel only loads modules that were built for exactly this kernel and signed with the throwaway key of its
build. So the kernel and all of its ~300 modules are rebuilt and replaced together.

1. [`build-kernel.sh`](build-kernel.sh) checks out GrapheneOS' kernel sources at the tag of the OS release, adds
   the KernelSU variant and SUSFS at pinned commits and runs GrapheneOS' regular kernel build for the device. Afterwards it
   reads the configuration out of the built image and fails unless root, SUSFS and the hardening GrapheneOS
   ships (enforced module signatures, CFI, struct randomization) are all in there.
2. [`smoke-test.sh`](smoke-test.sh) boots the kernel in QEMU, asks KernelSU and SUSFS for their versions and
   calls the syscalls SUSFS hooks, as root and as an app. That is not a Pixel and no Android, but it stops a kernel
   that does not boot or whose root code crashes on first use from ever being signed.
3. [`repack-images.py`](repack-images.py) takes `boot`, `vendor_boot` and `vendor_dlkm` out of the official OTA and
   replaces only the kernel and the modules in them. It refuses to continue if a module of the OTA was not
   rebuilt, is not signed by a key of the new kernel or changed its dependencies.
4. [`rooted-ota.sh`](../rooted-ota.sh) puts these images into the OTA with `avbroot ota patch --replace` and then
   continues like for every other flavor (Custota, OEMUnlockOnBoot, signing, release, OTA server).

In CI steps 1 to 3 run in a job of their own (`wksus-kernel` in
[`release-single.yaml`](../.github/workflows/release-single.yaml)) that has no access to the signing keys.
The result is cached, so the hours of compiling are spent once per OS release.

To build locally: `WKSUS=true DEVICE_ID=bluejay bash -c '. rooted-ota.sh && createRootedOta'`

Which sources ended up in a kernel is recorded in the `*.kernel-info.json` next to each OTA on the
[releases](https://github.com/mrbathwater/ota/releases) page.

## Versions

What goes into the kernel is pinned by commit per flavor in [`rooted-ota.sh`](../rooted-ota.sh) (`KSU_*`,
`SUSFS_*`).

KernelSU and SUSFS cannot be bumped independently: SUSFS consists of a kernel patch and of code inside KernelSU,
which only fit together when they are from the same point in time.

* `ksun`: pershoot rebases `dev-susfs` onto KernelSU-Next's `dev` branch and force pushes it, the pinned commit
  is then on no branch any more. GitHub still serves such commits by ID for a long time, but not forever. To
  update, follow the comment at the pins. `KSU_VERSION_BASE` is the commit of KernelSU-Next the branch is based
  on, the version shown in the manager is 30000 + its number of commits.
* `wksus`: the kernel patch has to be the SUSFS commit Wild KSU was last synced to.

A new pin is only built for GrapheneOS releases that have no OTA of that flavor yet. To rebuild the current one,
run "Release single device" manually with `force-build`.

The SUSFS patch is written for Google's kernel, GrapheneOS' kernel differs in a few places.
[`adapt-susfs-patch.py`](adapt-susfs-patch.py) contains the known differences. The patch is applied strictly, so
when a new GrapheneOS release changes one of the patched places, the kernel build fails with
`The SUSFS patch does not apply` instead of producing a half patched kernel. The other flavors are not affected by
that, the flavor stays on its last release until the difference is added to `adapt-susfs-patch.py`.

## Security preview releases

This repo follows GrapheneOS' `stable-security-preview` channel. The sources of the preview patches are not public
until the embargo ends, so there is no kernel source for a release like `2026121601`. Its kernel is built from the
sources of the public release it is based on (`2026121600`). That means: everything outside the kernel has the
preview patches, the kernel has the patches of the regular release. Use `OTA_CHANNEL=stable` if that mix is not
what you want.

## On the device

* The kernel only accepts the manager app of its KernelSU variant (it checks the signature of the app):
  * `ksun`: [KernelSU-Next's releases](https://github.com/KernelSU-Next/KernelSU-Next/releases), e.g.
    `KernelSU_Next_v3.4.2_33355-release.apk`. The kernel is built from the development branch and is newer than
    the released manager. If the manager complains about the kernel, use a CI build of the manager from the
    `dev` branch.
  * `wksus`: `Wild_KSU_v3.1.2_33208-release.apk` from
    [Wild KSU's releases](https://github.com/WildKernels/Wild_KSU/releases).
* SUSFS is only the kernel side. To configure it, install
  [sidex15's SUSFS module](https://github.com/sidex15/susfs4ksu-module) (R27 or newer) in the manager. Its
  `ksu_susfs` tool adapts to the SUSFS version of the kernel.
* Switching between `ksun` and `wksus`: uninstall the old manager, install the new one, change the Custota URL.
  Modules, their settings and the list of apps with root live in `/data/adb` and are kept, but check the
  superuser list afterwards.
* Coming from the `magisk` flavor: both use `/data/adb/modules`. Remove the Magisk modules (or all of Magisk in
  its app) before switching the Custota URL, otherwise KernelSU loads modules that were installed for Magisk.
* Custota only installs an OTA with a newer OS version. To switch flavors on the same OS version, enable
  "Allow reinstall" in Custota's debug settings (long press the version), or wait for the next release.
* The first installation has to happen like for the other flavors (sideload or Custota), with the bootloader
  locked to this repo's AVB key. A/B updates keep the previous slot, so a kernel that does not boot falls back
  to the previous OS version.
