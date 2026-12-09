import XCTest
@testable import BSKV3XHS

/// Frame layout of the Bluetooth vendor protocol. Expected bytes are the
/// ones the mouse accepted in hand tests (see RazerBLE.swift).
final class RazerBLEFrameTests: XCTestCase {

    func testHeaderLayout() {
        XCTAssertEqual(RazerBLEFrame.header(tid: 2, cls: 0x10, id: 0x05, profile: 1, region: 1, dataCount: 1),
                       [0x02, 0x01, 0x00, 0x00, 0x10, 0x05, 0x01, 0x01])
        XCTAssertEqual(RazerBLEFrame.header(tid: 9, cls: 0x0B, id: 0x04, profile: 1, region: 0, dataCount: 300),
                       [0x09, 0x2C, 0x01, 0x00, 0x0B, 0x04, 0x01, 0x00])
    }

    func testParseReplyHeader() {
        let b: [UInt8] = [0x03, 0x24, 0, 0, 0, 0, 0, 0x02, 0x0A, 0, 5, 0, 0x19, 0, 0x19, 0, 3, 0x40, 6, 0x40]
        XCTAssertEqual(RazerBLEFrame.parseHeader(b), .init(tid: 3, length: 0x24, status: 2))
        XCTAssertNil(RazerBLEFrame.parseHeader([1, 2, 3]))
    }

    func testEffectData() {
        let red = RGB(r: 0xFF, g: 0, b: 0)
        XCTAssertEqual(RazerBLEFrame.effectData(.off), [0, 0, 0, 0])
        XCTAssertEqual(RazerBLEFrame.effectData(.static(red)), [1, 0, 0, 1, 0xFF, 0, 0])
        XCTAssertEqual(RazerBLEFrame.effectData(.breath(RGB(r: 0, g: 0, b: 0xFF))), [2, 0, 0, 1, 0, 0, 0xFF])
        XCTAssertEqual(RazerBLEFrame.effectData(.spectrum), [3, 0, 0, 0])
        XCTAssertEqual(RazerBLEFrame.effectData(.wave(direction: .rightToLeft)), [4, 1, 0x28, 0])
        XCTAssertEqual(RazerBLEFrame.effectData(.reactive(RGB(r: 0xFF, g: 0xFF, b: 0), speed: 2)),
                       [5, 0, 2, 1, 0xFF, 0xFF, 0])
        XCTAssertEqual(RazerBLEFrame.effectData(.reactive(red, speed: 9))[2], 4, "speed clamps to 1…4")
    }

    func testBrightnessByte() {
        XCTAssertEqual(RazerBLEFrame.brightnessByte(percent: 0), 0)
        XCTAssertEqual(RazerBLEFrame.brightnessByte(percent: 4), 10)
        XCTAssertEqual(RazerBLEFrame.brightnessByte(percent: 100), 255)
        XCTAssertEqual(RazerBLEFrame.brightnessByte(percent: 150), 255)
    }

    /// The exact stage table read from the mouse: 400/800/1600/3200/6400, stage 3.
    private let mouseStages: [UInt8] = [
        0x03, 0x05,
        0x01, 0x90, 0x01, 0x90, 0x01, 0, 0,
        0x02, 0x20, 0x03, 0x20, 0x03, 0, 0,
        0x03, 0x40, 0x06, 0x40, 0x06, 0, 0,
        0x04, 0x80, 0x0C, 0x80, 0x0C, 0, 0,
        0x05, 0x00, 0x19, 0x00, 0x19, 0, 0,
    ]

    func testDPIStagesRoundTrip() {
        let stages = [(400, 400), (800, 800), (1600, 1600), (3200, 3200), (6400, 6400)].map { (x: $0.0, y: $0.1) }
        XCTAssertEqual(RazerBLEFrame.dpiStagesData(active: 3, stages: stages), mouseStages)
        let r = RazerBLEFrame.parseDPIStages(mouseStages)
        XCTAssertEqual(r?.active, 3)
        XCTAssertEqual(r?.stages.map(\.x), [400, 800, 1600, 3200, 6400])
        XCTAssertEqual(r?.stages.map(\.index), [1, 2, 3, 4, 5])
    }

    func testDPIStagesClampsActive() {
        let d = RazerBLEFrame.dpiStagesData(active: 9, stages: [(x: 800, y: 800)])
        XCTAssertEqual(d[0], 1)
    }

    func testParseDPIStagesRejectsShortData() {
        XCTAssertNil(RazerBLEFrame.parseDPIStages([0x03, 0x05, 0x01]))
    }

    func testParseEffectRoundTrip() {
        let cases: [LightingEffect] = [.off, .static(RGB(r: 68, g: 217, b: 34)), .breath(RGB(r: 1, g: 2, b: 3)),
                                       .spectrum, .wave(direction: .leftToRight), .wave(direction: .rightToLeft),
                                       .reactive(RGB(r: 9, g: 8, b: 7), speed: 3)]
        for e in cases {
            XCTAssertEqual(RazerBLEFrame.parseEffect(RazerBLEFrame.effectData(e)), e)
        }
        // Real reply from the mouse after "Static": 01 00 00 01 44 D9 22
        XCTAssertEqual(RazerBLEFrame.parseEffect([1, 0, 0, 1, 0x44, 0xD9, 0x22]), .static(RGB(r: 68, g: 217, b: 34)))
        XCTAssertNil(RazerBLEFrame.parseEffect([8, 0, 0, 0]))
    }

    func testBrightnessPercentRoundTrip() {
        for p in 0...100 {
            XCTAssertEqual(RazerBLEFrame.brightnessPercent(byte: RazerBLEFrame.brightnessByte(percent: p)), p)
        }
        // The mouse's stored 0x0A is the app's 4 %.
        XCTAssertEqual(RazerBLEFrame.brightnessPercent(byte: 0x0A), 4)
    }

    /// The mouse's real 0B/84 reply: 36 bytes, the last stage one byte short.
    func testParseDPIStagesRealReply() {
        let reply: [UInt8] = [0x03, 0x05,
            0x01, 0x90, 0x01, 0x90, 0x01, 0, 0,
            0x02, 0x20, 0x03, 0x20, 0x03, 0, 0,
            0x03, 0x40, 0x06, 0x40, 0x06, 0, 0,
            0x04, 0x80, 0x0C, 0x80, 0x0C, 0, 0,
            0x05, 0x00, 0x19, 0x00, 0x19, 0]
        XCTAssertEqual(reply.count, 36)
        let r = RazerBLEFrame.parseDPIStages(reply)
        XCTAssertEqual(r?.active, 3)
        XCTAssertEqual(r?.stages.map(\.x), [400, 800, 1600, 3200, 6400])
    }
}
