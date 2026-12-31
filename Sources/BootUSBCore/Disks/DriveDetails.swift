import Foundation
import IOKit

/// Extra facts about a drive's hardware, read from the IORegistry above its disk (B-P2.10). All optional: card
/// readers and some bridges report little.
public struct DriveDetails: Equatable, Sendable {
    public var vendorID: Int?
    public var productID: Int?
    public var serial: String?
    public var vendorName: String?
    public var productName: String?
    /// Link speed in Mbit/s (480 = USB 2, 5000 = USB 3 Gen 1, 10000 = Gen 2…).
    public var linkMbps: Int?

    public init(vendorID: Int? = nil, productID: Int? = nil, serial: String? = nil, vendorName: String? = nil,
                productName: String? = nil, linkMbps: Int? = nil) {
        self.vendorID = vendorID; self.productID = productID; self.serial = serial
        self.vendorName = vendorName; self.productName = productName; self.linkMbps = linkMbps
    }

    /// "USB 2 (480 Mbit/s)", "USB 3 (5 Gbit/s)"…
    public var speedText: String? {
        guard let m = linkMbps else { return nil }
        let gen = m <= 12 ? "USB 1" : m <= 480 ? "USB 2" : "USB 3"
        return m >= 1000 ? "\(gen) (\(m / 1000) Gbit/s)" : "\(gen) (\(m) Mbit/s)"
    }

    /// Plain note when a fast stick runs at USB 2 speed (writing will be slow): shown only when we know both.
    public var slowLinkNote: String? {
        guard let m = linkMbps, m <= 480 else { return nil }
        return L("Connected at USB 2 speed: writing will be slower. A USB 3 port (often blue, or marked SS) is faster.")
    }

    /// Reads the details for a whole disk ("disk4"). Read-only IORegistry lookups; nil when nothing is found.
    public static func read(_ bsdName: String) -> DriveDetails? {
        guard let match = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        func up(_ key: String) -> Any? {
            IORegistryEntrySearchCFProperty(media, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
        }
        var d = DriveDetails()
        d.vendorID = (up("idVendor") as? NSNumber)?.intValue
        d.productID = (up("idProduct") as? NSNumber)?.intValue
        d.serial = (up("USB Serial Number") as? String ?? up("kUSBSerialNumberString") as? String)?
            .trimmingCharacters(in: .whitespaces)
        d.vendorName = up("USB Vendor Name") as? String ?? up("kUSBVendorString") as? String
        d.productName = up("USB Product Name") as? String ?? up("kUSBProductString") as? String
        if let speed = (up("UsbLinkSpeed") as? NSNumber)?.int64Value, speed > 0 {
            d.linkMbps = Int(speed / 1_000_000)
        } else if let code = (up("Device Speed") as? NSNumber)?.intValue {
            // Older property: 0 low, 1 full, 2 high, 3 super, 4 super+
            d.linkMbps = [0: 1, 1: 12, 2: 480, 3: 5000, 4: 10000][code]
        }
        return d == DriveDetails() ? nil : d
    }
}
