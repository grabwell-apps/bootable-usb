import Foundation

/// Windows setup options (decision D7, B-P5.13–5.15, B-P5.19, B-P5.28): our own answer file, written from
/// Microsoft's published unattend reference, placed as autounattend.xml at the drive's root (Windows Setup looks
/// there on removable drives). These settings may stop working when Microsoft changes Windows Setup.
public struct WindowsSetupOptions: Codable, Equatable, Sendable {
    /// Windows 11: no TPM 2.0, Secure Boot or 4 GB RAM checks.
    public var removeHardwareChecks = false
    /// A local account instead of a Microsoft account.
    public var localAccount = false
    public var userName = ""
    /// Region, keyboard and time zone like this Mac.
    public var regionLikeThisMac = false
    public var skipPrivacyQuestions = false
    /// No automatic BitLocker device encryption.
    public var noAutomaticEncryption = false
    /// Erase the first disk of the PC and install with no questions (guarded, B-P3.20).
    public var silentInstall = false
    public var silentEdition: Int? = nil

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        removeHardwareChecks = (try? c.decode(Bool.self, forKey: .removeHardwareChecks)) ?? false
        localAccount = (try? c.decode(Bool.self, forKey: .localAccount)) ?? false
        userName = (try? c.decode(String.self, forKey: .userName)) ?? ""
        regionLikeThisMac = (try? c.decode(Bool.self, forKey: .regionLikeThisMac)) ?? false
        skipPrivacyQuestions = (try? c.decode(Bool.self, forKey: .skipPrivacyQuestions)) ?? false
        noAutomaticEncryption = (try? c.decode(Bool.self, forKey: .noAutomaticEncryption)) ?? false
        silentInstall = (try? c.decode(Bool.self, forKey: .silentInstall)) ?? false
        silentEdition = try? c.decode(Int.self, forKey: .silentEdition)
    }

    public var count: Int {
        [removeHardwareChecks, localAccount, regionLikeThisMac, skipPrivacyQuestions, noAutomaticEncryption, silentInstall]
            .filter { $0 }.count
    }
    public var anyOn: Bool { count > 0 }
    /// The silent install may only be chosen with the three options that answer Setup's own questions.
    public var silentAllowed: Bool { localAccount && regionLikeThisMac && skipPrivacyQuestions }

    /// What applies to a given image: hardware checks only matter for Windows 11; nothing for Server or older.
    public func applicable(to editions: [WindowsEdition]) -> WindowsSetupOptions {
        var o = self
        let avail = WindowsSetup.availability(editions)
        if !avail.offered { return WindowsSetupOptions() }
        if !avail.hardwareChecks { o.removeHardwareChecks = false }
        if !o.silentAllowed { o.silentInstall = false }
        if !o.silentInstall { o.silentEdition = nil }
        return o
    }

    /// One line per option, for the erase question and the log.
    public var lines: [String] {
        var l: [String] = []
        if removeHardwareChecks { l.append(L("No TPM, Secure Boot or RAM checks")) }
        if localAccount { l.append(String(format: L("Local account \u{201C}%@\u{201D} instead of a Microsoft account"), userName)) }
        if regionLikeThisMac { l.append(L("Region, keyboard and time zone like this Mac")) }
        if skipPrivacyQuestions { l.append(L("No privacy questions")) }
        if noAutomaticEncryption { l.append(L("No automatic BitLocker encryption")) }
        if silentInstall { l.append(L("SILENT INSTALL: erases the first disk of the PC with no questions")) }
        return l
    }
}

/// Region values for Windows, from this Mac's settings.
public struct WindowsRegion: Codable, Equatable, Sendable {
    public var locale: String       // "en-US": used for region, keyboard and formats
    public var timeZone: String?    // Windows time zone name, when known
}

public enum WindowsSetup {
    public static let answerFileName = "autounattend.xml"
    /// The label of a silent installer, so it isn't mistaken for a normal one (B-P3.20; 11 characters at most).
    public static let silentLabel = "SILENT_WIN"

    /// Options are for Windows 10 and 11 installers; hardware checks exist only in Windows 11.
    public static func availability(_ editions: [WindowsEdition]) -> (offered: Bool, hardwareChecks: Bool, reason: String?) {
        guard let first = editions.first else {
            return (true, true, L("The editions in this image couldn't be read; the options are written anyway."))
        }
        switch first.product {
        case .windows11: return (true, true, nil)
        case .windows10: return (true, false, L("Windows 10 has no TPM or Secure Boot checks to remove."))
        case .server: return (false, false, L("These options are for Windows 10 and 11, not Windows Server."))
        case .unknown: return (true, true, L("The Windows version in this image couldn't be read; the options are written anyway."))
        default: return (false, false, String(format: L("These options are for Windows 10 and 11, not %@."), first.product.label))
        }
    }

