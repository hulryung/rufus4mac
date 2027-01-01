import XCTest
@testable import WindowsMedia

final class WindowsCustomizerTests: XCTestCase {
    private func tmpUSB() throws -> URL {
        let usb = FileManager.default.temporaryDirectory.appendingPathComponent("usb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: usb.appendingPathComponent("sources"),
                                                withIntermediateDirectories: true)
        return usb
    }
    func testBypassZeroesAppraiserAndWritesAutounattend() throws {
        let fm = FileManager.default
        let usb = try tmpUSB(); defer { try? fm.removeItem(at: usb) }
        try Data(count: 4096).write(to: usb.appendingPathComponent("sources/appraiserres.dll"))
        try WindowsCustomizer.apply(usbRoot: usb.path, options: .init(bypassWin11: true, skipPrivacy: true))
        let appraiser = usb.appendingPathComponent("sources/appraiserres.dll").path
        XCTAssertEqual(((try? fm.attributesOfItem(atPath: appraiser))?[.size] as? NSNumber)?.intValue, 0)
        let xml = try String(contentsOfFile: usb.appendingPathComponent("autounattend.xml").path, encoding: .utf8)
        XCTAssertTrue(xml.contains("LabConfig"))
        XCTAssertTrue(xml.contains("ProtectYourPC"))
    }
    func testNoBypassDoesNotZeroAppraiserButStillWritesAutounattend() throws {
        let fm = FileManager.default
        let usb = try tmpUSB(); defer { try? fm.removeItem(at: usb) }
        try Data(count: 4096).write(to: usb.appendingPathComponent("sources/appraiserres.dll"))
        try WindowsCustomizer.apply(usbRoot: usb.path, options: .init(localAccountUsername: "joe"))
        let appraiser = usb.appendingPathComponent("sources/appraiserres.dll").path
        XCTAssertEqual(((try? fm.attributesOfItem(atPath: appraiser))?[.size] as? NSNumber)?.intValue, 4096)
        XCTAssertTrue(fm.fileExists(atPath: usb.appendingPathComponent("autounattend.xml").path))
    }
    /// End-to-end 0x8007000D regression: a ko-KR-only image must not be told to use en-US UI.
    func testUILanguageComesFromTheMediumNotTheMac() throws {
        let fm = FileManager.default
        let usb = try tmpUSB(); defer { try? fm.removeItem(at: usb) }
        try "[Available UI Languages]\r\nko-kr = 3\r\n"
            .write(to: usb.appendingPathComponent("sources/lang.ini"), atomically: true, encoding: .utf8)
        try WindowsCustomizer.apply(usbRoot: usb.path, options: .init(regionLocale: "en-US"))
        let xml = try String(contentsOfFile: usb.appendingPathComponent("autounattend.xml").path, encoding: .utf8)
        XCTAssertTrue(xml.contains("<UILanguage>ko-KR</UILanguage>"))
        XCTAssertFalse(xml.contains("<UILanguage>en-US</UILanguage>"))
        XCTAssertTrue(xml.contains("<UserLocale>en-US</UserLocale>"))
    }
    /// The old code wrote through a link and emptied the file it pointed to.
    func testALinkIsReplacedAndItsTargetIsNotTouched() throws {
        let fm = FileManager.default
        let usb = try tmpUSB(); defer { try? fm.removeItem(at: usb) }
        let victim = usb.appendingPathComponent("victim.txt")
        try Data("keep".utf8).write(to: victim)
        for name in ["sources/appraiserres.dll", "autounattend.xml"] {
            try fm.createSymbolicLink(at: usb.appendingPathComponent(name), withDestinationURL: victim)
        }
        try WindowsCustomizer.apply(usbRoot: usb.path, options: .init(bypassWin11: true))
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "keep")
        for name in ["sources/appraiserres.dll", "autounattend.xml"] {
            let type = try fm.attributesOfItem(atPath: usb.appendingPathComponent(name).path)[.type]
            XCTAssertEqual(type as? FileAttributeType, .typeRegular, name)
        }
    }
    func testTheAnswerFileNamesTheProcessorOfTheImage() throws {
        let options = WindowsCustomization(bypassWin11: true, localAccountUsername: "joe", skipPrivacy: true,
                                           regionLocale: "en-US", disableBitLocker: true)
        for architecture in [WindowsArchitecture.amd64, .arm64, .x86] {
            let xml = try XCTUnwrap(UnattendBuilder.build(options, architecture: architecture))
            let total = xml.components(separatedBy: "processorArchitecture=").count - 1
            let matching = xml.components(separatedBy: "processorArchitecture=\"\(architecture.rawValue)\"").count - 1
            XCTAssertEqual(total, 4)
            XCTAssertEqual(matching, total)
            XCTAssertNoThrow(try XMLDocument(xmlString: xml))
        }
    }
    func testEmptyOptionsWritesNothing() throws {
        let fm = FileManager.default
        let usb = try tmpUSB(); defer { try? fm.removeItem(at: usb) }
        try WindowsCustomizer.apply(usbRoot: usb.path, options: .init())
        XCTAssertFalse(fm.fileExists(atPath: usb.appendingPathComponent("autounattend.xml").path))
    }
}
