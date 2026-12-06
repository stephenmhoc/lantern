#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# The GitHub release body for a version: where to get it, then what changed
# (release-notes/<version>.md). Both release workflows publish it, whichever finishes first
# creating the release and the other bringing it up to date.
#
#   scripts/release-notes.sh <version> [testflight link]      # Markdown, to stdout
#   scripts/release-notes.sh --changes <version>              # only what changed
#
# REPO (owner/name) is where the DMG is: RELEASES_REPO, else GITHUB_REPOSITORY.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "${1:-}" = "--changes" ]; then
  VERSION=${2:?version}
  NOTES="release-notes/$VERSION.md"
  if [ -f "$NOTES" ]; then cat "$NOTES"; else echo "Lantern $VERSION."; fi
  exit 0
fi

VERSION=${1:?version}
TESTFLIGHT=${2:-}
REPO=${RELEASES_REPO:-${GITHUB_REPOSITORY:-stephenmhoc/lantern}}
DMG="https://github.com/$REPO/releases/download/v$VERSION/Lantern-$VERSION.dmg"

echo "## Download"
echo
echo "- **Mac** (macOS 15.1 or later): [Lantern-$VERSION.dmg]($DMG). Open it and drag Lantern to Applications; it updates itself from then on."
if [ -n "$TESTFLIGHT" ]; then
  echo "- **iPhone and iPad** (iOS 18.1 or later): [join the TestFlight beta]($TESTFLIGHT), then install Lantern from TestFlight."
else
  echo "- **iPhone and iPad** (iOS 18.1 or later): through TestFlight, by invitation."
fi
echo
echo "## What's new"
echo
"$0" --changes "$VERSION"
echo
echo "## Source"
echo
echo "Lantern is free software under the GNU GPL 3.0 or later. This release's complete source, with its build scripts: [v$VERSION](https://github.com/$REPO/tree/v$VERSION) ([zip](https://github.com/$REPO/archive/refs/tags/v$VERSION.zip)). Third-party licences: [THIRD_PARTY_NOTICES.md](https://github.com/$REPO/blob/v$VERSION/THIRD_PARTY_NOTICES.md)."
