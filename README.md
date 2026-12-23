rooted-graphene OTA
===

See [rooted-graphene](https://github.com/schnatterer/rooted-graphene/) for more details.

This repo executes the builds for the actual OTAs.

Every OTA is signed with this repo's own AVB and OTA keys (public AVB key: [`avb_pkmd.bin`](avb_pkmd.bin)),
so it installs on a device whose bootloader is locked to that key.

| Device | magisk | rootless | wksus |
|---|---|---|---|
| tangorpro (Pixel Tablet) | yes | no | no |
| tokay (Pixel 9) | yes | yes | no |
| bluejay (Pixel 6a) | yes | no | yes |
| panther (Pixel 7) | yes | no | no |

Which devices get a rootless or wksus build is set per device in
[`release-multiple.yaml`](.github/workflows/release-multiple.yaml) (`rootless: 'true'`, `wksus: 'true'`).

`wksus` is the alternative to `magisk`: root comes from [Wild KSU](https://github.com/WildKernels/Wild_KSU) with
[SUSFS](https://gitlab.com/simonpunk/susfs4ksu), built into a self-compiled GrapheneOS kernel.
See [wksus/README.md](wksus/README.md) for how it is built and what to know before switching to it.

Custota OTA URLs:

* magisk: `https://mrbathwater.github.io/ota/magisk`
* rootless: `https://mrbathwater.github.io/ota/rootless`
* wksus: `https://mrbathwater.github.io/ota/wksus`

See also https://mrbathwater.github.io/ota/
