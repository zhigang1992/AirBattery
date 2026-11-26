# AirBattery 1.6.3-local.2 (build 163.2)

A modified build of [AirBattery](https://github.com/lihaoyun6/AirBattery) by lihaoyun6. **Not an official upstream
release.** AGPL-3.0, no warranty. Source is in the `Source` folder of the disk image.

## New in this build
- Main window with a device sidebar, battery history chart (1h / 24h / 7d / 30d) and readings table.
- Battery history stored locally in SQLite while the app runs. Nothing is estimated for offline periods.
- `abt` command-line tool reads that history (`--history`, `--db-info`, JSON and CSV).
- Headset battery levels (tested with one Sony model) from a private macOS property and the Bluetooth system log.
- Fixes: Bluetooth log reader, dropped concurrent device updates, widget data location, builds with Xcode 27.
- Device helpers (libimobiledevice family, OpenSSL 3.5.9) built from source; new Apple Watch reader.

## Requirements
- macOS 13 or later, Apple silicon or Intel. Developed and tested only on one Apple silicon Mac running a newer macOS;
  macOS 13 and Intel have not been tested.
- iPhone / iPad: connect by USB once while the app runs and tap Trust; same network for Wi-Fi reads.
  Apple Watch is read through its paired iPhone.

## Before installing
- The app is named `AirBattery.app`, like upstream's. Dragging it to Applications **replaces** an upstream copy there.
  Quit any other AirBattery first and run only one.
- **No automatic updates.** New versions have to be installed by hand.
- macOS asks again for permissions such as Bluetooth the first time this signed build runs.
- History is kept in `~/Library/Application Support/AirBattery/<bundle id>/history.sqlite`. It is never pruned.
  It is not part of this download.

## Behaviour to know about
- When an iPhone or iPad is connected by USB, the app enables its "connect over Wi-Fi" setting (upstream behaviour).
- The app reads the macOS system log for Bluetooth battery messages and runs bundled `libimobiledevice` tools.
- Headset reading relies on an unsupported private API and may stop working after a macOS update.
- Installing the command-line tool from Settings asks for an administrator password.

## Known issues
- The Apple Watch charging flag can flicker, which shows as many short charging bands.
- `abt` lists AirPods once per rotating Bluetooth address; the main window merges them.
- The new window has not been visually reviewed.
