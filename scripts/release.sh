#!/bin/bash
# Build, sign, package and notarize a Developer ID release of this modified AirBattery.
#
#   scripts/release.sh build         source archives -> universal Release build FROM the source archive -> sign -> verify
#   scripts/release.sh notarize-app  upload the signed app (zip) to Apple's notary service
#   scripts/release.sh dmg           require "Accepted", staple the app, build + sign the DMG, upload it
#   scripts/release.sh finish        require "Accepted", staple the DMG, verify, write checksums
#   scripts/release.sh candidate     signed but NOT notarized DMG for inspection (when Apple's service is unreachable)
#
# Settings come from the environment or from an untracked local-release.env in the checkout:
#   TEAM_ID        Apple Developer team that owns the Developer ID certificate
#   BUNDLE_PREFIX  bundle ids become <prefix>.AirBattery, .AirBattery.widget, .AirBatteryHelper, .abt
#   SIGN_ID        "Developer ID Application" identity (name or SHA-1) already in the keychain
#   ASC_PROFILE    stored `asc` credential profile (only for the notarize/dmg/finish stages)
#   VERSION / BUILD / LABEL  optional overrides
#
# Nothing here creates certificates or profiles, publishes downloads, or touches git history.
# Each stage refuses to overwrite earlier output; use a new LABEL for a new candidate.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# KEY=VALUE lines; a variable already set in the environment wins over the file.
if [ -f "$ROOT/local-release.env" ]; then
  while IFS='=' read -r key value; do
    case "$key" in TEAM_ID|BUNDLE_PREFIX|SIGN_ID|ASC_PROFILE|VERSION|BUILD|LABEL) [ -n "${!key:-}" ] || export "$key=$value" ;; esac
  done < "$ROOT/local-release.env"
fi
VERSION="${VERSION:-1.6.3}"
BUILD="${BUILD:-163.2}"
LABEL="${LABEL:-1.6.3-local.2}"
MIN_MACOS="13.0"   # history window needs 13; the helpers are built for 13 by scripts/build-helpers.sh
OUT="$ROOT/release-artifacts/$LABEL"
APP="$OUT/app/AirBattery.app"
DMG="$OUT/AirBattery-$LABEL-macOS.dmg"
SRC_NAME="AirBattery-$LABEL-source"
SRC_TAR="$OUT/$SRC_NAME.tar.gz"
TP_NAME="AirBattery-$LABEL-third-party-source"
TP_TAR="$OUT/$TP_NAME.tar.gz"

die() { echo "release: $*" >&2; exit 1; }
need() { for v in "$@"; do [ -n "${!v:-}" ] || die "set $v (environment or local-release.env)"; done; }
mktar() { # <output> <parent dir> <entry>   (no owner names, xattrs or AppleDouble files)
  COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata --uid 0 --gid 0 --uname root --gname wheel -czf "$1" -C "$2" "$3"
}
sign() { codesign --force --timestamp --options runtime --sign "$SIGN_ID" "$@"; }

# ---------------------------------------------------------------------------------------------------------------
HELPER_LOCK="$ROOT/scripts/helpers/sources.lock"
HELPER_LIBS="libplist libimobiledevice-glue libusbmuxd libimobiledevice openssl"
helper_archive() { # <name in sources.lock> -> file name in build/helpers/downloads
  awk -v n="$1" '$1==n{ if ($2=="git") print n "-" $4 ".tar.gz"; else { k=split($3,u,"/"); print u[k] } }' "$HELPER_LOCK"
}