    /// An answer file the ISO already brings (B-P5.28): then the image's own answers are left alone.
    public static func existingAnswerFile(in tree: ISOTree) -> String? {
        let known = ["autounattend.xml", "sources/$oem$/$$/panther/unattend.xml"]
        return tree.files.first { known.contains($0.path.lowercased()) }?.path
    }

    /// nil when valid; otherwise the reason (never dropped silently).
    public static func userNameProblem(_ name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { return L("Type a user name for the local account.") }
        if n.count > 20 { return L("The user name can be at most 20 characters.") }
        let forbidden = Set("\"/\\[]:;|=,+*?<>@%")
        if n.contains(where: { forbidden.contains($0) || $0.isNewline }) {
            return L("The user name can't contain \" / \\ [ ] : ; | = , + * ? < > @ %.")
        }
        if n.allSatisfy({ $0 == "." || $0 == " " }) { return L("The user name can't be only dots and spaces.") }
        let reserved = ["administrator", "guest", "defaultaccount", "system", "wdagutilityaccount", "none"]
        if reserved.contains(n.lowercased()) { return String(format: L("\u{201C}%@\u{201D} is reserved by Windows."), n) }
        return nil
    }

    /// A proposed user name from this Mac's account (short name), made valid for Windows.
    public static func proposedUserName(_ macName: String = NSUserName()) -> String {
        let forbidden = Set("\"/\\[]:;|=,+*?<>@% ")
        let cleaned = String(macName.filter { !forbidden.contains($0) }.prefix(20))
        return userNameProblem(cleaned) == nil ? cleaned : "User"
    }

    public static func region(locale: Locale = .current, timeZone: TimeZone = .current) -> WindowsRegion {
        let lang = locale.language.languageCode?.identifier ?? "en"
        let reg = locale.region?.identifier
        return WindowsRegion(locale: reg.map { "\(lang)-\($0)" } ?? (lang == "en" ? "en-US" : lang),
                             timeZone: windowsTimeZone(timeZone.identifier))
    }

