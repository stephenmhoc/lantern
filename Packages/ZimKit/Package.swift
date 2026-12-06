// swift-tools-version: 6.0
// SPDX-License-Identifier: GPL-3.0-or-later
// ZimKit: Lantern's library core (libzim, with Xapian) and its C API, plus `lantern-zim`, the Mac
// helper the bridge runs. Licensed GPL-3.0-or-later, as libzim and Xapian (GPL-2.0-or-later) allow.
import PackageDescription

let package = Package(
    name: "ZimKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "ZimCore", targets: ["ZimCore"]),
        .executable(name: "lantern-zim", targets: ["lantern-zim"]),
    ],
    targets: [
        // Built by scripts/fetch-libzim.sh: libzim (no mmap, no buffered headers), Xapian, ICU,
        // zstd and liblzma as one static library per platform.
        .binaryTarget(name: "Zim", path: "../../Vendor/libzim/Zim.xcframework"),
        // The C++ core and its C API (include/zimkit.h).
        .target(
            name: "ZimCore",
            dependencies: ["Zim"],
            linkerSettings: [.linkedLibrary("z"), .linkedLibrary("c++")]
        ),
        .executableTarget(name: "lantern-zim", dependencies: ["ZimCore"]),
    ],
    cxxLanguageStandard: .cxx17
)
