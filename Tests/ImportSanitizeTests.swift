import XCTest
@testable import BSKV3XHS

final class ImportSanitizeTests: XCTestCase {
    func testDropsTerminalAndFileLaunchesKeepsWebLinks() {
        var b = ButtonMappings()
        b.mouseButton4 = .launch(LaunchTarget(displayName: "x", url: "rm -rf ~", runInTerminal: true))
        b.mouseButton5 = .launch(LaunchTarget(displayName: "f", url: "file:///Applications/Calculator.app"))
        b.scrollClick = .launch(LaunchTarget(displayName: "w", url: "https://example.com"))
        b.rightClick = .disabled
        b.setHypershift(.launch(LaunchTarget(displayName: "h", url: "open -a Terminal", runInTerminal: true)),
                        for: .mouseButton4)

        XCTAssertEqual(b.sanitizeForImport(), 3)
        XCTAssertEqual(b.mouseButton4, .passthrough)
        XCTAssertEqual(b.mouseButton5, .passthrough)
        XCTAssertEqual(b.scrollClick, .launch(LaunchTarget(displayName: "w", url: "https://example.com")))
        XCTAssertEqual(b.rightClick, .disabled)
        XCTAssertTrue(b.hypershift.isEmpty)
    }

    func testNothingToDrop() {
        var b = ButtonMappings()
        b.mouseButton4 = .launch(LaunchTarget(displayName: "w", url: "http://example.com"))
        XCTAssertEqual(b.sanitizeForImport(), 0)
    }
}

final class ReleaseCertConsistencyTests: XCTestCase {
    /// build.sh, release.sh and the updater must pin the same certificate,
    /// or the updater rejects every release.
    func testScriptsPinTheUpdaterCertificate() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for script in ["build.sh", "release.sh"] {
            let text = try String(contentsOf: root.appendingPathComponent(script), encoding: .utf8)
            XCTAssertTrue(text.lowercased().contains(Updater.releaseCertSHA1),
                          "\(script) does not pin Updater.releaseCertSHA1")
        }
    }
}
