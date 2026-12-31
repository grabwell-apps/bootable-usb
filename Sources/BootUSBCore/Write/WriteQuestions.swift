import Foundation

/// One question before writing. The safe answer (Cancel) is always the default button (B-P3.24).
public struct WriteQuestion: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable { case warning, erase }
    public var id: String
    public var kind: Kind
    public var title: String
    public var message: String
    public var confirmLabel: String
    /// When set, the confirm button stays off until the user types exactly this (B-P3.21).
    public var typed: String? = nil
}

/// The questions to ask before a raw write, in order: every warning first, the erase confirmation last, nothing
/// after it. Refusals never get here: refused drives can't be selected.
public enum WriteQuestions {
    public static func make(image: URL, facts: ImageFacts?, drives: [DiskInfo], badges: [String: [DriveBadge]],
                            mode: WriteMode = .raw, label: String? = nil, setup: WindowsSetupOptions? = nil,
                            size: (UInt64) -> String = { formatBytes($0) }) -> [WriteQuestion] {
        var out: [WriteQuestion] = []
        if let missing = facts?.missingBytes {
            out.append(WriteQuestion(id: "truncated", kind: .warning, title: L("The image looks cut short"),
                message: String(format: L("The ISO says it is %@ but the file holds only %@ (%@ missing). The download probably stopped early: compare its checksum with the one on the download page. Continue anyway?"),
                                size(facts!.declaredSize!), size(facts!.fileSize), size(missing)),
                confirmLabel: L("Continue")))
        }
        if mode == .raw, let facts, facts.isISO, !facts.hasPartitionTable {
            out.append(WriteQuestion(id: "iso-not-hybrid", kind: .warning, title: L("This ISO may not start a computer"),
                message: L("The image has no boot record, so a drive written byte for byte from it usually won't start a computer. Windows installers and many older Linux ISOs need the file-copy mode instead. Write it byte for byte anyway?"),
                confirmLabel: L("Write Anyway")))
        }
        for d in drives {
            let b = badges[d.bsdName] ?? []
            if b.contains(.externalHardDrive) || b.contains(.large) {
                out.append(WriteQuestion(id: "big-\(d.bsdName)", kind: .warning,
                    title: String(format: L("%@ looks like a hard drive or a large disk"), d.displayName),
                    message: String(format: L("It holds %@. Hard drives and large disks are often backup or data drives, not USB sticks. Make sure this is the drive you mean to erase."), size(d.size)),
                    confirmLabel: L("It's the Right Drive")))
            }
            let named = d.volumes.filter { $0.name?.isEmpty == false }
            if named.count > 1 {
                out.append(WriteQuestion(id: "volumes-\(d.bsdName)", kind: .warning,
                    title: String(format: L("%@ has several volumes"), d.displayName),
                    message: String(format: L("All of them will be erased: %@."), named.compactMap(\.name).joined(separator: ", ")),
                    confirmLabel: L("Continue")))
            }
        }
        if mode == .windows, let setup, setup.silentInstall {
            out.append(WriteQuestion(id: "silent", kind: .warning, title: L("This drive will erase a PC with no questions"),
                message: L("Windows will install by itself onto the first disk of any PC started from this drive, erasing that disk without asking. Keep the drive away from other computers, unplug the PC's other disks first, and label the drive. Make a silent installer?"),
                confirmLabel: L("Make a Silent Installer")))
        }
        let list = drives.map { "• \($0.displayName) (\(size($0.size)), \($0.bsdName))" }.joined(separator: "\n")
        let title = drives.count == 1 ? String(format: L("Erase %@ and write the image?"), drives[0].displayName)
                                      : String(format: L("Erase %d drives and write the image?"), drives.count)
        var message = String(format: L("Everything on these drives will be lost:\n%@\n\nImage: %@"), list, image.lastPathComponent)
        if mode == .fileCopy || mode == .windows, let label {
            message += "\n" + String(format: L("The drives will be erased as FAT32 named %@ and the ISO's files copied onto them."), label)
        }
        if mode == .macInstaller, let m = facts?.macInstaller {
            message += "\n" + String(format: L("The drive will be erased as Mac OS Extended, and Apple's createinstallmedia will make it an installer for %@."), m.systemName)
        }
        if mode == .windows, let setup, setup.anyOn {
            message += "\n\n" + L("Windows setup options (answer file autounattend.xml on the drive):") + "\n"
                + setup.lines.map { "• " + $0 }.joined(separator: "\n")
        }
        out.append(WriteQuestion(id: "erase", kind: .erase, title: title,
            message: message,
            confirmLabel: drives.count == 1 ? L("Erase and Write") : String(format: L("Erase %d Drives and Write"), drives.count)))
        return out
    }

