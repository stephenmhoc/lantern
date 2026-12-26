#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds Lantern's own pinned libzim, with Xapian and its dependencies, as one static library per
# platform, into Vendor/libzim/ (gitignored, like llama.cpp):
#
#   Vendor/libzim/<platform>/include/zim/…    libzim's public headers
#   Vendor/libzim/<platform>/lib/libzimall.a  libzim + Xapian + ICU + zstd + liblzma, merged
#   Vendor/libzim/Zim.xcframework             every platform built so far (for SwiftPM)
#
#   scripts/fetch-libzim.sh [macos] [ios] [iossim]     (default: macos; "all" builds the three)
#
# Why our own build and not Kiwix's xcframework: libzim is built with USE_MMAP=false AND
# USE_BUFFER_HEADER=false, so nothing of a ZIM is ever mapped (a drive pulled mid-read is an error,
# never a SIGBUS) and the header indexes aren't copied into memory at open (~1 GB for Wikipedia and
# Stack Overflow together). Read-only (without_writer), no libkiwix, curl or microhttpd.
#
# Reproducible: every source is pinned by version and SHA-256, the build tools too (pkgconf from
# source; meson and ninja as pinned wheels in a private venv run by the system's Python), archives
# are written with ZERO_AR_DATE and source paths mapped away. A platform is rebuilt only when this
# script's pins or flags change (Vendor/libzim/<platform>/.stamp). Downloads are kept in
# Vendor/libzim/downloads. A clean build is about 50 s a platform on an M5 Ultra (30 cores; ~340
# CPU-seconds each, ICU and Xapian most of it), so expect a few minutes on GitHub's 3-core macOS
# runners; CI can cache Vendor/libzim keyed on this file's hash. Output: 23 MB a platform.
#
# Licences: libzim and Xapian GPL-2.0-or-later (Lantern is GPL-3.0-or-later), ICU Unicode-DFS-2016,
# zstd BSD, liblzma 0BSD.
set -eu

LIBZIM=9.8.2;   LIBZIM_SHA=81e7772e0d49956bfc9d721d4ad9801c9169f2c49276cdd7b7cdca9b8ef41a46
XAPIAN=1.4.33;  XAPIAN_SHA=615d97f14a598e415047b1337eae9cacaeed4a7601a8d20663b514e01a0ae119
ICU=73_2;       ICU_SHA=818a80712ed3caacd9b652305e01afc7fa167e6f2e94996da44b90c2ab604ce1
                ICU_DATA_SHA=ca1ee076163b438461e484421a7679fc33a64cd0a54f9d4b401893fa1eb42701
ZSTD=1.5.7;     ZSTD_SHA=eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3
XZ=5.8.2;       XZ_SHA=890966ec3f5d5cc151077879e157c0593500a522f413ac50ba26d22a9a145214
PKGCONF=2.5.1;  PKGCONF_SHA=cd05c9589b9f86ecf044c10a2269822bc9eb001eced2582cfffd658b0a50c243
MESON=1.11.0;   MESON_SHA=9774eb62bbf2cb8043aa3feb771c09b510d112c0c382221e29aea7453ecce753
MESON_URL=https://files.pythonhosted.org/packages/08/84/1ae2022a3562ac011c80c090e387a07e189d077b01fe58a266759b8fc2ff/meson-1.11.0-py3-none-any.whl
NINJA=1.13.2;   NINJA_SHA=fd82e26c0706ad4ab88e5fdd26f3fab0a987a90f810160f6c322e752c6af298b
NINJA_URL=https://files.pythonhosted.org/packages/b5/b8/90a9518f2264637084d6199bc20c2f3fb97fefc4c474d277720150c3bd6d/ninja-1.13.2-py3-none-macosx_10_9_universal2.whl
MACOS_MIN=15.0
IOS_MIN=18.0

cd "$(dirname "$0")/.."
ROOT=$PWD/Vendor/libzim
DL=$ROOT/downloads
TOOLS=$ROOT/tools
JOBS=$(sysctl -n hw.ncpu)
export ZERO_AR_DATE=1
# Everything this script builds with, hashed: a change rebuilds every platform.
CONFIG=$(shasum -a 256 "$0" | cut -c1-16)

platforms=${*:-macos}
[ "$platforms" = all ] && platforms="macos ios iossim"

log() { printf 'fetch-libzim: %s\n' "$*" >&2; }

