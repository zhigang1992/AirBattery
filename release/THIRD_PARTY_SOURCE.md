# Third-party source accompanying this build

`native/` holds the exact source archives from which `scripts/build-helpers.sh` (in the program's source archive) built
the libraries and tools in `AirBattery.app/Contents/Resources/libimobiledevice`. The git archives carry their commit
ID (`git get-tar-commit-id`); pins are in `scripts/helpers/sources.lock`. `swift-packages/` holds the pinned Swift
package revisions.

The autotools used only to run the build (m4, autoconf, automake, libtool) are not included; the lock file pins
their official release tarballs.
