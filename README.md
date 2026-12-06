# Lantern

An assistant that keeps working when the internet or the power is out. Lantern answers on your
iPhone or iPad with a Gemma model that runs on the device, or through your own Mac, at home or
away over Tailscale. Your chats sync through your own iCloud. Nothing needs a server of ours.

- **iPhone and iPad** (iOS 18.1 or later): Gemma 4 E2B or E4B on the device, or the paired Mac.
- **Mac** (Mac Catalyst, macOS 15.1 or later): the same app. A Mac with Apple silicon serves a
  larger model to itself and to your other devices through Lantern's bridge (`Bridge/`).

Get it: the Mac app from [Releases](https://github.com/stephenmhoc/lantern/releases); iPhone and
iPad through TestFlight (the link is in each release).

## Building

You need Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and Go.

```sh
scripts/fetch-llama.sh      # the pinned llama.cpp xcframework into Vendor/
scripts/fetch-tailscale.sh  # TailscaleKit, built from a pinned libtailscale
scripts/fetch-libzim.sh all # libzim and Xapian, built from pinned sources (the library)
xcodegen generate
open Lantern.xcodeproj
```

Signing uses your own team: set `DEVELOPMENT_TEAM` in `project.yml`, and change the bundle ID and
iCloud container if you want to run it beside the released app. `CLAUDE.md` describes the design,
the checks (`lantern-smoke`, `scripts/e2e.sh`, `scripts/bridge-e2e.sh`) and the release process.

## Licence

Lantern is free software, under the [GNU General Public License, version 3 or any later
version](LICENSE) (GPL-3.0-or-later). It comes with no warranty. The third-party software in its
builds, and their licences, are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Every release's source is the tag it was built from (`v<version>`), with the scripts above.

The GPL covers the code, not the name or the icon: "Lantern" and its icon identify this project's
builds. A fork that ships to others should use a name and icon of its own.

## Contributing

Issues are welcome. Lantern is deliberately small, so please open an issue before a pull request
for anything beyond a fix.
