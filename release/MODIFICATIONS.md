# Modifications to AirBattery

This is a modified version of AirBattery (https://github.com/lihaoyun6/AirBattery, Copyright © lihaoyun6),
based on upstream commit 134e02f2861f933b862b2b6a9562a7f55e505e97 (2025-11-02, after tag 1.6.3).
It is not an official upstream release and is not endorsed by the upstream author.
Licensed, like upstream, under the GNU Affero General Public License v3 (see LICENSE). No warranty.

Modified between 2026-11-22 and 2026-11-25:

- Xcode 27 compatibility (`import ServiceManagement`; deployment target raised at build time).
- App, widget, login-helper and CLI identifiers are derived from the running bundle, so the app can be built under
  other bundle identifiers.
- Append-only SQLite battery history (`BatteryHistory.swift`); a real lock replaces an unsynchronised flag in the
  device model.
- `abt` command-line tool reads the history database (latest, history, database info).
- Native main window with device sidebar, history chart and readings table (`HistoryWindow.swift`,
  `HistoryChartData.swift`); button in the menu-bar panel, Window menu item, opens at launch.
- Fixed the Bluetooth system-log reader (invalid `log show` arguments, time parsing, start order) and source labels
  for headset readings.
- Upstream update feed and update signing key removed; the updater is not started, so this build never installs
  upstream releases.
- Release packaging script (`scripts/release.sh`), notices and tests.
- Bundled device helpers rebuilt from pinned source with `scripts/build-helpers.sh` (OpenSSL updated to 3.5.9);
  upstream's prebuilt `comptest` removed and replaced by `watchbattery` (`scripts/helpers/watchbattery.c`).

The exact files are listed with SHA-256 hashes in SOURCE_MANIFEST.sha256 inside the source archive.
