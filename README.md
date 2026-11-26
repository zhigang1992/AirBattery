# AirBattery (personal modified fork)

This is [zhigang1992](https://github.com/zhigang1992)'s modified build of
[AirBattery](https://github.com/lihaoyun6/AirBattery) by **lihaoyun6**. It is **not an official upstream release** and is
not endorsed by the upstream author. Licensed, like upstream, under the [GNU AGPL v3](./LICENSE), with no warranty.

**[Download the latest release](https://github.com/zhigang1992/AirBattery/releases/latest)** —
`AirBattery-1.6.3-local.2-macOS-notarized.zip` (version 1.6.3, build 163.2)

## Requirements and installation
- macOS 13 or later; universal (Apple silicon and Intel). Developed and tested only on one Apple silicon Mac running a
  newer macOS: **macOS 13 and Intel have not been tested at runtime.**
- Unzip, then drag `AirBattery.app` to Applications. It has the same name as upstream's app and **replaces** an upstream
  copy there. Quit any other AirBattery first.
- Signed with Developer ID and notarized by Apple for direct download. This is not a Mac App Store build.
- No automatic updates. The upstream Homebrew tap installs upstream's app, not this one.

## What this fork adds
- A main window with a device sidebar, battery history chart (1h / 24h / 7d / 30d) and readings table.
- Local battery history in SQLite.
- A history-backed command-line tool.
- Headset battery levels (tested with one Sony model), using an unsupported private macOS API and the Bluetooth system
  log. It may stop working after a macOS update.
- Bluetooth log reader, concurrent update and widget data fixes; Xcode 27 build support.
- Device helpers built from pinned source; upstream's prebuilt `comptest` is replaced by `watchbattery`.

Details: [release notes](./release/RELEASE_NOTES.md), [modifications](./release/MODIFICATIONS.md),
[`watchbattery` provenance](./release/WATCHBATTERY_PROVENANCE.md).

## Battery history
The app records readings while it runs, to
`~/Library/Application Support/AirBattery/<bundle id>/history.sqlite` (bundle id of the released app:
`app.zhigang1992.AirBattery`). The history stays on your Mac, is never pruned, and nothing is estimated for periods when
the app was not running. Open the window from the chart button in the menu-bar panel or from the Window menu; it also
opens at launch.

## Command-line tool
The tool is bundled at `AirBattery.app/Contents/Resources/abt`. Installing it from Settings links it as
`/usr/local/bin/airbattery` and asks for an administrator password. It reads the database and does not modify it.

```bash
ABT=/Applications/AirBattery.app/Contents/Resources/abt
"$ABT"                                             # latest reading per device
"$ABT" --db-info                                   # database path, row counts, time range
"$ABT" --history                                   # last 100 samples, oldest first
"$ABT" --history --device Watch --since 24h --json
"$ABT" --history --since "2026-11-23 08:00" --until "2026-11-23 20:00" --limit 5000 --csv
"$ABT" --help
```

## Building from source
Built with Xcode 27. An unsigned compile check:

```bash
xcodebuild -project AirBattery.xcodeproj -scheme AirBattery -configuration Release \
  MACOSX_DEPLOYMENT_TARGET=13.0 CODE_SIGNING_ALLOWED=NO build
```

History tests (temporary databases only): `tests/run-history-tests.sh`. Rebuilding the device helpers and making a
signed, notarized release with your own identity: [release/BUILDING.md](./release/BUILDING.md).

## Source for released binaries
The tag [`v1.6.3-local.2`](https://github.com/zhigang1992/AirBattery/tree/v1.6.3-local.2) is the exact source of that
build. Each release also attaches the app source and third-party source archives. See
[release/PUBLICATION.md](./release/PUBLICATION.md) for how to check the correspondence.

---

*The rest of this page is upstream's README, adjusted where this fork differs.*
# 
<p align="center">
<img src="./AirBattery/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="200" height="200" />
<h1 align="center">AirBattery</h1>
<h3 align="center">Get battery usage of all devices on Mac and show them on the Dock / StatusBar / Widgets!<br><a href="./README_zh.md">[中文版本]</a><br><a href="https://lihaoyun6.github.io/airbattery/">[Landing Page]</a></h3> 
</p>

## Screenshots
<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./img/preview_dark.png">
  <source media="(prefers-color-scheme: light)" srcset="./img/preview.png">
  <img alt="QuickRecorder Screenshots" src="./img/preview.png" width="840"/>
</picture>
</p>

## Installation and Usage
### System Requirements:
- macOS 13 and later (this fork)  

### Installation:
See [Requirements and installation](#requirements-and-installation) above.

### Usage: 
- After AirBattery is started, it will be displayed on both the Dock and the status bar by default, or only one of them (can be configured)  

- AirBattery will automatically search for all devices supported by the **"Nearbility Engine"** without manual configuration.  
- Click the Dock icon / status bar icon, or add a widget to view the battery usage of your devices.  
- You can also use the **"Nearcast"** feature to check the battery usage of other Macs and their peripherals in the LAN at any time.  
- You can also change the status bar icon to a real-time battery icon in preferences, just like the one that comes with the system.  
- If necessary, you can hide certain devices in the Dock menu or status bar menu, and unhide them at any time.  

## Q&A
**1. Why is my iPhone / iPad / Apple Watch not showing up?**
> Please make sure the iPhone / iPad has trusted this Mac ***(and connected the Mac with a data cable at least once while AirBattery is running to pair)***. Then just make sure it is on the same LAN as the Mac.  

**2. Does my Apple Watch need to be pre-connected?**
> No, when AirBattery detects a paired iPhone via WiFi or USB, it will automatically read the battery data of the Apple Watch paired with it **(iPhone discovered via Bluetooth does not support reading the watch battery!)** 

**3. Why do some device name have a ⚠️ symbol?**
> If this symbol appears, it means that the device has not updated its battery information for more than ten minutes, and may be offline or turned off.  

**4. My iPhone is not connected to WiFi, can I get the battery info?**
> Please install AirBattery v1.1.2 or higher, enable the **`iPhone / iPad(Cellular) over BT`** in the preferences, and keep the device's Bluetooth turned on ***(Only supports iPhone or cellular iPad!)***  

**5. Why does AirBattery need Bluetooth permission?**
> AirBattery needs Bluetooth to capture packets from peripheral devices in order to parse their battery information.  

## Donate (to the upstream author)
<img src="./img/donate.png" width="350"/>

## Thanks
[libimobiledevice](https://github.com/libimobiledevice/libimobiledevice) @libimobiledevice  
> AirBattery uses executable files and runtime libraries compiled from libimobiledevice based on version `73b6fd1`. Feel free to compile and replace them if in doubt.

watchbattery (this modified build)  
> The paired Apple Watch is read by `watchbattery` (`scripts/helpers/watchbattery.c`), which replaces upstream's prebuilt `comptest`. All bundled helper binaries are built from source with `scripts/build-helpers.sh`.  

[MultipeerKit](https://github.com/insidegui/MultipeerKit) @insidegui  
> AirBattery uses MultipeerKit for symmetric multi-end communication within the LAN  

[ChatGPT](https://chat.openai.com) @OpenAI  
> Some of the code in this project is generated or refactored by ChatGPT.  