fetch() { # url sha [name]
  name=${3:-$(basename "$1")}
  if [ ! -f "$DL/$name" ] || ! echo "$2  $DL/$name" | shasum -a 256 -c - >/dev/null 2>&1; then
    mkdir -p "$DL"
    log "downloading $name"
    curl -sSfL --retry 3 -o "$DL/$name.part" "$1"
    echo "$2  $DL/$name.part" | shasum -a 256 -c - >/dev/null || { log "checksum mismatch: $name"; exit 1; }
    mv "$DL/$name.part" "$DL/$name"
  fi
}

fetch_all() {
  fetch "https://download.openzim.org/release/libzim/libzim-$LIBZIM.tar.xz" $LIBZIM_SHA
  fetch "https://oligarchy.co.uk/xapian/$XAPIAN/xapian-core-$XAPIAN.tar.xz" $XAPIAN_SHA
  icu_tag=release-$(echo $ICU | tr _ -)
  fetch "https://github.com/unicode-org/icu/releases/download/$icu_tag/icu4c-$ICU-src.tgz" $ICU_SHA
  fetch "https://github.com/unicode-org/icu/releases/download/$icu_tag/icu4c-$ICU-data.zip" $ICU_DATA_SHA
  fetch "https://github.com/facebook/zstd/releases/download/v$ZSTD/zstd-$ZSTD.tar.gz" $ZSTD_SHA
  fetch "https://github.com/tukaani-project/xz/releases/download/v$XZ/xz-$XZ.tar.xz" $XZ_SHA
  fetch "https://distfiles.ariadne.space/pkgconf/pkgconf-$PKGCONF.tar.xz" $PKGCONF_SHA
  fetch "$MESON_URL" $MESON_SHA
  fetch "$NINJA_URL" $NINJA_SHA
}

# The build tools, once: pkgconf (meson finds the dependencies through it), meson and ninja.
tools() {
  [ -f "$TOOLS/.stamp" ] && [ "$(cat "$TOOLS/.stamp")" = "$CONFIG" ] && return
  log "building the tools (pkgconf $PKGCONF, meson $MESON, ninja $NINJA)"
  rm -rf "$TOOLS" && mkdir -p "$TOOLS/src"
  tar -xf "$DL/pkgconf-$PKGCONF.tar.xz" -C "$TOOLS/src"
  (cd "$TOOLS/src/pkgconf-$PKGCONF" && env -u SDKROOT ./configure --prefix="$TOOLS" --disable-shared -q \
    && make -s -j"$JOBS" && make -s install) >"$TOOLS/pkgconf.log" 2>&1 || { tail -20 "$TOOLS/pkgconf.log"; exit 1; }
  /usr/bin/python3 -m venv "$TOOLS/venv"
  "$TOOLS/venv/bin/pip" install -q --no-index --no-deps --disable-pip-version-check \
    "$DL/$(basename "$MESON_URL")" "$DL/$(basename "$NINJA_URL")"
  rm -rf "$TOOLS/src"
  echo "$CONFIG" >"$TOOLS/.stamp"
}

# The compiler for a platform: sets SDK, TRIPLE and the flags.
setup() {
  case $1 in
    macos)  sdk=macosx;          TRIPLE=arm64-apple-macos$MACOS_MIN ;;
    ios)    sdk=iphoneos;        TRIPLE=arm64-apple-ios$IOS_MIN ;;
    iossim) sdk=iphonesimulator; TRIPLE=arm64-apple-ios$IOS_MIN-simulator ;;
    *) log "unknown platform $1 (macos, ios, iossim)"; exit 1 ;;
  esac
  SDK=$(xcrun --sdk $sdk --show-sdk-path)
  CC=$(xcrun --sdk $sdk -f clang)
  CXX=$(xcrun --sdk $sdk -f clang++)
  AR=$(xcrun --sdk $sdk -f ar)
  RANLIB=$(xcrun --sdk $sdk -f ranlib)
  FLAGS="-target $TRIPLE -isysroot $SDK -O2 -ffile-prefix-map=$WORK=. -fvisibility-inlines-hidden"
  export CC CXX AR RANLIB
  export CFLAGS="$FLAGS" CXXFLAGS="$FLAGS" LDFLAGS="-target $TRIPLE -isysroot $SDK"
  export PATH="$TOOLS/venv/bin:$PATH"
  export PKG_CONFIG="$TOOLS/bin/pkgconf" PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig" PKG_CONFIG_PATH=
  unset SDKROOT MACOSX_DEPLOYMENT_TARGET IPHONEOS_DEPLOYMENT_TARGET 2>/dev/null || true
}

