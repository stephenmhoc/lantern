#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds TailscaleKit.xcframework (device + simulator) from a pinned libtailscale into Vendor/.
# Needs Go (brew install go). Afterwards: xcodegen generate.
set -eu
COMMIT=dacde75057ff350e146505829beff446e6823966
# The stamp names the build too: -trimpath (no home paths in the binary) rebuilds an older one.
STAMP="$COMMIT trimpath"
cd "$(dirname "$0")/.."
[ -d Vendor/TailscaleKit.xcframework ] && [ "$(cat Vendor/.tailscale 2>/dev/null)" = "$STAMP" ] && exit 0
command -v go >/dev/null || { echo "Go is required: brew install go" >&2; exit 1; }
WORK=$(mktemp -d)
# A clone, retried, and never prompting; then GitHub's archive of the commit (CI's git was once
# refused for this public repo, twice: "could not read Username").
fetched=0
for attempt in 1 2 3; do
  rm -rf "$WORK/libtailscale"
  if GIT_TERMINAL_PROMPT=0 git -c credential.helper= -c http.https://github.com/.extraheader= \
       clone -q https://github.com/tailscale/libtailscale "$WORK/libtailscale" \
     && git -C "$WORK/libtailscale" checkout -q "$COMMIT"; then
    fetched=1; break
  fi
  sleep $((attempt * 5))
done
if [ "$fetched" = 0 ]; then
  echo "git clone failed; downloading the commit's archive" >&2
  rm -rf "$WORK/libtailscale" && mkdir -p "$WORK/libtailscale"
  curl -fsSL --retry 5 --retry-all-errors "https://codeload.github.com/tailscale/libtailscale/tar.gz/$COMMIT" \
    | tar -xz -C "$WORK/libtailscale" --strip-components 1
fi
GOFLAGS=-trimpath make -C "$WORK/libtailscale/swift" ios-fat
mkdir -p Vendor && rm -rf Vendor/TailscaleKit.xcframework
cp -R "$WORK/libtailscale/swift/build/Build/Products/Release-iphonefat/TailscaleKit.xcframework" Vendor/
echo "$STAMP" > Vendor/.tailscale
rm -rf "$WORK"
echo "Vendor/TailscaleKit.xcframework ready"