check_provenance() { # <source tree>   the shipped helper binaries must be the ones build-helpers.sh recorded
  local src="$1" p="$1/AirBattery/libimobiledevice/PROVENANCE.txt"
  [ -f "$p" ] || die "no helper PROVENANCE.txt; run scripts/build-helpers.sh build && install"
  [ ! -e "$src/AirBattery/libimobiledevice/bin/comptest" ] || die "unlicensed comptest binary is present"
  grep -E '^[0-9a-f]{64}  (scripts|AirBattery)/' "$p" | ( cd "$src" && shasum -a 256 -c --quiet ) || die "helper sources differ from PROVENANCE.txt"
  grep -E '^[0-9a-f]{64}  (bin|lib)/' "$p" | ( cd "$src/AirBattery/libimobiledevice" && shasum -a 256 -c --quiet ) || die "helper binaries differ from PROVENANCE.txt"
  diff <(grep -v '^#' "$src/scripts/helpers/sources.lock") <(awk '/^## Sources/{f=1;next} /^$/{f=0} f' "$p") >/dev/null || die "sources.lock differs from PROVENANCE.txt"
}

fetch_third_party() { # <dir>
  local d="$1" n; mkdir -p "$d/archives"
  "$ROOT/scripts/build-helpers.sh" fetch >/dev/null     # verifies every pinned source
  for n in $HELPER_LIBS; do cp "$ROOT/build/helpers/downloads/$(helper_archive "$n")" "$d/archives/"; done
  curl -fsSL -m 120 https://raw.githubusercontent.com/kaunteya/InfoButton/master/LICENSE -o "$d/archives/InfoButton-LICENSE.txt"
}

write_notices() { # <third-party dir> <SwiftPM checkouts> <out file>
  local tp="$1" co="$2" out="$3" x="$1/extract" n
  for n in $HELPER_LIBS; do
    mkdir -p "$x/$n"; tar -xzf "$tp/archives/$(helper_archive "$n")" -C "$x/$n" --strip-components 1
  done
  {
    cat "$ROOT/release/NOTICES_HEADER.md"
    section() { printf '\n\n---\n\n## %s\n\n```\n' "$1"; cat "$2"; printf '\n```\n'; }
    section "Sparkle (MIT and bundled component licenses)" "$co/Sparkle/LICENSE"
    section "MultipeerKit" "$co/MultipeerKit/LICENSE"
    section "swift-argument-parser (Apache-2.0)" "$co/swift-argument-parser/LICENSE.txt"
    section "InfoButton" "$tp/archives/InfoButton-LICENSE.txt"
    section "libimobiledevice: GNU LGPL" "$x/libimobiledevice/COPYING.LESSER"
    section "libimobiledevice tools: GNU GPL" "$x/libimobiledevice/COPYING"
    section "libimobiledevice-glue" "$x/libimobiledevice-glue/COPYING"
    section "libusbmuxd" "$x/libusbmuxd/COPYING"
    section "libplist" "$x/libplist/COPYING.LESSER"
    section "OpenSSL (Apache-2.0)" "$x/openssl/LICENSE.txt"
  } > "$out"
}