cross_file() { # the meson cross file for the current platform
  system=darwin; [ "$1" = macos ] || system=ios
  cat >"$WORK/cross.ini" <<EOF
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$AR'
ranlib = '$RANLIB'
strip = '$(xcrun -f strip)'
pkg-config = '$TOOLS/bin/pkgconf'

[built-in options]
c_args = [$(for f in $FLAGS; do printf "'%s', " "$f"; done)]
cpp_args = [$(for f in $FLAGS; do printf "'%s', " "$f"; done)]
c_link_args = ['-target', '$TRIPLE', '-isysroot', '$SDK']
cpp_link_args = ['-target', '$TRIPLE', '-isysroot', '$SDK']

[host_machine]
system = '$system'
subsystem = '$( [ "$1" = macos ] && echo macos || { [ "$1" = ios ] && echo ios || echo ios-simulator; } )'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
EOF
}

run() { # name dir command…: runs it, its output to a log, the log's end shown on failure
  name=$1; dir=$2; shift 2
  (cd "$dir" && "$@") >>"$WORK/$name.log" 2>&1 || { log "$name failed, from $WORK/$name.log:"; tail -30 "$WORK/$name.log" >&2; exit 1; }
}

meson_build() { # name srcdir [options…]
  name=$1; src=$2; shift 2
  run "$name" "$src" "$TOOLS/venv/bin/meson" setup "$WORK/build-$name" --cross-file "$WORK/cross.ini" \
    --prefix "$PREFIX" --libdir lib --buildtype release --default-library static -Db_ndebug=true "$@"
  run "$name" "$src" "$TOOLS/venv/bin/ninja" -C "$WORK/build-$name" -j "$JOBS" install
}

ICU_FILTER='{
  "strategy": "additive",
  "featureFilters": {
    "brkitr_tree": "include", "brkitr_rules": "include", "brkitr_dictionaries": "include",
    "cnvalias": "include", "lang_tree": "include", "locales_tree": "include", "translit": "include",
    "uemoji": "include", "ulayout": "include",
    "misc": { "includelist": ["likelySubtags", "metadata"] }
  }
}'

