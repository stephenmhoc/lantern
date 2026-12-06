#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Xcode build phase, Mac Catalyst only: puts what a Mac that serves needs into Lantern.app.
#
#   Contents/MacOS/lantern-bridge                          Bridge/ (Go), built here
#   Contents/MacOS/lantern-zim                             Packages/ZimKit (C++), the library's helper
#   Contents/Library/LaunchAgents/<bundle id>.bridge.plist the agent that runs it at login and
#                                                          while Lantern is closed (MacServer
#                                                          registers it with SMAppService)
#
# Both go in before the app is signed, so its signature seals them. A Debug build is another
# app (bundle ID ending in .dev): its agent gets a label, folder and port of its own.
set -e
export PATH="/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin:$PATH"
contents="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
bridge="$contents/MacOS/lantern-bridge"
label="$PRODUCT_BUNDLE_IDENTIFIER.bridge"
plist="$contents/Library/LaunchAgents/$label.plist"
mkdir -p "$contents/MacOS" "$contents/Library/LaunchAgents"

# Only Apple silicon serves, so only arm64 is built. Pure Go (tsnet included): about 21 MB.
(cd "$SRCROOT/Bridge" && CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -trimpath -ldflags "-s -w" -o "$bridge" .)
if [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  stamp=--timestamp=none; [ "$CONFIGURATION" = Release ] && stamp=--timestamp
  codesign --force --options runtime $stamp -i "$label" --sign "$EXPANDED_CODE_SIGN_IDENTITY" "$bridge"
fi

# --- lantern-zim: the library's helper, which the bridge runs as a child to read ZIMs
# (Packages/ZimKit: libzim with Xapian, from scripts/fetch-libzim.sh's pinned build; that's a
# no-op once built, about a minute from clean). Built outside Xcode's environment, so SwiftPM
# sees a plain macOS build, then stripped and signed with an identifier of its own.
zim="$contents/MacOS/lantern-zim"
env -i HOME="$HOME" PATH="/usr/bin:/bin:/usr/sbin:/sbin" DEVELOPER_DIR="${DEVELOPER_DIR:-}" \
  "$SRCROOT/scripts/fetch-libzim.sh" macos
zimbuild() {
  env -i HOME="$HOME" PATH="/usr/bin:/bin:/usr/sbin:/sbin" DEVELOPER_DIR="${DEVELOPER_DIR:-}" \
    xcrun swift build -c release --arch arm64 --package-path "$SRCROOT/Packages/ZimKit" --product lantern-zim "$@"
}
zimbuild
cp -f "$(zimbuild --show-bin-path)/lantern-zim" "$zim"
strip -x "$zim"
if [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime $stamp -i "$PRODUCT_BUNDLE_IDENTIFIER.zim" --sign "$EXPANDED_CODE_SIGN_IDENTITY" "$zim"
fi
# --- end lantern-zim

rm -f "$contents/Library/LaunchAgents/"*.plist
cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$label</string>
	<key>BundleProgram</key>
	<string>Contents/MacOS/lantern-bridge</string>
	<key>ProgramArguments</key>
	<array>
		<string>lantern-bridge</string>
		<string>serve</string>
	</array>
	<key>AssociatedBundleIdentifiers</key>
	<string>$PRODUCT_BUNDLE_IDENTIFIER</string>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<!-- Stopping, the bridge stops Splash and waits until it (its engine too) has exited: up to
	     20 s, then SIGKILL and the wait for its memory. launchd's default 20 s would cut that short. -->
	<key>ExitTimeOut</key>
	<integer>60</integer>
</dict>
</plist>
EOF
case "$PRODUCT_BUNDLE_IDENTIFIER" in
  *.dev)
    # The bridge's own folder is the installed Lantern's. A launchd plist can't say "~", and a
    # Debug build only runs on the Mac that built it, so this one names the folder outright.
    # It uses the Splash already serving on :8000 instead of starting a second model, unless
    # LANTERN_DEV_UPSTREAM=none: then it runs its own Splash on :11481 (switching, downloads).
    /usr/libexec/PlistBuddy -c "Add :EnvironmentVariables dict" \
      -c "Add :EnvironmentVariables:LANTERN_BRIDGE_DIR string $HOME/Library/Application Support/Lantern Dev/Bridge" "$plist"
    if [ "${LANTERN_DEV_UPSTREAM:-}" = none ]; then
      /usr/libexec/PlistBuddy -c "Add :EnvironmentVariables:LANTERN_SPLASH_PORT string 11481" "$plist"
      # LANTERN_DEV_SPLASH_BIN and LANTERN_DEV_BREW_BIN stand in for splash and brew (a path
      # that doesn't exist: a Mac without them).
      for v in SPLASH BREW; do
        eval "path=\${LANTERN_DEV_${v}_BIN:-}"
        if [ -n "$path" ]; then
          /usr/libexec/PlistBuddy -c "Add :EnvironmentVariables:LANTERN_${v}_BIN string $path" "$plist"
        fi
      done
    else
      /usr/libexec/PlistBuddy -c "Add :EnvironmentVariables:LANTERN_BRIDGE_UPSTREAM string ${LANTERN_DEV_UPSTREAM:-http://127.0.0.1:8000}" "$plist"
    fi
    ;;
esac
