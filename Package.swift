// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "GrabwellBootUSB",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MacApp", targets: ["MacApp"]),
        .executable(name: "Writer", targets: ["Writer"]),
    ],
    targets: [
        // The Mac's own zlib (zlib licence) and libbz2 (BSD): reading .gz, .zip and .bz2 images.
        .systemLibrary(name: "CSysCompression", path: "Sources/CSysCompression"),
        // Zstandard 1.6 decoder only (BSD-3, chosen from its BSD/GPLv2 dual licence): reading .zst images.
        .target(name: "CZstd", path: "Vendor/zstd", exclude: ["LICENSE", "zstd.h", "zstd_errors.h"],
                sources: ["common", "decompress"], publicHeadersPath: "include",
                cSettings: [.define("ZSTD_DISABLE_ASM"), .define("ZSTD_LEGACY_SUPPORT", to: "0"),
                            .define("XXH_NAMESPACE", to: "ZSTD_"), .headerSearchPath("common"),
                            .unsafeFlags(["-w"])]),
        // Everything that can be tested without a screen or a real disk: drive descriptions and the rules that
        // decide which drives may be written, the virtual-disk guard, image reading, writing and verifying,
        // settings, logs.
        .target(name: "BootUSBCore", dependencies: ["CSysCompression", "CZstd"],
                linkerSettings: [.linkedFramework("DiskArbitration"), .linkedFramework("IOKit"),
                                 .linkedLibrary("compression")]),
        .testTarget(name: "BootUSBCoreTests", dependencies: ["BootUSBCore"]),
        // The short-lived writer: one job, handed over by the app, re-checks every drive, writes, verifies, exits.
        // Started directly in test mode (virtual disks are the user's own) and through the macOS admin dialog for
        // real drives (D3).
        .executableTarget(name: "Writer", dependencies: ["BootUSBCore"]),
        // The app.
        .executableTarget(name: "MacApp", dependencies: ["BootUSBCore"]),
    ]
)