    /// Windows time-zone names for common zones (from the public CLDR windowsZones table); others are left to Windows.
    public static func windowsTimeZone(_ iana: String) -> String? {
        let table: [String: String] = [
            "America/New_York": "Eastern Standard Time", "America/Detroit": "Eastern Standard Time",
            "America/Toronto": "Eastern Standard Time", "America/Chicago": "Central Standard Time",
            "America/Winnipeg": "Central Standard Time", "America/Mexico_City": "Central Standard Time (Mexico)",
            "America/Denver": "Mountain Standard Time", "America/Edmonton": "Mountain Standard Time",
            "America/Phoenix": "US Mountain Standard Time", "America/Los_Angeles": "Pacific Standard Time",
            "America/Vancouver": "Pacific Standard Time", "America/Anchorage": "Alaskan Standard Time",
            "Pacific/Honolulu": "Hawaiian Standard Time", "America/Halifax": "Atlantic Standard Time",
            "America/St_Johns": "Newfoundland Standard Time", "America/Sao_Paulo": "E. South America Standard Time",
            "America/Argentina/Buenos_Aires": "Argentina Standard Time", "America/Bogota": "SA Pacific Standard Time",
            "America/Lima": "SA Pacific Standard Time", "America/Santiago": "Pacific SA Standard Time",
            "America/Caracas": "Venezuela Standard Time",
            "Europe/London": "GMT Standard Time", "Europe/Dublin": "GMT Standard Time", "Europe/Lisbon": "GMT Standard Time",
            "Atlantic/Reykjavik": "Greenwich Standard Time", "Africa/Casablanca": "Morocco Standard Time",
            "Europe/Paris": "Romance Standard Time", "Europe/Brussels": "Romance Standard Time",
            "Europe/Madrid": "Romance Standard Time", "Europe/Copenhagen": "Romance Standard Time",
            "Europe/Berlin": "W. Europe Standard Time", "Europe/Amsterdam": "W. Europe Standard Time",
            "Europe/Rome": "W. Europe Standard Time", "Europe/Vienna": "W. Europe Standard Time",
            "Europe/Zurich": "W. Europe Standard Time", "Europe/Stockholm": "W. Europe Standard Time",
            "Europe/Oslo": "W. Europe Standard Time", "Europe/Warsaw": "Central European Standard Time",
            "Europe/Prague": "Central Europe Standard Time", "Europe/Budapest": "Central Europe Standard Time",
            "Europe/Athens": "GTB Standard Time", "Europe/Bucharest": "GTB Standard Time",
            "Europe/Helsinki": "FLE Standard Time", "Europe/Kiev": "FLE Standard Time", "Europe/Kyiv": "FLE Standard Time",
            "Europe/Istanbul": "Turkey Standard Time", "Europe/Moscow": "Russian Standard Time",
            "Africa/Cairo": "Egypt Standard Time", "Africa/Johannesburg": "South Africa Standard Time",
            "Africa/Lagos": "W. Central Africa Standard Time", "Africa/Nairobi": "E. Africa Standard Time",
            "Asia/Jerusalem": "Israel Standard Time", "Asia/Riyadh": "Arab Standard Time", "Asia/Dubai": "Arabian Standard Time",
            "Asia/Tehran": "Iran Standard Time", "Asia/Karachi": "Pakistan Standard Time", "Asia/Kolkata": "India Standard Time",
            "Asia/Calcutta": "India Standard Time", "Asia/Kathmandu": "Nepal Standard Time", "Asia/Dhaka": "Bangladesh Standard Time",
            "Asia/Bangkok": "SE Asia Standard Time", "Asia/Jakarta": "SE Asia Standard Time",
            "Asia/Ho_Chi_Minh": "SE Asia Standard Time", "Asia/Singapore": "Singapore Standard Time",
            "Asia/Kuala_Lumpur": "Singapore Standard Time", "Asia/Manila": "Singapore Standard Time",
            "Asia/Shanghai": "China Standard Time", "Asia/Hong_Kong": "China Standard Time", "Asia/Taipei": "Taipei Standard Time",
            "Asia/Seoul": "Korea Standard Time", "Asia/Tokyo": "Tokyo Standard Time",
            "Australia/Perth": "W. Australia Standard Time", "Australia/Adelaide": "Cen. Australia Standard Time",
            "Australia/Brisbane": "E. Australia Standard Time", "Australia/Sydney": "AUS Eastern Standard Time",
            "Australia/Melbourne": "AUS Eastern Standard Time", "Pacific/Auckland": "New Zealand Standard Time",
            "UTC": "UTC", "Etc/UTC": "UTC", "GMT": "UTC",
        ]
        return table[iana]
    }

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    /// Setup's architecture names for the image's editions (Setup applies only the matching components).
    public static func architectures(_ editions: [WindowsEdition]) -> [String] {
        var a: [String] = []
        for e in editions {
            let n: String
            switch e.architecture { case 0: n = "x86"; case 12: n = "arm64"; default: n = "amd64" }
            if !a.contains(n) { a.append(n) }
        }
        return a.isEmpty ? ["amd64"] : a
    }

