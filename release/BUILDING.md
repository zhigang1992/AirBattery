# Building this modified AirBattery

Requirements: Xcode 27 (what this release was built with). Swift packages are pinned in `Package.resolved`.

Unsigned compile check:

    xcodebuild -project AirBattery.xcodeproj -scheme AirBattery -configuration Release \
      MACOSX_DEPLOYMENT_TARGET=13.0 CODE_SIGNING_ALLOWED=NO build

Device helpers (libimobiledevice family, OpenSSL, wificonnection, watchbattery), built from the revisions pinned in
`scripts/helpers/sources.lock`; needs pkg-config, builds its own autotools in a temporary directory:

    scripts/build-helpers.sh build && scripts/build-helpers.sh install

Signed, notarized release with your own Developer ID (needs a git checkout of upstream with these files applied, and
for notarization the `asc` command-line tool with a stored credential profile):

    TEAM_ID=... BUNDLE_PREFIX=com.example SIGN_ID="Developer ID Application: ..." ASC_PROFILE=... \
      scripts/release.sh build          # then: notarize-app, dmg, finish (or: candidate, without notarization)

Tests (temporary databases only): `tests/run-history-tests.sh`.

You may modify and rebuild the program, including the helper binaries and libraries under
`AirBattery/libimobiledevice`. To use modified libraries in an installed copy, replace them and re-sign the app with
your own identity (or ad hoc: `codesign --force --deep --sign - AirBattery.app`).
