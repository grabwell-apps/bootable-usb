import XCTest
@testable import BootUSBCore

/// Windows setup options (D7): the answer file is well-formed and holds exactly the chosen settings.
final class WindowsSetupTests: XCTestCase {
    let win11 = [WindowsEdition(index: 1, name: "Windows 11 Home", editionID: "Core", architecture: 9, major: 10, build: 26100, languages: ["en-US"]),
                 WindowsEdition(index: 6, name: "Windows 11 Pro", editionID: "Professional", architecture: 9, major: 10, build: 26100, languages: ["en-US"])]
    let region = WindowsRegion(locale: "de-DE", timeZone: "W. Europe Standard Time")

    func wellFormed(_ xml: String, file: StaticString = #filePath, line: UInt = #line) {
        let p = XMLParser(data: Data(xml.utf8))
        XCTAssertTrue(p.parse(), "not well-formed: \(p.parserError.map { "\($0)" } ?? "")\n\(xml)", file: file, line: line)
    }

    func testNothingChosenIsAnEmptyAnswerFile() {
        let x = WindowsSetup.answerFile(WindowsSetupOptions(), editions: win11, region: region)
        wellFormed(x)
        XCTAssertFalse(x.contains("<settings"))
    }

    func testEachOptionWritesItsSettings() {
        var o = WindowsSetupOptions()
        o.removeHardwareChecks = true; o.localAccount = true; o.userName = "Sam & Co"; o.regionLikeThisMac = true
        o.skipPrivacyQuestions = true; o.noAutomaticEncryption = true
        let x = WindowsSetup.answerFile(o, editions: win11, region: region)
        wellFormed(x)
        for s in ["BypassTPMCheck", "BypassSecureBootCheck", "BypassRAMCheck", "PreventDeviceEncryption", "BypassNRO",
                  "<HideOnlineAccountScreens>true", "<ProtectYourPC>3", "<InputLocale>de-DE", "<TimeZone>W. Europe Standard Time",
                  "<Name>Sam &amp; Co</Name>", "logonpasswordchg", "processorArchitecture=\"amd64\""] {
            XCTAssertTrue(x.contains(s), s)
        }
        XCTAssertFalse(x.contains("DiskConfiguration"), "no disk is touched unless the silent install is chosen")
        XCTAssertFalse(x.contains("arm64"))
    }

    func testSilentInstallNamesTheEditionAndWipesDiskZero() {
        var o = WindowsSetupOptions()
        o.localAccount = true; o.userName = "Sam"; o.regionLikeThisMac = true; o.skipPrivacyQuestions = true
        o.silentInstall = true; o.silentEdition = 6
        let x = WindowsSetup.answerFile(o.applicable(to: win11), editions: win11, region: region)
        wellFormed(x)
        XCTAssertTrue(x.contains("<WillWipeDisk>true</WillWipeDisk>") && x.contains("<Value>6</Value>") && x.contains("<UILanguage>en-US"))
    }

    func testApplicableRules() {
        var o = WindowsSetupOptions()
        o.removeHardwareChecks = true; o.silentInstall = true; o.silentEdition = 2
        let win10 = [WindowsEdition(index: 1, name: "Windows 10 Pro", architecture: 9, major: 10, build: 19045)]
        let a = o.applicable(to: win10)
        XCTAssertFalse(a.removeHardwareChecks, "Windows 10 has no such checks")
        XCTAssertFalse(a.silentInstall, "silent needs account, region and privacy")
        XCTAssertNil(a.silentEdition)
        let server = [WindowsEdition(index: 1, name: "Windows Server 2025 Standard", editionID: "ServerStandard", architecture: 9, major: 10, build: 26100)]
        XCTAssertFalse(o.applicable(to: server).anyOn, "nothing for Server")
        XCTAssertTrue(o.applicable(to: []).removeHardwareChecks, "unreadable editions: written anyway")
    }

    func testBothArchitecturesGetComponents() {
        var o = WindowsSetupOptions(); o.skipPrivacyQuestions = true
        let both = [win11[0], WindowsEdition(index: 2, name: "Windows 11 Home", architecture: 12, major: 10, build: 26100)]
        let x = WindowsSetup.answerFile(o, editions: both, region: region)
        wellFormed(x)
        XCTAssertTrue(x.contains("processorArchitecture=\"amd64\"") && x.contains("processorArchitecture=\"arm64\""))
    }

    func testUserNames() {
        XCTAssertNil(WindowsSetup.userNameProblem("Sam"))
        XCTAssertNotNil(WindowsSetup.userNameProblem(""))
        XCTAssertNotNil(WindowsSetup.userNameProblem("a/b"))
        XCTAssertNotNil(WindowsSetup.userNameProblem("Administrator"))
        XCTAssertNotNil(WindowsSetup.userNameProblem(String(repeating: "x", count: 21)))
        XCTAssertNotNil(WindowsSetup.userNameProblem("..."))
        XCTAssertEqual(WindowsSetup.proposedUserName("jane.doe"), "jane.doe")
        XCTAssertEqual(WindowsSetup.proposedUserName("a b@c"), "abc")
    }

    func testSilentInstallIsNeverRemembered() throws {
        var s = AppSettings()
        s.windowsSetup.localAccount = true; s.windowsSetup.silentInstall = true; s.windowsSetup.silentEdition = 3
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertTrue(back.windowsSetup.localAccount)
        XCTAssertFalse(back.windowsSetup.silentInstall)
        XCTAssertNil(back.windowsSetup.silentEdition)
    }

    func testRegionAndTimeZones() {
        XCTAssertEqual(WindowsSetup.region(locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "Europe/London")!),
                       WindowsRegion(locale: "en-GB", timeZone: "GMT Standard Time"))
        XCTAssertNil(WindowsSetup.windowsTimeZone("Antarctica/Troll"))
    }

    func testQuestionsListTheOptionsAndWarnAboutSilent() {
        var o = WindowsSetupOptions(); o.localAccount = true; o.userName = "Sam"; o.regionLikeThisMac = true
        o.skipPrivacyQuestions = true; o.silentInstall = true
        let d = DiskInfo(bsdName: "disk9", size: 16_000_000_000)
        let q = WriteQuestions.make(image: URL(fileURLWithPath: "/x/win.iso"), facts: nil, drives: [d], badges: [:],
                                    mode: .windows, label: WindowsSetup.silentLabel, setup: o)
        XCTAssertEqual(q.map(\.id), ["silent", "erase"])
        XCTAssertTrue(q.last!.message.contains("autounattend.xml") && q.last!.message.contains("Sam"))
    }
}
