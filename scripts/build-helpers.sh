#!/bin/bash
# Rebuild the device helper binaries AirBattery bundles, from pinned source.
#
#   scripts/build-helpers.sh build     fetch pinned sources, build into build/helpers/out (repository untouched)
#   scripts/build-helpers.sh install   copy build/helpers/out into AirBattery/libimobiledevice and write PROVENANCE.txt
#
# Needs Xcode command line tools, make, perl and pkg-config. Autotools (m4, autoconf, automake, libtool) are built
# from pinned tarballs into a temporary prefix; nothing is installed on the system. Pins: scripts/helpers/sources.lock.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCK="$ROOT/scripts/helpers/sources.lock"
CACHE="$ROOT/build/helpers/downloads"
OUT="$ROOT/build/helpers/out"
DEST="$ROOT/AirBattery/libimobiledevice"
MIN_MACOS="13.0"
PREFIX="/opt/airbattery-helpers"       # never created on the system: everything goes through DESTDIR
ARCHS="-arch arm64 -arch x86_64"
JOBS="$(sysctl -n hw.ncpu)"

die() { echo "build-helpers: $*" >&2; exit 1; }
field() { awk -v n="$1" -v i="$2" '$1==n{print $i}' "$LOCK"; }
LIBS="libplist-2.0.4 libimobiledevice-glue-1.0.0 libusbmuxd-2.0.6 libimobiledevice-1.0.6 libssl.3 libcrypto.3"
TOOLS="idevice_id ideviceinfo idevicesyslog wificonnection watchbattery"

source_file() { # <name> -> cached archive path
  if [ "$(field "$1" 2)" = git ]; then echo "$CACHE/$1-$(field "$1" 4).tar.gz"; else echo "$CACHE/$(basename "$(field "$1" 3)")"; fi
}

fetch() {
  mkdir -p "$CACHE"
  local name kind url pin file
  while read -r name kind url pin _; do
    case "$name" in \#*|'') continue ;; esac
    file="$(source_file "$name")"
    if [ "$kind" = git ]; then
      if [ ! -f "$file" ]; then
        local g; g="$(mktemp -d /private/tmp/airbattery-git.XXXXXX)"
        git -C "$g" init -q
        git -C "$g" fetch -q --depth 1 "$url" "$pin"
        [ "$(git -C "$g" rev-parse FETCH_HEAD)" = "$pin" ] || die "$name: fetched commit does not match pin"
        git -C "$g" archive --format=tar.gz --prefix="$name/" FETCH_HEAD -o "$file"
      fi
      [ "$(gzip -dc "$file" | git get-tar-commit-id)" = "$pin" ] || die "$name: cached archive is not commit $pin"
    else
      [ -f "$file" ] || curl -fsSL --retry 2 -m 600 "$url" -o "$file"
      echo "$pin  $file" | shasum -a 256 -c --quiet || die "$name: checksum mismatch"
    fi
    echo "source ok: $name"
  done < "$LOCK"
}

unpack() { # <name> <dir>
  mkdir -p "$2"; tar -xf "$(source_file "$1")" -C "$2" --strip-components 1
}

