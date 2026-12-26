#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Can this device's Gemmas use the library? Asks each question of library-questions.json in a chat
# of its own, through the app's wrapper and search, and prints what was looked up, what was read,
# the answer and a RESULT line. Run it after changing the search (Packages/ZimKit), the library's
# prompt or the packs.
#
#   scripts/device-library-eval.sh <folder of .zim files> [E2B|E4B …]     (default: both)
#
# The packs are LibraryPack.all's, from https://library.kiwix.org. The Gemmas and their drafters
# are read from Models/.
set -eu
[ $# -ge 1 ] || { sed -n '3,12p' "$0" >&2; exit 2; }
zims=$(cd "$1" && pwd); shift
cd "$(dirname "$0")/.."
[ $# -gt 0 ] || set -- E2B E4B
(cd Packages/ZimKit && swift build -c release --product lantern-zim) >&2
(cd Packages/LlamaKit && swift build -c release) >&2
for size in "$@"; do
  echo "== Gemma 4 $size"
  Packages/LlamaKit/.build/release/lantern-smoke "Models/gemma-4-$size-it-qat-UD-Q4_K_XL.gguf" --lazy --f16 \
    --draft "Models/mtp-gemma-4-$size-it.gguf" --library Packages/ZimKit/.build/release/lantern-zim \
    --zims "$zims" --questions scripts/library-questions.json --answers --warm 2>/dev/null
done
