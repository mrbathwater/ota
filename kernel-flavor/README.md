ksun: KernelSU-Next + SUSFS in a self-built kernel
===

The `ksun` flavor is the alternative to the `magisk` flavor: instead of patching Magisk into the boot image, root
is built into the kernel.

* [KernelSU-Next](https://github.com/KernelSU-Next/KernelSU-Next) provides root, taken from
  [pershoot's `dev-susfs` branch](https://github.com/pershoot/KernelSU-Next/tree/dev-susfs),
* SUSFS v2.4.0 hides it, the kernel side is from [pershoot's tree](https://gitlab.com/pershoot/susfs4ksu),
* everything else is the same as in the other flavors: GrapheneOS, signed with this repo's keys for a locked
  bootloader, with Custota and OEMUnlockOnBoot built in for OTA updates.

Custota OTA URL: `https://mrbathwater.github.io/ota/ksun`

Supported devices: bluejay (Pixel 6a) and tokay (Pixel 9), both running on a device, panther (Pixel 7) and
tangorpro (Pixel Tablet). The flavor is enabled per device in
[`release-multiple.yaml`](../.github/workflows/release-multiple.yaml) (`kernel-flavors: '["ksun"]'`).

The scripts are not tied to this one flavor: `KERNEL_FLAVOR` selects a set of pinned sources in
[`rooted-ota.sh`](../rooted-ota.sh), another KernelSU variant is another entry there.

## How it is built

KernelSU cannot be patched into a finished OTA like Magisk. The kernel has to be compiled with it, and a Pixel
kernel only loads modules that were built for exactly this kernel and signed with the throwaway key of its
build. So the kernel and all of its ~300 modules are rebuilt and replaced together.

1. [`build-kernel.sh`](build-kernel.sh) checks out GrapheneOS' kernel sources at the tag of the OS release, adds
   the KernelSU variant and SUSFS at pinned commits and runs GrapheneOS' regular kernel build for the device. Afterwards it
   reads the configuration out of the built image and fails unless root, SUSFS and the hardening GrapheneOS
   ships (enforced module signatures, CFI, struct randomization) are all in there.
   On the way [`apply-defaults.py`](apply-defaults.py) gives SUSFS the defaults described under "On the device",
   and `ksu_susfs`, the tool to configure SUSFS, is built from the same sources.
2. [`smoke-test.sh`](smoke-test.sh) boots the kernel in QEMU, asks KernelSU and SUSFS for their versions and
   calls the syscalls SUSFS hooks, as root and as an app, and has `ksu_susfs` replace and restore `uname`. That is not a Pixel and no Android, but it stops a kernel
   that does not boot or whose root code crashes on first use from ever being signed.
3. [`repack-images.py`](repack-images.py) takes the partitions with the kernel and its modules (`kernelPartitions` in `rooted-ota.sh`, e.g. `boot`,
   `vendor_boot` and `vendor_dlkm` on the Pixel 6a) out of the official OTA and
   replaces only the kernel and the modules in them. It refuses to continue if a module of the OTA was not
   rebuilt, is not signed by a key of the new kernel or changed its dependencies.
4. [`rooted-ota.sh`](../rooted-ota.sh) puts these images into the OTA with `avbroot ota patch --replace` and then
   continues like for every other flavor (Custota, OEMUnlockOnBoot, signing, release, OTA server).

In CI steps 1 to 3 run in a job of their own (`kernel-flavor-build` in
[`release-single.yaml`](../.github/workflows/release-single.yaml)) that has no access to the signing keys.
The result is cached, so the half hour of compiling is spent once per device and OS release.

To build locally: `KERNEL_FLAVOR=ksun DEVICE_ID=bluejay bash -c '. rooted-ota.sh && createRootedOta'`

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

* The kernel only accepts the manager app of KernelSU-Next (it checks the signature of the app). The kernel is built from KernelSU-Next's development branch, so the manager of the
  latest release is usually too old ("manager version 5 is too low ... upgrade manager to version 7"). Take the
  `manager` artifact of a "Build Manager" run on the `dev` branch from
  [KernelSU-Next's Actions](https://github.com/KernelSU-Next/KernelSU-Next/actions/workflows/build-manager.yml),
  ideally the run of the commit in `KSU_VERSION_BASE`. It is signed with the same key as the releases.
* SUSFS is only the kernel side. Without anything installed, the kernel already does this by itself, once the
  device is unlocked for the first time after boot (look for `build defaults` in `dmesg`):
  * mounts flagged as suspicious are hidden from all processes without root,
  * `uname` reports the release and version of the kernel of the stock OS the release is based on
    (`stock_kernel_release` and `stock_kernel_version` in `*.kernel-info.json`). The build reads them from Google's
    OTA for that build. If it cannot find that OTA, the fields are empty and `uname` reports the kernel as it is.
* For everything else SUSFS has to be told what to do:
  * [sidex15's SUSFS module](https://github.com/sidex15/susfs4ksu-module) (R27 or newer) has a UI, scripts for
    each boot stage and spoofs some properties. Its `ksu_susfs` tool is built for the upstream SUSFS and does
    not know every command of this kernel. A uname set in the module replaces the default above, also with its
    setting `default`: set it to the same values or switch its uname spoofing off.
  * `*.ksu_susfs` next to each OTA on the release is the tool built from the very sources of that kernel
    (static binary, checksum in `*.kernel-info.json`). It is what the smoke test drives. It knows all commands,
    e.g. `set_priority_uid_filter <packages>` (hide that apps are running from `getpriority`) and
    `add_open_redirect` (serve another file under a path, e.g. a hosts file, without a mount). Copy it to the
    device and run it as root, `ksu_susfs` without arguments lists the commands. Settings do not survive a
    reboot, put the calls in a boot script of a module.
* A second WebView is seeded as system app: GrapheneOS' Vanadium WebView under the package name the WebView
  has in the stock OS, `com.google.android.webview`, at `/product/app/WebViewGoogle`
  ([`webview/seed-webview.py`](webview/seed-webview.py)). Only the package name in manifest and resource table
  is changed, code and assets are GrapheneOS'. It is signed with the OTA key. Vanadium stays the default:
  nothing changes until "Android System WebView" is chosen under Developer options > WebView implementation.
  * It is the Vanadium of the OS release and is replaced with every OTA. `*.webview-seed.apk` on the release is
    the same file. A newer one signed with the same key installs as a normal update on top.
  * What still tells it apart: its signature, and the names of the asset files inside the APK.
  * `*.webview-swap-module.zip` is a module that shows the system an APK of your own in its place: put it at
    `/data/adb/webview-swap/WebViewGoogle.apk` and reboot, `last.log` next to it says what happened. Disable the
    module and reboot to get the seeded one back. The APK has to work as system app on its own, e.g. Google's
    needs its Trichrome library installed in exactly the same version. Not tested on a device.
  * `WEBVIEW_SEED=false` builds without all of this.
* Coming from the `magisk` flavor: both use `/data/adb/modules`. Remove the Magisk modules (or all of Magisk in
  its app) before switching the Custota URL, otherwise KernelSU loads modules that were installed for Magisk.
* Custota only installs an OTA with a newer OS version. To switch flavors on the same OS version, enable
  "Allow reinstall" in Custota's debug settings (long press the version), or wait for the next release.
* The first installation has to happen like for the other flavors (sideload or Custota), with the bootloader
  locked to this repo's AVB key. A/B updates keep the previous slot, so a kernel that does not boot falls back
  to the previous OS version.
