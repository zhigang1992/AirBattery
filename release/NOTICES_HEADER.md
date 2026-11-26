# Third-party notices

This modified build of AirBattery (AGPL-3.0, see LICENSE; Copyright © lihaoyun6 and contributors) includes the
following third-party software. Upstream also credits ChatGPT for generating or refactoring some code.

| Component | Version / revision | License | How it is used |
|---|---|---|---|
| Sparkle | 2.6.2 (41847a5) | MIT and others, below | embedded framework; updater not started |
| MultipeerKit | 0.4.0 (ee013fd) | below | linked into the app |
| swift-argument-parser | 1.5.0 (41982a3) | Apache-2.0 | linked into `abt` |
| InfoButton (Kauntey Suryawanshi, modified by lihaoyun6) | in source tree | below | compiled into the app |
| libimobiledevice and tools | 1.3.0-210-g73b6fd1 | LGPL-2.1+ (GPL-2.0 text also included upstream) | built from source for this release |
| libimobiledevice-glue | 1.0.0-11-g6d72e57 | LGPL-2.1+ | built from source for this release |
| libusbmuxd | 2.0.2-34-g07cd6f7 | LGPL-2.1+ | built from source for this release |
| libplist | 2.3.0-29-g082b69d | LGPL-2.1+ | built from source for this release |
| OpenSSL | 3.5.9 | Apache-2.0 | built from source for this release |
| wificonnection (lihaoyun6) | in source tree | LGPL-2.1+ | built from source for this release |
| watchbattery | in source tree (`scripts/helpers/watchbattery.c`) | AGPL-3.0 | written for this modified build; replaces upstream's prebuilt `comptest`, which is not included |

Source revisions, checksums and the build toolchain are listed in
`AirBattery.app/Contents/Resources/libimobiledevice/PROVENANCE.txt`.
