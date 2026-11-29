import XCTest
@testable import BSKV3XHS

final class UpdaterTests: XCTestCase {
    func testVersionCompare() {
        XCTAssertTrue(Updater.isNewer("0.5.1", than: "0.5.0"))
        XCTAssertTrue(Updater.isNewer("0.10.0", than: "0.9.9"))
        XCTAssertTrue(Updater.isNewer("1.0", than: "0.99.99"))
        XCTAssertFalse(Updater.isNewer("0.5.0", than: "0.5.0"))
        XCTAssertFalse(Updater.isNewer("0.5", than: "0.5.0"))
        XCTAssertFalse(Updater.isNewer("0.4.9", than: "0.5.0"))
    }

    func testParseRelease() throws {
        let json = """
        {"tag_name":"v0.5.1","html_url":"https://github.com/x/y/releases/tag/v0.5.1","draft":false,"prerelease":false,
         "assets":[{"name":"Razer-BSK-V3-X-HS-0.5.1.dmg","browser_download_url":"https://e.com/a.dmg"},
                   {"name":"Razer-BSK-V3-X-HS-0.5.1.app.zip","browser_download_url":"https://e.com/a.app.zip"}]}
        """.data(using: .utf8)!
        let r = try Updater.parseRelease(json)
        XCTAssertEqual(r.version, "0.5.1")
        XCTAssertEqual(r.zipURL.absoluteString, "https://e.com/a.app.zip")
    }

    func testParseReleaseWithoutZipFails() {
        let json = #"{"tag_name":"v1","html_url":"https://e.com","assets":[]}"#.data(using: .utf8)!
        XCTAssertThrowsError(try Updater.parseRelease(json))
    }
}
