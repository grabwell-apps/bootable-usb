import Foundation

/// One Windows edition described in a Windows image's XML description (B-P1.11, B-P1.15).
public struct WindowsEdition: Equatable, Sendable, Codable {
    public var index: Int
    public var name: String
    public var editionID: String
    public var architecture: Int?   // 0 x86, 5 ARM, 9 x64, 12 ARM64 (Microsoft's processor architecture values)
    public var major: Int
    public var minor: Int
    public var build: Int
    public var languages: [String]

    public init(index: Int, name: String, editionID: String = "", architecture: Int? = nil, major: Int = 0, minor: Int = 0,
                build: Int = 0, languages: [String] = []) {
        self.index = index; self.name = name; self.editionID = editionID; self.architecture = architecture
        self.major = major; self.minor = minor; self.build = build; self.languages = languages
    }

    public var architectureName: String {
        switch architecture {
        case 0: return "x86"
        case 5: return "ARM"
        case 9: return "x64"
        case 12: return "ARM64"
        default: return L("unknown architecture")
        }
    }
    public var isServer: Bool { editionID.lowercased().contains("server") || name.lowercased().contains("server") }

    /// Windows version from the version numbers (10.0 with build 22000 or later is Windows 11; Server editions are
    /// named as Server, never as Windows 11).
    public var product: WindowsProduct {
        if isServer { return .server }
        switch (major, minor) {
        case (6, 1): return .windows7
        case (6, 2): return .windows8
        case (6, 3): return .windows81
        case (10, _): return build >= 22000 ? .windows11 : .windows10
        case (6, 0): return .vista
        default: return .unknown
        }
    }
}

public enum WindowsProduct: String, Sendable, Codable {
    case vista, windows7, windows8, windows81, windows10, windows11, server, unknown
    public var label: String {
        switch self {
        case .vista: return "Windows Vista"
        case .windows7: return "Windows 7"
        case .windows8: return "Windows 8"
        case .windows81: return "Windows 8.1"
        case .windows10: return "Windows 10"
        case .windows11: return "Windows 11"
        case .server: return "Windows Server"
        case .unknown: return L("Windows")
        }
    }
}

/// Reads the XML description of a WIM or ESD file (stored unpacked, UTF-16): editions, architecture, version.
/// Written from Microsoft's published WIM format paper; nothing is decompressed.
public enum WimInfo {
    /// `offset`: where the image starts inside a bigger file (an ISO), so no mount is needed.
    public static func editions(_ url: URL, offset: UInt64 = 0) throws -> [WindowsEdition] {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: offset)
        guard let h = try fh.read(upToCount: WimSplitter.headerSize), h.count == WimSplitter.headerSize,
              h.prefix(8) == Data("MSWIM\0\0\0".utf8) else { throw WimSplitter.WimError.notWim }
        let xml = WimSplitter.Resource(h, 72)
        guard xml.flags & 0x04 == 0, xml.storedSize > 2, xml.storedSize < 64 << 20 else {
            throw WimSplitter.WimError.damaged(L("the XML description is missing"))
        }
        try fh.seek(toOffset: offset + xml.offset)
        guard let raw = try fh.read(upToCount: Int(xml.storedSize)), raw.count == Int(xml.storedSize) else {
            throw WimSplitter.WimError.damaged(L("the XML description is cut short"))
        }
        return try parse(raw)
    }

    /// Parses the UTF-16LE XML (with or without its byte-order mark).
    public static func parse(_ raw: Data) throws -> [WindowsEdition] {
        var body = raw
        if body.starts(with: [0xFF, 0xFE]) { body = body.dropFirst(2) }
        guard let text = String(data: body, encoding: .utf16LittleEndian) else {
            throw WimSplitter.WimError.damaged(L("the XML description can't be read"))
        }
        let delegate = Collector()
        let parser = XMLParser(data: Data(text.utf8))
        parser.delegate = delegate
        guard parser.parse() || !delegate.editions.isEmpty else {
            throw WimSplitter.WimError.damaged(L("the XML description can't be read"))
        }
        return delegate.editions
    }

    final class Collector: NSObject, XMLParserDelegate {
        var editions: [WindowsEdition] = []
        var current: WindowsEdition?
        var path: [String] = []
        var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            path.append(name.uppercased())
            text = ""
            if path.last == "IMAGE", path.count == 2 {
                current = WindowsEdition(index: Int(attributes["INDEX"] ?? "") ?? editions.count + 1, name: "")
            }
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let p = path.joined(separator: "/")
            if current != nil {
                switch p {
                case "WIM/IMAGE/NAME": current!.name = value
                case "WIM/IMAGE/DISPLAYNAME": if current!.name.isEmpty { current!.name = value }
                case "WIM/IMAGE/WINDOWS/EDITIONID": current!.editionID = value
                case "WIM/IMAGE/WINDOWS/ARCH": current!.architecture = Int(value)
                case "WIM/IMAGE/WINDOWS/VERSION/MAJOR": current!.major = Int(value) ?? 0
                case "WIM/IMAGE/WINDOWS/VERSION/MINOR": current!.minor = Int(value) ?? 0
                case "WIM/IMAGE/WINDOWS/VERSION/BUILD": current!.build = Int(value) ?? 0
                case "WIM/IMAGE/WINDOWS/LANGUAGES/LANGUAGE": if !value.isEmpty { current!.languages.append(value) }
                case "WIM/IMAGE":
                    editions.append(current!); current = nil
                default: break
                }
            }
            path.removeLast()
            text = ""
        }
    }

    /// "Windows 11 (build 26100), x64, 11 editions" for the image panel.
    public static func summary(_ editions: [WindowsEdition]) -> String? {
        guard let first = editions.first else { return nil }
        let archs = Array(Set(editions.map(\.architectureName))).sorted().joined(separator: " + ")
        let product = first.product == .unknown ? first.name : first.product.label
        let build = first.build > 0 ? String(format: L(" (build %d)"), first.build) : ""
        let count = editions.count == 1 ? L("1 edition") : String(format: L("%d editions"), editions.count)
        return "\(product)\(build), \(archs), \(count)"
    }
}