    /// The questions before a drive tool: the same drive warnings, then one confirmation that says what will happen
    /// and, for slow jobs, about how long it takes (B-P11.5). Saving to an image changes no drive and asks nothing.
    public static func forTool(_ tool: DriveToolJob, drives: [DiskInfo], badges: [String: [DriveBadge]],
                               size: (UInt64) -> String = { formatBytes($0) }) -> [WriteQuestion] {
        guard !tool.tool.onlyReads else { return [] }
        var out = WriteQuestions.make(image: URL(fileURLWithPath: "/"), facts: nil, drives: drives, badges: badges, size: size)
            .filter { $0.kind == .warning }
        let list = drives.map { "• \($0.displayName) (\(size($0.size)), \($0.bsdName))" }.joined(separator: "\n")
        let what: String
        switch tool.tool {
        case .clone:
            what = String(format: L("Every byte of %@ will be copied onto them."), tool.source?.name ?? "?")
        case .capacityCheck:
            what = L("They will be filled with test data and read back, then given one empty volume.")
        default:
            what = tool.summaryLines.dropFirst().joined(separator: "\n")
        }
        var message = String(format: L("Everything on these drives will be lost:\n%@\n\n%@"), list, what)
        let longest = drives.map { tool.estimatedSeconds(driveSize: $0.size) }.max() ?? 0
        if longest >= 120 {
            message += "\n\n" + String(format: L("This takes a long time: about %@ per drive at a typical USB stick's speed. The progress bar keeps moving; you can cancel at any time."), formatDuration(longest))
        }
        let title = drives.count == 1 ? String(format: L("%@: erase %@?"), tool.tool.title, drives[0].displayName)
                                      : String(format: L("%@: erase %d drives?"), tool.tool.title, drives.count)
        out.append(WriteQuestion(id: "erase", kind: .erase, title: title, message: message, confirmLabel: L("Erase")))
        return out
    }
}

/// Our own short list of images that need something particular (B-P6.9). Matched on the ISO's volume name or the
/// file name; the advice is general knowledge from each project's own install instructions.
public enum KnownImages {
    static let rawOnly: [(String, String)] = [
        ("proxmox", "Proxmox VE"), ("truenas", "TrueNAS"), ("opnsense", "OPNsense"), ("pfsense", "pfSense"),
        ("chromeos", "ChromeOS Flex"), ("esxi", "VMware ESXi"),
    ]

    /// A note for the image, or nil. `mode` is what the user picked.
    public static func note(fileName: String, facts: ImageFacts, mode: WriteMode) -> String? {
        let hay = (fileName + " " + (facts.volumeLabel ?? "")).lowercased()
        if cannotStart(facts) {
            return L("This ISO has neither a boot record nor UEFI start files (EFI/BOOT), so the drive won't start a computer. It is written byte for byte, as a copy of the disc.")
        }
        if mode == .fileCopy, let hit = rawOnly.first(where: { hay.contains($0.0) }) {
            return String(format: L("%@ only starts from a drive written byte for byte."), hit.1)
        }
        if mode == .fileCopy, facts.isISO, !FATLabel.make(from: facts.volumeLabel).exact, let name = facts.volumeLabel, !name.isEmpty {
            return String(format: L("The ISO's name (%@) doesn't fit a FAT32 drive name; some distributions look for it when starting. If the drive doesn't start, write it byte for byte."), name)
        }
        if mode == .fileCopy {
            return L("Copied files start UEFI computers only. Older PCs without UEFI need the byte-for-byte mode.")
        }
        if mode == .windows {
            return L("The drive starts PCs in UEFI mode (all PCs made for Windows 8 or later). Older BIOS-only PCs aren't supported.")
        }
        return nil
    }

    /// The mode to suggest: byte for byte for hybrid ISOs and disk images (they start UEFI and older PCs alike),
    /// file copy for ISOs that can't start when written byte for byte.
    public static func suggestedMode(_ facts: ImageFacts) -> WriteMode {
        if facts.format == .macInstallerApp { return .macInstaller }
        if facts.isWindows { return .windows }
        return facts.format == .raw && facts.isISO && !facts.hasPartitionTable && facts.fileCopyCanStart ? .fileCopy : .raw
    }

    /// Both modes make sense only for plain, non-Windows ISOs (Windows ISOs only start when their files are copied)
    /// whose files can start a computer (walkthrough 31 Dec: an ISO without EFI/BOOT was offered file copy, then refused).
    public static func offersFileCopy(_ facts: ImageFacts) -> Bool {
        facts.format == .raw && facts.isISO && !facts.isWindows && facts.fileCopyCanStart
    }

    /// An ISO that starts a computer neither way: no boot record for byte for byte, no UEFI files for copying.
    public static func cannotStart(_ facts: ImageFacts) -> Bool {
        facts.format == .raw && facts.isISO && !facts.isWindows && !facts.hasPartitionTable && facts.hasEFIBoot == false
    }

    /// What happens to the Windows image, in one line for the window.
    public static func windowsSummary(_ facts: ImageFacts, size: (UInt64) -> String = { formatBytes($0) }) -> String? {
        guard let n = facts.windowsImageSize else { return nil }
        let what = WimInfo.summary(facts.windowsEditions).map { $0 + ". " } ?? ""
        return what + windowsSize(facts, n, size)
    }

    static func windowsSize(_ facts: ImageFacts, _ n: UInt64, _ size: (UInt64) -> String) -> String {
        if n <= ISOTree.fat32Limit { return String(format: L("Windows installer: its files are copied to a FAT32 drive (install image %@)."), size(n)) }
        if facts.windowsImageIsESD {
            return String(format: L("Windows installer whose ESD image (%@) is too big for FAT32 and can't be split."), size(n))
        }
        let parts = Int((n + WimSplitter.defaultPartSize - 1) / WimSplitter.defaultPartSize)
        return String(format: L("Windows installer: install.wim (%@) is over 4 GB, so it is split into %d parts (install.swm …), as Microsoft documents."), size(n), parts)
    }
}