build() {
  fetch
  [ ! -e "$OUT" ] || die "$OUT exists; move it away first"
  local W; W="$(mktemp -d /private/tmp/airbattery-helpers.XXXXXX)"
  local TOOLP="$W/tools" STAGE="$W/stage" LOG="$W/log"; mkdir -p "$LOG" "$STAGE"
  echo "work directory: $W"
  run() { local log="$LOG/$1.log"; shift; "$@" >>"$log" 2>&1 || { tail -30 "$log"; die "step failed, see $log"; }; }

  export PATH="$TOOLP/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  local PKGCONFIG; PKGCONFIG="$(PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" command -v pkg-config)" || die "pkg-config not found"
  local PKGM4; PKGM4="$(dirname "$PKGCONFIG")/../share/aclocal/pkg.m4"
  [ -f "$PKGM4" ] || die "pkg.m4 not found next to pkg-config"

  for t in m4 autoconf automake libtool; do
    echo "== tool $t"
    unpack "$t" "$W/src/$t"
    ( cd "$W/src/$t" && run "tool-$t" ./configure --prefix="$TOOLP" && run "tool-$t" make -j"$JOBS" && run "tool-$t" make install )
  done
  mkdir -p "$TOOLP/share/aclocal"; cp "$PKGM4" "$TOOLP/share/aclocal/"

  echo "== OpenSSL $(field openssl 5)"
  local arch
  for arch in arm64 x86_64; do
    unpack openssl "$W/src/openssl-$arch"
    # no config files, engines or loadable modules: nothing is read from disk at run time
    ( cd "$W/src/openssl-$arch" \
      && run "openssl-$arch" ./Configure "darwin64-$arch-cc" shared no-tests no-module no-engine no-autoload-config \
           --prefix="$PREFIX" --libdir=lib --openssldir="$PREFIX/ssl" "-mmacosx-version-min=$MIN_MACOS" \
      && run "openssl-$arch" make -j"$JOBS" build_libs \
      && run "openssl-$arch" make install_dev DESTDIR="$W/openssl-$arch" )
  done
  ditto "$W/openssl-arm64" "$STAGE"
  for l in libssl.3.dylib libcrypto.3.dylib; do
    lipo -create "$W/openssl-arm64$PREFIX/lib/$l" "$W/openssl-x86_64$PREFIX/lib/$l" -output "$STAGE$PREFIX/lib/$l"
  done

  export CC=clang CXX=clang++
  export CFLAGS="-O2 $ARCHS -mmacosx-version-min=$MIN_MACOS -Werror=unguarded-availability-new -ffile-prefix-map=$W=."
  export CXXFLAGS="$CFLAGS"
  export LDFLAGS="$ARCHS -mmacosx-version-min=$MIN_MACOS"
  export PKG_CONFIG="$PKGCONFIG" PKG_CONFIG_LIBDIR="$STAGE$PREFIX/lib/pkgconfig" PKG_CONFIG_SYSROOT_DIR="$STAGE"
  unset PKG_CONFIG_PATH || true
  for p in libplist libimobiledevice-glue libusbmuxd libimobiledevice; do
    echo "== $p $(field "$p" 5)"
    unpack "$p" "$W/src/$p"
    ( cd "$W/src/$p" && export RELEASE_VERSION="$(field "$p" 5)" \
      && run "$p" autoreconf -fi \
      && run "$p" ./configure --prefix="$PREFIX" --enable-shared --disable-static --disable-dependency-tracking --without-cython \
      && run "$p" make -j"$JOBS" \
      && run "$p" make install DESTDIR="$STAGE" )
    rm -f "$STAGE$PREFIX"/lib/*.la     # .la files would point the next link at the (absent) final prefix
  done

  echo "== wificonnection, watchbattery"
  local inc="-I$STAGE$PREFIX/include" lib="-L$STAGE$PREFIX/lib -limobiledevice-1.0 -lplist-2.0"
  # shellcheck disable=SC2086
  run wificonnection clang $CFLAGS $inc -DPACKAGE_VERSION="\"$(field libimobiledevice 5)\"" "$DEST/bin/wificonnection.c" $LDFLAGS $lib -o "$STAGE$PREFIX/bin/wificonnection"
  # shellcheck disable=SC2086
  run watchbattery clang $CFLAGS -Wall -Wextra -Werror $inc "$ROOT/scripts/helpers/watchbattery.c" $LDFLAGS $lib -o "$STAGE$PREFIX/bin/watchbattery"

  echo "== relocate, strip, ad-hoc sign"
  mkdir -p "$W/out/bin" "$W/out/lib"
  for l in $LIBS; do cp -L "$STAGE$PREFIX/lib/$l.dylib" "$W/out/lib/$l.dylib"; chmod u+w "$W/out/lib/$l.dylib"; done
  for t in $TOOLS; do cp "$STAGE$PREFIX/bin/$t" "$W/out/bin/$t"; done
  local f dep
  for f in "$W"/out/lib/*.dylib "$W"/out/bin/*; do
    case "$f" in *.dylib) install_name_tool -id "@executable_path/../lib/$(basename "$f")" "$f" 2>/dev/null ;; esac
    for dep in $(otool -L "$f" | awk -v p="$PREFIX/lib/" 'index($1,p)==1{print $1}' | sort -u); do
      install_name_tool -change "$dep" "@executable_path/../lib/$(basename "$dep")" "$f" 2>/dev/null
    done
    strip -x "$f" 2>/dev/null
    codesign --force --sign - "$f" 2>/dev/null
  done

  echo "== check"
  local fail=0 m
  for f in "$W"/out/lib/*.dylib "$W"/out/bin/*; do
    for arch in arm64 x86_64; do
      lipo "$f" -verify_arch "$arch" || { echo "FAIL $f: missing $arch"; fail=1; }
      m="$(vtool -arch "$arch" -show-build "$f" | awk '$1=="minos"||$1=="version"{print $2; exit}')"
      [ "$m" = "$MIN_MACOS" ] || { echo "FAIL $f $arch: minimum macOS $m"; fail=1; }
      if otool -arch "$arch" -L "$f" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/|@executable_path/\.\./lib/)'; then echo "FAIL $f: dependency above"; fail=1; fi
    done
    if strings -a "$f" | grep -qF -e "$HOME" -e "$ROOT"; then echo "FAIL $f: contains a local path"; fail=1; fi
  done
  [ "$fail" = 0 ] || die "checks failed"
  "$W/out/bin/ideviceinfo" --version; "$W/out/bin/idevice_id" --version; "$W/out/bin/idevicesyslog" --version
  mkdir -p "$(dirname "$OUT")"; ditto "$W/out" "$OUT"
  { echo "toolchain: $(clang --version | head -1); macOS SDK $(xcrun --show-sdk-version); built $(date -u +%Y-%m-%dT%H:%M:%SZ)"; } > "$OUT/toolchain.txt"
  echo "helpers built in $OUT (work directory $W is safe to delete)"
}

install_out() {
  [ -d "$OUT/bin" ] || die "run build first"
  for t in $TOOLS; do install -m 755 "$OUT/bin/$t" "$DEST/bin/$t"; done
  for l in $LIBS; do install -m 755 "$OUT/lib/$l.dylib" "$DEST/lib/$l.dylib"; done
  rm -f "$DEST/bin/comptest"   # upstream binary with no licensed source; replaced by watchbattery
  {
    echo "Helper binaries in this folder were built from source by scripts/build-helpers.sh."
    cat "$OUT/toolchain.txt"
    echo; echo "## Sources (name, kind, url, pin, version)"; grep -v '^#' "$LOCK"
    echo; echo "## Other sources (sha256)"
    ( cd "$ROOT" && shasum -a 256 scripts/helpers/watchbattery.c AirBattery/libimobiledevice/bin/wificonnection.c scripts/build-helpers.sh )
    echo; echo "## Binaries as installed (sha256, ad-hoc signed; release signing changes these)"
    ( cd "$DEST" && for t in $TOOLS; do shasum -a 256 "bin/$t"; done; for l in $LIBS; do shasum -a 256 "lib/$l.dylib"; done )
  } > "$DEST/PROVENANCE.txt"
  echo "installed into $DEST"
}

case "${1:-}" in
  fetch) fetch ;;
  build) build ;;
  install) install_out ;;
  *) sed -n 2,9p "$0"; exit 2 ;;
esac