build() {
  plat=$1
  OUT=$ROOT/$plat
  if [ -f "$OUT/.stamp" ] && [ "$(cat "$OUT/.stamp")" = "$CONFIG" ] && [ -f "$OUT/lib/libzimall.a" ]; then
    log "$plat is up to date"; return
  fi
  WORK=$ROOT/work/$plat
  PREFIX=$WORK/prefix
  rm -rf "$WORK" "$OUT" && mkdir -p "$WORK/src" "$PREFIX"
  setup "$plat"
  cross_file "$plat"
  start=$(date +%s)
  for f in "libzim-$LIBZIM.tar.xz" "xapian-core-$XAPIAN.tar.xz" "icu4c-$ICU-src.tgz" "zstd-$ZSTD.tar.gz" "xz-$XZ.tar.xz"; do
    tar -xf "$DL/$f" -C "$WORK/src"
  done
  # The Mac is built natively (this Mac is arm64, as GitHub's macOS runners are); iOS is a cross
  # build, which configure only sees as one when host and build differ: hence arm-apple-darwin.
  configure="--prefix=$PREFIX --enable-static --disable-shared"
  [ "$plat" = macos ] || configure="$configure --host=arm-apple-darwin --build=aarch64-apple-darwin"

  log "$plat: zstd $ZSTD"
  meson_build zstd "$WORK/src/zstd-$ZSTD/build/meson" -Dbin_programs=false -Dbin_contrib=false -Dbin_tests=false

  log "$plat: xz $XZ"
  run xz "$WORK/src/xz-$XZ" ./configure $configure --disable-xz --disable-xzdec --disable-lzmadec \
    --disable-lzmainfo --disable-lzma-links --disable-scripts --disable-doc --disable-nls
  run xz "$WORK/src/xz-$XZ" make -j"$JOBS" install

  log "$plat: ICU $ICU (filtered data, as kiwix-build)"
  icu=$WORK/src/icu/source
  rm -rf "$icu/data" && (cd "$icu" && unzip -q "$DL/icu4c-$ICU-data.zip")
  echo "$ICU_FILTER" >"$WORK/icu-filter.json"
  icu_opts="--disable-samples --disable-tests --disable-extras --disable-dyload --disable-icuio --disable-layoutex --with-data-packaging=static"
  if [ "$plat" = macos ]; then
    mkdir -p "$WORK/build-icu"
    run icu "$WORK/build-icu" env ICU_DATA_FILTER_FILE="$WORK/icu-filter.json" "$icu/configure" $configure $icu_opts
  else
    # Cross: ICU's data tools run from the Mac's own build tree, which must exist.
    host=$ROOT/work/macos/build-icu
    [ -x "$host/bin/icupkg" ] || { log "build macos first: ICU for $plat needs its tools"; exit 1; }
    mkdir -p "$WORK/build-icu"
    run icu "$WORK/build-icu" env ICU_DATA_FILTER_FILE="$WORK/icu-filter.json" "$icu/configure" $configure $icu_opts \
      --with-cross-build="$host" --disable-tools
  fi
  run icu "$WORK/build-icu" make -j"$JOBS"
  run icu "$WORK/build-icu" make install

  log "$plat: Xapian $XAPIAN"
  run xapian "$WORK/src/xapian-core-$XAPIAN" env CXXFLAGS="$CXXFLAGS -I$PREFIX/include" LDFLAGS="$LDFLAGS -L$PREFIX/lib" \
    ./configure $configure --disable-sse --disable-backend-chert --disable-backend-remote --disable-documentation
  run xapian "$WORK/src/xapian-core-$XAPIAN" make -j"$JOBS" install

  log "$plat: libzim $LIBZIM (USE_MMAP=false, USE_BUFFER_HEADER=false)"
  meson_build libzim "$WORK/src/libzim-$LIBZIM" -Dwith_xapian=true -DUSE_MMAP=false -DUSE_BUFFER_HEADER=false \
    -Dwithout_writer=true -Dstatic-linkage=true -Dexamples=false -Dtests=false -Ddoc=false -Dwerror=false
  # The two options must have reached the code: neither may be defined in its config.h.
  if grep -qE '^#define (ENABLE_USE_MMAP|ENABLE_USE_BUFFER_HEADER)' "$WORK/build-libzim/src/config.h"; then
    log "libzim was configured with mmap or buffered headers"; exit 1
  fi

  mkdir -p "$OUT/lib" "$OUT/include"
  cp -R "$PREFIX/include/zim" "$OUT/include/"
  libtool -static -no_warning_for_no_symbols -o "$OUT/lib/libzimall.a" \
    "$PREFIX/lib/libzim.a" "$PREFIX/lib/libxapian.a" "$PREFIX/lib/libicui18n.a" "$PREFIX/lib/libicuuc.a" \
    "$PREFIX/lib/libicudata.a" "$PREFIX/lib/libzstd.a" "$PREFIX/lib/liblzma.a"
  cat >"$OUT/VERSIONS" <<EOF
libzim $LIBZIM (USE_MMAP=false USE_BUFFER_HEADER=false without_writer) $TRIPLE
xapian-core $XAPIAN
icu4c $ICU (kiwix-build's data filter)
zstd $ZSTD
xz $XZ
EOF
  echo "$CONFIG" >"$OUT/.stamp"
  # The Mac's ICU build tree serves the cross builds; the rest of the work goes.
  if [ "$plat" = macos ]; then find "$WORK" -mindepth 1 -maxdepth 1 ! -name build-icu -exec rm -rf {} +; else rm -rf "$WORK"; fi
  log "$plat built in $(( $(date +%s) - start )) s: $(du -h "$OUT/lib/libzimall.a" | cut -f1) $OUT/lib/libzimall.a"
}

xcframework() {
  args=""
  for p in macos ios iossim; do
    [ -f "$ROOT/$p/lib/libzimall.a" ] && args="$args -library $ROOT/$p/lib/libzimall.a -headers $ROOT/$p/include"
  done
  # Left alone unless a platform is newer: the Mac's build runs this script each time, and an iOS
  # build beside it reads the framework.
  stale=; [ -d "$ROOT/Zim.xcframework" ] || stale=1
  for stamp in "$ROOT"/*/.stamp; do [ "$stamp" -nt "$ROOT/Zim.xcframework/Info.plist" ] && stale=1; done
  [ -n "$stale" ] || return 0
  rm -rf "$ROOT/Zim-new.xcframework"
  xcodebuild -create-xcframework $args -output "$ROOT/Zim-new.xcframework" >/dev/null
  rm -rf "$ROOT/Zim.xcframework"
  mv "$ROOT/Zim-new.xcframework" "$ROOT/Zim.xcframework"
}

fetch_all
tools
for p in $platforms; do
  case $p in macos) ;; *) [ -f "$ROOT/work/macos/build-icu/bin/icupkg" ] || build macos ;; esac
  build "$p"
done
xcframework
