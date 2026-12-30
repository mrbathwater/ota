# HMA-OSS, fleet build

Upstream's release of the same number (https://github.com/frknkrc44/HMA-OSS/releases) plus:

* Packages hidden from an app are also hidden from that app's installer sessions
  (`PackageInstaller`, mode `MODE_INHERIT_EXISTING`).
* Packages that are installed in a private space or a secondary user only are sorted into the automatic presets,
  and the Play Store is found there for the fake installation source.
