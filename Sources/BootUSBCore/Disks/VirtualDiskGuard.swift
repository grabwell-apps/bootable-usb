import Foundation

/// The test-only guard (the user's rule of 30 Dec 2026): while developing and testing, a device may be written only if
/// it is one of our own disk images attached as a virtual disk. Two independent checks, made right before opening:
///  1. macOS describes the device as a disk image (`BusProtocol` "Disk Image", `VirtualOrPhysical` "Virtual"), and
///  2. `hdiutil info` maps the device to an image file inside the allowed test folder.
/// Anything else is refused with the reason.
public struct VirtualDiskGuard: Sendable {
    public let folder: URL

    public init(folder: URL) { self.folder = folder }

    /// Resolves symlinks (/tmp → /private/tmp) so a path can't slip past the folder check.
    /// The deepest existing ancestor goes through realpath(3); the rest is appended, so paths that don't exist yet
    /// (or no longer exist) still compare correctly.
    static func canonical(_ path: String) -> String {
        var head = URL(fileURLWithPath: path).standardizedFileURL.path
        var tail: [String] = []
        while head != "/" {
            if let r = realpath(head, nil) {
                defer { free(r) }
                return ([String(cString: r)] + tail.reversed()).joined(separator: "/")
            }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return "/" + tail.reversed().joined(separator: "/")
    }

    /// Returns the image file behind `bsdName` ("disk4" or "/dev/rdisk4"), or throws why the device isn't ours.
    @discardableResult
    public func check(_ device: String, system: DiskSystem) throws -> String {
        let whole = Self.wholeDiskName(device)
        guard let whole else { throw DiskSystemError.refused("not a disk device: \(device)") }
        let info = try system.info(whole)
        guard info["BusProtocol"] as? String == "Disk Image", info["VirtualOrPhysical"] as? String == "Virtual" else {
            throw DiskSystemError.refused("\(whole) is not a disk image")
        }
        guard let image = try system.attachedImages()[whole] else {
            throw DiskSystemError.refused("\(whole) is not an attached image")
        }
        let base = Self.canonical(folder.path)
        let path = Self.canonical(image)
        guard path.hasPrefix(base.hasSuffix("/") ? base : base + "/") else {
            throw DiskSystemError.refused("\(whole) belongs to an image outside the test folder: \(image)")
        }
        return image
    }

    /// "disk4", "/dev/disk4", "/dev/rdisk4", "disk4s1" → "disk4"; nil for anything else.
    public static func wholeDiskName(_ device: String) -> String? {
        var s = device
        if s.hasPrefix("/dev/") { s.removeFirst("/dev/".count) }
        if s.hasPrefix("rdisk") { s.removeFirst() }
        guard let r = s.range(of: #"^disk\d+"#, options: .regularExpression) else { return nil }
        let whole = String(s[r])
        let rest = s[r.upperBound...]
        guard rest.isEmpty || rest.range(of: #"^s\d+(s\d+)?$"#, options: .regularExpression) != nil else { return nil }
        return whole
    }
}
