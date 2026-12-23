rooted-graphene OTA
===

See [rooted-graphene](https://github.com/schnatterer/rooted-graphene/) for more details.

This repo executes the builds for the actual OTAs.

Every OTA is signed with this repo's own AVB and OTA keys (public AVB key: [`avb_pkmd.bin`](avb_pkmd.bin)),
so it installs on a device whose bootloader is locked to that key.

| Device | magisk | rootless | ksun | wksus |
|---|---|---|---|---|
| tangorpro (Pixel Tablet) | yes | no | no | no |
| tokay (Pixel 9) | yes | yes | no | no |
| bluejay (Pixel 6a) | yes | no | yes | yes |
| panther (Pixel 7) | yes | no | no | no |

Which devices get which additional builds is set per device in
[`release-multiple.yaml`](.github/workflows/release-multiple.yaml) (`rootless: 'true'`, `kernel-flavors: '["ksun"]'`).

`ksun` and `wksus` are alternatives to `magisk`: root comes from a KernelSU variant with SUSFS, built into a
self-compiled GrapheneOS kernel. `ksun` uses [KernelSU-Next](https://github.com/KernelSU-Next/KernelSU-Next),
`wksus` uses [Wild KSU](https://github.com/WildKernels/Wild_KSU), which is no longer maintained.
See [wksus/README.md](wksus/README.md) for how they are built and what to know before switching to one.

Custota OTA URLs:

* magisk: `https://mrbathwater.github.io/ota/magisk`
* rootless: `https://mrbathwater.github.io/ota/rootless`
* ksun: `https://mrbathwater.github.io/ota/ksun`
* wksus: `https://mrbathwater.github.io/ota/wksus`

See also https://mrbathwater.github.io/ota/