    /// The answer file. `uiLanguage`: the image's own language, needed only by the silent install.
    public static func answerFile(_ o: WindowsSetupOptions, editions: [WindowsEdition], region: WindowsRegion = region()) -> String {
        let archs = architectures(editions)
        let uiLanguage = editions.first?.languages.first ?? "en-US"
        func component(_ name: String, _ arch: String, _ body: String) -> String {
            """
                    <component name="\(name)" processorArchitecture="\(arch)" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            \(body)
                    </component>

            """
        }
        func runSync(_ commands: [String]) -> String {
            var s = "            <RunSynchronous>\n"
            for (i, c) in commands.enumerated() {
                s += "                <RunSynchronousCommand wcm:action=\"add\"><Order>\(i + 1)</Order><Path>\(xmlEscape(c))</Path></RunSynchronousCommand>\n"
            }
            return s + "            </RunSynchronous>"
        }
        var pe = "", specialize = "", oobe = ""
        for arch in archs {
            // windowsPE: Setup's own checks and, for the silent install, its questions and the disk layout.
            var setup: [String] = []
            if o.removeHardwareChecks {
                setup.append(runSync(["BypassTPMCheck", "BypassSecureBootCheck", "BypassRAMCheck"].map {
                    "reg add HKLM\\SYSTEM\\Setup\\LabConfig /v \($0) /t REG_DWORD /d 1 /f"
                }))
            }
            if o.silentInstall {
                pe += component("Microsoft-Windows-International-Core-WinPE", arch, """
                            <SetupUILanguage><UILanguage>\(xmlEscape(uiLanguage))</UILanguage></SetupUILanguage>
                            <InputLocale>\(xmlEscape(region.locale))</InputLocale>
                            <SystemLocale>\(xmlEscape(region.locale))</SystemLocale>
                            <UILanguage>\(xmlEscape(uiLanguage))</UILanguage>
                            <UserLocale>\(xmlEscape(region.locale))</UserLocale>
                """)
                setup.append("""
                            <DiskConfiguration>
                                <Disk wcm:action="add">
                                    <DiskID>0</DiskID>
                                    <WillWipeDisk>true</WillWipeDisk>
                                    <CreatePartitions>
                                        <CreatePartition wcm:action="add"><Order>1</Order><Type>EFI</Type><Size>300</Size></CreatePartition>
                                        <CreatePartition wcm:action="add"><Order>2</Order><Type>MSR</Type><Size>16</Size></CreatePartition>
                                        <CreatePartition wcm:action="add"><Order>3</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
                                    </CreatePartitions>
                                    <ModifyPartitions>
                                        <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
                                        <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter></ModifyPartition>
                                    </ModifyPartitions>
                                </Disk>
                            </DiskConfiguration>
                            <ImageInstall>
                                <OSImage>
                                    <InstallFrom><MetaData wcm:action="add"><Key>/IMAGE/INDEX</Key><Value>\(o.silentEdition ?? 1)</Value></MetaData></InstallFrom>
                                    <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo>
                                </OSImage>
                            </ImageInstall>
                            <UserData>
                                <AcceptEula>true</AcceptEula>
                                <ProductKey><WillShowUI>OnError</WillShowUI></ProductKey>
                            </UserData>
                """)
            }
            if !setup.isEmpty { pe += component("Microsoft-Windows-Setup", arch, setup.joined(separator: "\n")) }

            // specialize: settings Windows applies before its first start.
            var spec: [String] = []
            if o.noAutomaticEncryption {
                spec.append("reg add HKLM\\SYSTEM\\CurrentControlSet\\Control\\BitLocker /v PreventDeviceEncryption /t REG_DWORD /d 1 /f")
            }
            if o.localAccount {
                spec.append("reg add HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\OOBE /v BypassNRO /t REG_DWORD /d 1 /f")
            }
            if !spec.isEmpty { specialize += component("Microsoft-Windows-Deployment", arch, runSync(spec)) }

            // oobeSystem: the first-start questions.
            if o.regionLikeThisMac {
                oobe += component("Microsoft-Windows-International-Core", arch, """
                            <InputLocale>\(xmlEscape(region.locale))</InputLocale>
                            <SystemLocale>\(xmlEscape(region.locale))</SystemLocale>
                            <UserLocale>\(xmlEscape(region.locale))</UserLocale>
                """)
            }
            var shell: [String] = []
            var oobeItems: [String] = []
            if o.localAccount { oobeItems.append("<HideOnlineAccountScreens>true</HideOnlineAccountScreens>") }
            if o.skipPrivacyQuestions { oobeItems.append("<ProtectYourPC>3</ProtectYourPC>") }
            if o.silentInstall { oobeItems.append("<HideEULAPage>true</HideEULAPage>") }
            if !oobeItems.isEmpty {
                shell.append("            <OOBE>\n" + oobeItems.map { "                " + $0 }.joined(separator: "\n") + "\n            </OOBE>")
            }
            if o.regionLikeThisMac, let tz = region.timeZone { shell.append("            <TimeZone>\(xmlEscape(tz))</TimeZone>") }
            if o.localAccount {
                let name = xmlEscape(o.userName.trimmingCharacters(in: .whitespaces))
                shell.append("""
                            <UserAccounts>
                                <LocalAccounts>
                                    <LocalAccount wcm:action="add">
                                        <Name>\(name)</Name>
                                        <Group>Administrators</Group>
                                        <Password><Value></Value><PlainText>true</PlainText></Password>
                                    </LocalAccount>
                                </LocalAccounts>
                            </UserAccounts>
                            <FirstLogonCommands>
                                <SynchronousCommand wcm:action="add"><Order>1</Order><CommandLine>net user &quot;\(name)&quot; /logonpasswordchg:yes</CommandLine><Description>Choose a password at first sign-in</Description></SynchronousCommand>
                                <SynchronousCommand wcm:action="add"><Order>2</Order><CommandLine>net accounts /maxpwage:unlimited</CommandLine><Description>Passwords don't expire</Description></SynchronousCommand>
                            </FirstLogonCommands>
                """)
            }
            if !shell.isEmpty { oobe += component("Microsoft-Windows-Shell-Setup", arch, shell.joined(separator: "\n")) }
        }
        var x = """
        <?xml version="1.0" encoding="utf-8"?>
        <!-- Windows setup options written by the app. Delete this file to install Windows normally. -->
        <unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">

        """
        for (pass, body) in [("windowsPE", pe), ("specialize", specialize), ("oobeSystem", oobe)] where !body.isEmpty {
            x += "    <settings pass=\"\(pass)\">\n" + body + "    </settings>\n"
        }
        return x + "</unattend>\n"
    }
}