verify_app() {
  local fail=0 f info arch minos
  note() { echo "FAIL $*"; fail=1; }
  echo "# Bundle verification: $LABEL (version $VERSION build $BUILD)"
  codesign --verify --deep --strict --verbose=1 "$APP" 2>&1 | sed "s|$OUT/||" || note "deep signature verification"
  echo; echo "## Mach-O files (team, runtime flag, timestamp, archs, min macOS)"
  while IFS= read -r -d '' f; do
    file -b "$f" | grep -q 'Mach-O' || continue
    local rel="${f#$APP/}"
    codesign --verify --strict "$f" 2>/dev/null || note "$rel: signature"
    info="$(codesign -dvv "$f" 2>&1)"
    grep -q "^TeamIdentifier=$TEAM_ID$" <<<"$info" || note "$rel: team"
    grep -q "^Authority=Developer ID Application:" <<<"$info" || note "$rel: not Developer ID"
    grep -q 'flags=0x[0-9a-f]*(.*runtime' <<<"$info" || note "$rel: hardened runtime missing"
    grep -q '^Timestamp=' <<<"$info" || note "$rel: no secure timestamp"
    codesign -d --entitlements - --xml "$f" 2>/dev/null | grep -q 'get-task-allow\|application-identifier' && note "$rel: development entitlement"
    local mins=""
    for arch in x86_64 arm64; do
      lipo "$f" -verify_arch "$arch" 2>/dev/null || note "$rel: missing $arch"
      minos="$(vtool -arch "$arch" -show-build "$f" 2>/dev/null | awk '$1=="minos"||$1=="version"{print $2; exit}')"
      mins="$mins $arch=$minos"
      awk -v m="$minos" -v max="$MIN_MACOS" 'BEGIN{exit !(m+0 <= max+0)}' || note "$rel: $arch needs macOS $minos"
      # every non-system dependency must resolve inside the bundle
      while read -r dep; do
        case "$dep" in
          /usr/lib/*|/System/*) ;;
          @executable_path/../lib/*) [ -f "$APP/Contents/Resources/libimobiledevice/lib/${dep##*/}" ] || note "$rel: unresolved $dep" ;;
          @rpath/Sparkle.framework/*) [ -e "$APP/Contents/Frameworks/${dep#@rpath/}" ] || note "$rel: unresolved $dep" ;;
          @rpath/libswift*) ;;
          *) note "$rel: unexpected dependency $dep" ;;
        esac
      done < <(otool -arch "$arch" -L "$f" | tail -n +2 | awk '{print $1}')
    done
    if strings -a "$f" | grep -qF -e "$HOME" -e "/Users/$(id -un)/" -e "$ROOT"; then note "$rel: contains a local home or checkout path"; fi
    echo "ok-checked $rel |$mins"
  done < <(find "$APP" -type f -print0)

  echo; echo "## Identifiers, versions and entitlements"
  local b id
  for b in "$APP" "$APP/Contents/PlugIns/AirBatteryWidgetExtension.appex" "$APP/Contents/Library/LoginItems/AirBatteryHelper.app"; do
    id="$(plutil -extract CFBundleIdentifier raw "$b/Contents/Info.plist")"
    echo "$id version=$(plutil -extract CFBundleShortVersionString raw "$b/Contents/Info.plist") build=$(plutil -extract CFBundleVersion raw "$b/Contents/Info.plist") minimum=$(plutil -extract LSMinimumSystemVersion raw "$b/Contents/Info.plist")"
    [[ "$id" == "$BUNDLE_PREFIX".* ]] || note "$id: unexpected bundle id"
    [ "$(plutil -extract CFBundleVersion raw "$b/Contents/Info.plist")" = "$BUILD" ] || note "$id: build number"
    codesign -d --entitlements - --xml "$b" 2>/dev/null | plutil -convert json -o - - 2>/dev/null || echo "(no entitlements)"; echo
  done
  plutil -extract SUFeedURL raw "$APP/Contents/Info.plist" >/dev/null 2>&1 && note "update feed present" || echo "no SUFeedURL (updater disabled)"
  plutil -extract SUPublicEDKey raw "$APP/Contents/Info.plist" >/dev/null 2>&1 && note "upstream update key present" || echo "no SUPublicEDKey"
  echo; echo "## Files that must not ship"
  local bad; bad="$(find "$APP" \( -name '*.sqlite*' -o -name '*.xcconfig' -o -name '*.env' -o -name '*.p8' -o -name '*.p12' -o -name '*.mobileprovision' -o -name 'embedded.provisionprofile' -o -name 'LOCAL_SETUP.md' -o -name '.DS_Store' \) | sed "s|$APP/||")"
  [ -z "$bad" ] && echo "none found" || note "unwanted files: $bad"
  while IFS= read -r -d '' f; do case "$(readlink "$f")" in /*) note "absolute symlink ${f#$APP/}";; esac; done < <(find "$APP" -type l -print0)
  echo; [ "$fail" = 0 ] && echo "VERIFICATION PASSED" || { echo "VERIFICATION FAILED"; return 1; }
}

stage_build() {
  need TEAM_ID BUNDLE_PREFIX SIGN_ID
  [ ! -e "$OUT" ] || die "$OUT already exists; choose a new LABEL"
  local work; work="$(mktemp -d /private/tmp/airbattery-release.XXXXXX)"
  mkdir -p "$OUT/app" "$OUT/logs" "$work/src/$SRC_NAME" "$work/$TP_NAME"

  echo "== source archive"
  local base; base="$(git -C "$ROOT" rev-parse HEAD)"
  while IFS= read -r -d '' f; do
    [ -e "$ROOT/$f" ] || continue
    mkdir -p "$work/src/$SRC_NAME/$(dirname "$f")"; cp -pP "$ROOT/$f" "$work/src/$SRC_NAME/$f"
  done < <(git -C "$ROOT" ls-files -z --cached --others --exclude-standard)
  (
    cd "$work/src/$SRC_NAME"
    {
      echo "# AirBattery $LABEL source manifest"
      echo "# upstream base commit: $base (https://github.com/lihaoyun6/AirBattery), plus uncommitted local modifications"
      echo "# sha256  path"
      find . -type f ! -name SOURCE_MANIFEST.sha256 -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256
    } > SOURCE_MANIFEST.sha256
  )
  check_provenance "$work/src/$SRC_NAME"
  mktar "$SRC_TAR" "$work/src" "$SRC_NAME"
  cp "$work/src/$SRC_NAME/SOURCE_MANIFEST.sha256" "$OUT/"

  echo "== build from the source archive"
  mkdir "$work/build"; tar -xzf "$SRC_TAR" -C "$work/build"
  cat > "$work/release.xcconfig" <<XC
DEV_ID_AirBattery = $BUNDLE_PREFIX.AirBattery
DEV_ID_AirBatteryWidgetExtension = $BUNDLE_PREFIX.AirBattery.widget
DEV_ID_AirBatteryHelper = $BUNDLE_PREFIX.AirBatteryHelper
DEV_ID_abt = $BUNDLE_PREFIX.abt
XC
  ( cd "$work/build/$SRC_NAME" && xcodebuild archive -project AirBattery.xcodeproj -scheme AirBattery -configuration Release \
      -destination 'generic/platform=macOS' -archivePath "$work/AirBattery.xcarchive" -derivedDataPath "$work/dd" \
      -onlyUsePackageVersionsFromResolvedFile -xcconfig "$work/release.xcconfig" \
      'PRODUCT_BUNDLE_IDENTIFIER=$(DEV_ID_$(TARGET_NAME))' DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Manual \
      CODE_SIGN_IDENTITY="$SIGN_ID" PROVISIONING_PROFILE_SPECIFIER= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
      ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS=--timestamp MACOSX_DEPLOYMENT_TARGET="$MIN_MACOS" \
      MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO ) \
      > "$OUT/logs/xcodebuild-archive.log" 2>&1 || { grep -E "error:|ARCHIVE" "$OUT/logs/xcodebuild-archive.log" | sort -u | head -30; die "archive failed"; }
  ditto "$work/AirBattery.xcarchive/Products/Applications/AirBattery.app" "$APP"
  ditto "$work/AirBattery.xcarchive" "$OUT/AirBattery.xcarchive"   # keeps dSYMs; not distributed

  echo "== third-party sources and notices"
  fetch_third_party "$work/tp"
  write_notices "$work/tp" "$work/dd/SourcePackages/checkouts" "$OUT/THIRD_PARTY_NOTICES.md"
  cp -R "$work/tp/archives" "$work/$TP_NAME/native"
  mkdir -p "$work/$TP_NAME/swift-packages"
  for p in MultipeerKit swift-argument-parser Sparkle; do
    git -C "$work/dd/SourcePackages/checkouts/$p" archive --format=tar.gz --prefix="$p/" HEAD -o "$work/$TP_NAME/swift-packages/$p-$(git -C "$work/dd/SourcePackages/checkouts/$p" rev-parse --short HEAD).tar.gz"
  done
  cp "$ROOT/release/THIRD_PARTY_SOURCE.md" "$work/$TP_NAME/README.md"
  ( cd "$work/$TP_NAME" && find . -type f ! -name SHA256SUMS -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 > SHA256SUMS )
  mktar "$TP_TAR" "$work" "$TP_NAME"
  cp "$ROOT/LICENSE" "$OUT/LICENSE.txt"
  cp "$ROOT/release/MODIFICATIONS.md" "$ROOT/release/RELEASE_NOTES.md" "$OUT/"
  cp "$OUT/LICENSE.txt" "$OUT/THIRD_PARTY_NOTICES.md" "$OUT/MODIFICATIONS.md" "$ROOT/release/Credits.rtf" "$APP/Contents/Resources/"

  echo "== sign inside-out with Developer ID"
  local r="$APP/Contents/Resources" sp="$APP/Contents/Frameworks/Sparkle.framework"
  for f in "$r"/libimobiledevice/lib/*.dylib "$r"/libimobiledevice/bin/*; do
    if file -b "$f" | grep -q Mach-O; then sign "$f"; fi
  done
  sign --identifier "$BUNDLE_PREFIX.abt" "$r/abt"        # no entitlements: drops Xcode's application-identifier
  sign "$sp/Versions/B/XPCServices/Installer.xpc"
  sign --preserve-metadata=entitlements "$sp/Versions/B/XPCServices/Downloader.xpc"
  sign "$sp/Versions/B/Autoupdate"
  sign "$sp/Versions/B/Updater.app"
  sign "$sp"
  local s="$work/build/$SRC_NAME"
  sign --entitlements "$s/AirBatteryHelper/AirBatteryHelper.entitlements" "$APP/Contents/Library/LoginItems/AirBatteryHelper.app"
  sign --entitlements "$s/widget/widget.entitlements" "$APP/Contents/PlugIns/AirBatteryWidgetExtension.appex"
  sign "$APP"                                              # main app: unsandboxed, no entitlements

  echo "== verify"
  verify_app > "$OUT/verification.txt" 2>&1 || { grep FAIL "$OUT/verification.txt"; die "verification failed (see $OUT/verification.txt)"; }
  echo "work directory (safe to delete): $work"
  echo "built: $APP"
}

# ---------------------------------------------------------------------------------------------------------------
submit() { # <file> <json out>   (the result file only exists after a successful upload, so a failed one can be retried)
  asc notarization submit --profile "$ASC_PROFILE" --file "$1" --output json > "$2.partial"
  mv "$2.partial" "$2"; cat "$2"; echo
}
submission_id() { python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1])); d=d.get("data",d); print(d.get("id") or d.get("submissionId"))' "$1"; }
require_accepted() { # <submit json> <name>
  local id; id="$(submission_id "$1")"
  asc notarization status --profile "$ASC_PROFILE" --id "$id" --output json > "$OUT/logs/notary-$2-status.json"
  cat "$OUT/logs/notary-$2-status.json"; echo
  grep -q '"Accepted"' "$OUT/logs/notary-$2-status.json" || die "$2 submission $id is not Accepted yet"
  asc notarization log --profile "$ASC_PROFILE" --id "$id" --output json > "$OUT/logs/notary-$2-log-url.json" || true
}

stage_notarize_app() {
  need ASC_PROFILE
  [ -d "$APP" ] || die "run build first"
  local zip="$OUT/logs/AirBattery-$LABEL-app-for-notary.zip"
  [ ! -e "$OUT/logs/notary-app-submit.json" ] || die "app already submitted"
  ditto -c -k --keepParent "$APP" "$zip"
  submit "$zip" "$OUT/logs/notary-app-submit.json"
}

make_dmg() { # <dmg path> [extra file to put at the top level]
  local root; root="$(mktemp -d /private/tmp/airbattery-dmg.XXXXXX)"
  ditto "$APP" "$root/AirBattery.app"; ln -s /Applications "$root/Applications"
  cp "$OUT/LICENSE.txt" "$OUT/THIRD_PARTY_NOTICES.md" "$OUT/MODIFICATIONS.md" "$OUT/RELEASE_NOTES.md" "$root/"
  [ -z "${2:-}" ] || cp "$2" "$root/"
  mkdir "$root/Source"; cp "$SRC_TAR" "$TP_TAR" "$root/Source/"
  hdiutil create -quiet -volname "AirBattery $LABEL" -srcfolder "$root" -fs HFS+ -format UDZO "$1"
  codesign --timestamp --sign "$SIGN_ID" "$1"
}

inspect_dmg() { # <dmg path>   mounts read-only without opening a Finder window
  local mnt ok=0; mnt="$(mktemp -d /private/tmp/airbattery-mnt.XXXXXX)"
  echo "## image integrity and signature"
  hdiutil verify -quiet "$1" && echo "hdiutil verify ok"
  codesign --verify --strict "$1" && echo "disk image signature ok"
  hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mnt" "$1"
  echo "## app inside the disk image"
  codesign --verify --deep --strict "$mnt/AirBattery.app" && echo "codesign ok" || ok=1
  spctl -a -vv -t exec "$mnt/AirBattery.app" 2>&1 | sed "s|$mnt/||" || ok=1
  xcrun stapler validate "$mnt/AirBattery.app" 2>&1 | sed "s|$mnt/||" || ok=1
  echo "## contents"; ( cd "$mnt" && find . -maxdepth 2 ! -path './AirBattery.app/*' | LC_ALL=C sort )
  cmp "$mnt/Source/$SRC_NAME.tar.gz" "$SRC_TAR" && cmp "$mnt/Source/$TP_NAME.tar.gz" "$TP_TAR" && echo "embedded source archives match"
  hdiutil detach -quiet "$mnt"
  return $ok
}

checksums() { # <dmg path>
  ( cd "$OUT" && shasum -a 256 "$(basename "$1")" "$(basename "$SRC_TAR")" "$(basename "$TP_TAR")" RELEASE_NOTES.md THIRD_PARTY_NOTICES.md LICENSE.txt MODIFICATIONS.md SOURCE_MANIFEST.sha256 > SHA256SUMS )
  cat "$OUT/SHA256SUMS"
}

stage_dmg() {
  need ASC_PROFILE SIGN_ID
  [ ! -e "$DMG" ] || die "$DMG already exists"
  require_accepted "$OUT/logs/notary-app-submit.json" app
  xcrun stapler staple "$APP"; xcrun stapler validate "$APP"
  make_dmg "$DMG"
  submit "$DMG" "$OUT/logs/notary-dmg-submit.json"
}

stage_finish() {
  need ASC_PROFILE TEAM_ID
  require_accepted "$OUT/logs/notary-dmg-submit.json" dmg
  xcrun stapler staple "$DMG"
  {
    echo "# Notarization and Gatekeeper checks: $LABEL"
    echo "## stapler"; xcrun stapler validate "$DMG"
    echo "## spctl (disk image)"; spctl -a -vv -t open --context context:primary-signature "$DMG" 2>&1 | sed "s|$OUT/||"
    inspect_dmg "$DMG"
  } 2>&1 | tee "$OUT/notarization-verification.txt"
  checksums "$DMG"
}

stage_candidate() {
  need SIGN_ID
  [ -d "$APP" ] || die "run build first"
  local dmg="$OUT/AirBattery-$LABEL-macOS-NOT-NOTARIZED.dmg" note="$OUT/NOT-NOTARIZED.txt"
  [ ! -e "$dmg" ] || die "$dmg already exists"
  echo "This candidate is signed with Developer ID but Apple has NOT notarized it. Gatekeeper rejects it on other Macs. Do not distribute." > "$note"
  make_dmg "$dmg" "$note"
  { echo "# Candidate checks (not notarized; Gatekeeper rejection is expected): $LABEL"; inspect_dmg "$dmg" || true; } > "$OUT/candidate-verification.txt" 2>&1
  cat "$OUT/candidate-verification.txt"
  checksums "$dmg"
}

case "${1:-}" in
  build) stage_build ;;
  notarize-app) stage_notarize_app ;;
  dmg) stage_dmg ;;
  finish) stage_finish ;;
  candidate) stage_candidate ;;
  verify) need TEAM_ID BUNDLE_PREFIX; verify_app ;;
  *) sed -n 2,19p "$0"; exit 2 ;;
esac
