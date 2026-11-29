# Release notes

One file per version, `<version>.md` (for example `2.0.2.md`): what changed, in a few short
bullets a user would care about. Tag `v<version>` after committing it.

Both release workflows publish the same GitHub release body from it
(`scripts/release-notes.sh`): a Download section first (the Mac's DMG, the TestFlight link for
iPhone and iPad), then this file under "What's new". The same text goes to TestFlight's
"What to Test" and to the Mac's update window (Sparkle).
