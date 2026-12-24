rooted-graphene OTA
===

See [rooted-graphene](https://github.com/schnatterer/rooted-graphene/) for more details.

This repo executes the builds for the actual OTAs.

Every OTA is signed with this repo's own AVB and OTA keys (public AVB key: [`avb_pkmd.bin`](avb_pkmd.bin)),
so it installs on a device whose bootloader is locked to that key.

| Device | magisk | rootless | ksun |
|---|---|---|---|
| tangorpro (Pixel Tablet) | yes | no | yes |
| tokay (Pixel 9) | yes | yes | yes |
| bluejay (Pixel 6a) | no | no | yes |
| panther (Pixel 7) | yes | no | yes |

Which builds a device gets is set per device in
[`release-multiple.yaml`](.github/workflows/release-multiple.yaml) (`magisk-preinit-device`, `rootless: 'true'`,
`kernel-flavors: '["ksun"]'`).

`ksun` is the alternative to `magisk`: root comes from
[KernelSU-Next](https://github.com/KernelSU-Next/KernelSU-Next) with SUSFS, built into a self-compiled GrapheneOS
kernel. See [kernel-flavor/README.md](kernel-flavor/README.md) for how it is built and what to know before
switching to it.

Custota OTA URLs:

* magisk: `https://mrbathwater.github.io/ota/magisk`
* rootless: `https://mrbathwater.github.io/ota/rootless`
* ksun: `https://mrbathwater.github.io/ota/ksun`

See also https://mrbathwater.github.io/ota/
