import AppKit
import BootUSBCore

// `--selftest` runs the off-screen self-test and exits: no window, no password prompt, no real disk, no network,
// no saved settings (scratch preferences domain, recording disk gateway).
if CommandLine.arguments.contains("--selftest") {
    exit(SelfTest.run())
}

if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    let folder = CommandLine.arguments[i + 1]
    exit(MainActor.assumeIsolated { Snapshot.run(folder: folder) })
}

// `--list-drives` (and anything else starting with "--" that isn't a launch option) is the command line: read-only.
if CommandLine.arguments.dropFirst().contains(where: { ["--list-drives", "--help", "-h"].contains($0) }) {
    let (status, text) = CommandLineTool.run(Array(CommandLine.arguments.dropFirst()))
    print(text)
    exit(status)
}

BootUSBApp.main()
