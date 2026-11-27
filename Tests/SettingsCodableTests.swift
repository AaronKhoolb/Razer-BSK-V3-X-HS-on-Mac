import XCTest
import Carbon.HIToolbox   // kVK_* virtual keycodes used by the trigger tests
@testable import BSKV3XHS

/// Focus on the Codable paths: they carry legacy-file migrations and
/// clamps that silently misbehaving would corrupt existing users' saved
/// profiles. Anything decoded from disk must survive shape changes we've
/// added over time.
final class SettingsCodableTests: XCTestCase {

    // MARK: - AppSettings

    /// Round-trip: encoding then decoding must land on the same object,
    /// with no field dropped.
    func testAppSettingsRoundTrip() throws {
        let original = AppSettings.defaults
        let encoded  = try JSONEncoder().encode(original)
        let decoded  = try JSONDecoder().decode(AppSettings.self, from: encoded)
        XCTAssertEqual(decoded, original)
    }

    /// Legacy profiles saved before `activeStage` was 1-based used
    /// `activeStage=0`. The decoder must clamp that to 1 (a firmware NAK
    /// on `active: 0` would drop the entire DPI-stages apply on the floor).
    func testAppSettingsClampsLegacyZeroActiveStage() throws {
        let legacyJSON = """
        {
          "dpi": { "activeStage": 0,
                   "stages": [{"x":800,"y":800},{"x":1600,"y":1600}] },
          "pollRateHz": 1000,
          "idleMinutes": 3
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AppSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.dpi.activeStage, 1,
                       "0 clamps up to 1 — never let firmware see active=0")
    }

    /// activeStage past the number of stages must clamp down to the last
    /// stage. Simulates a profile where the user deleted a stage
    /// externally and the file still points past the end.
    func testAppSettingsClampsActiveStagePastEnd() throws {
        let legacyJSON = """
        {
          "dpi": { "activeStage": 99,
                   "stages": [{"x":800,"y":800},{"x":1600,"y":1600}] },
          "pollRateHz": 1000,
          "idleMinutes": 3
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AppSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.dpi.activeStage, 2)
    }

    /// Profiles saved before `ScrollSettings` / `LowBattery` / hotspots
    /// existed must decode with defaults for the missing fields — a
    /// throw here would quarantine the user's whole settings.json.
    func testAppSettingsAddsDefaultsForMissingFields() throws {
        let veryOldJSON = """
        {
          "dpi": { "activeStage": 1, "stages": [{"x":800,"y":800}] },
          "pollRateHz": 500,
          "idleMinutes": 4
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AppSettings.self, from: veryOldJSON)
        XCTAssertEqual(decoded.scroll, ScrollSettings())
        XCTAssertEqual(decoded.lowBattery, LowBatterySettings())
        XCTAssertTrue(decoded.hotspotOverrides.isEmpty)
        XCTAssertTrue(decoded.calloutOverrides.isEmpty)
    }

    // MARK: - LowBatterySettings clamp

    /// The decoder clamps to 1...100 — the same range the UI slider
    /// now exposes. Anything outside gets pulled to the nearest valid
    /// end so a hand-edited settings.json can't put the mouse into an
    /// unreachable threshold state.
    func testLowBatteryThresholdClampsAboveMax() throws {
        let json = """
        { "alertEnabled": true, "dimLEDEnabled": true, "threshold": 200 }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(LowBatterySettings.self, from: json)
        XCTAssertEqual(decoded.threshold, 100, "clamps down to 100")
    }

    func testLowBatteryThresholdClampsBelowMin() throws {
        let json = """
        { "alertEnabled": true, "dimLEDEnabled": true, "threshold": -5 }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(LowBatterySettings.self, from: json)
        XCTAssertEqual(decoded.threshold, 1, "clamps up to 1")
    }

    /// Values inside the valid 1...100 range pass through untouched —
    /// including the ones the old test file expected the decoder to
    /// clamp (5 and 80). Range broadened to support the "per-1%
    /// banners" preset (threshold=100).
    func testLowBatteryThresholdPassesThroughInRange() throws {
        for raw in [1, 5, 15, 30, 80, 100] {
            let json = """
            { "alertEnabled": true, "dimLEDEnabled": true, "threshold": \(raw) }
            """.data(using: .utf8)!
            let decoded = try JSONDecoder().decode(LowBatterySettings.self, from: json)
            XCTAssertEqual(decoded.threshold, raw, "raw=\(raw) should pass through")
        }
    }

    // MARK: - DPIConfig xyIndependent

    /// `xyIndependent` is a UI-only flag added after the initial ship,
    /// so old files omit it. Decoder must default to `false`.
    func testDPIConfigMissingXYIndependent() throws {
        let json = """
        { "activeStage": 1, "stages": [{"x":1200,"y":1200}] }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(DPIConfig.self, from: json)
        XCTAssertFalse(decoded.xyIndependent)
    }

    // MARK: - LightingEffect

    /// Enum-with-associated-values encoding — used to be a common source
    /// of subtle bugs where a mode's payload got dropped across decode.
    func testLightingEffectStaticRoundTrip() throws {
        let color = RGB(r: 128, g: 200, b: 255)
        let effect: LightingEffect = .static(color)
        let data   = try JSONEncoder().encode(effect)
        let decoded = try JSONDecoder().decode(LightingEffect.self, from: data)
        XCTAssertEqual(decoded, effect)
    }

    func testLightingEffectReactiveRoundTrip() throws {
        let effect: LightingEffect = .reactive(RGB(r: 30, g: 60, b: 90), speed: 3)
        let data   = try JSONEncoder().encode(effect)
        let decoded = try JSONDecoder().decode(LightingEffect.self, from: data)
        XCTAssertEqual(decoded, effect)
    }

    // MARK: - Profile export/import wrapper

    /// The .bskprofile export wrapper carries an app name + version so we
    /// can reject unrelated JSON that happens to match our shape.
    /// Confirm the wrapper's version field decodes as-is.
    func testProfileExportWrapperEncodesVersion() throws {
        let profile = Profile(id: UUID(), name: "Test", settings: AppSettings.defaults)
        let wrapper = SettingsStore.ProfileExport(
            app: SettingsStore.ProfileExport.currentApp,
            version: SettingsStore.ProfileExport.currentVersion,
            profile: profile
        )
        let data = try JSONEncoder().encode(wrapper)
        let decoded = try JSONDecoder().decode(SettingsStore.ProfileExport.self, from: data)
        XCTAssertEqual(decoded.app, SettingsStore.ProfileExport.currentApp)
        XCTAssertEqual(decoded.version, SettingsStore.ProfileExport.currentVersion)
        XCTAssertEqual(decoded.profile.name, profile.name)
    }

    // MARK: - SettingsFile decoding

    /// SettingsFile.defaultID was added after the initial ship — legacy
    /// files omit it; decoder must default to nil (which the auto-switch
    /// watcher reads as "no fallback profile").
    func testSettingsFileLegacyWithoutDefaultID() throws {
        let id = UUID()
        let json = """
        {
          "profiles": [{
            "id": "\(id.uuidString)",
            "name": "Default",
            "settings": {
              "dpi": {"activeStage":1,"stages":[{"x":800,"y":800}]},
              "pollRateHz": 1000,
              "idleMinutes": 3
            }
          }],
          "activeID": "\(id.uuidString)"
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SettingsFile.self, from: json)
        XCTAssertEqual(decoded.profiles.count, 1)
        XCTAssertNil(decoded.defaultID)
    }

    // MARK: - Modifier bindings

    /// Bindings saved before modifiers carried a side used
    /// `{"kind":"modifier","mods":<NSEvent.ModifierFlags raw>}`, had no side,
    /// and always held-while-pressed — we posted the left keycodes for them.
    /// So the migration must land on left + `.hold`, or a user's existing
    /// binding silently changes behavior under them.
    ///
    /// 262144 (0x40000) is `.control`, taken from a real settings.json.
    func testLegacyModifierMigratesToLeftHold() throws {
        let legacy = #"{"kind":"modifier","mods":262144}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(ButtonAction.self, from: legacy)
        guard case .modifierKeys(let mods, let mode) = decoded else {
            return XCTFail("expected .modifierKeys, got \(decoded)")
        }
        XCTAssertEqual(mods, [SidedModifier(kind: .control, side: .left)])
        XCTAssertEqual(mode, .hold, "legacy bindings were hold-while-pressed")
    }

    /// Multi-modifier legacy payloads must expand every bit, in canonical
    /// ⌃⌥⇧⌘ order. 1310720 = .control (0x40000) | .command (0x100000).
    func testLegacyMultiModifierMigratesAllBits() throws {
        let legacy = #"{"kind":"modifier","mods":1310720}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(ButtonAction.self, from: legacy)
        guard case .modifierKeys(let mods, let mode) = decoded else {
            return XCTFail("expected .modifierKeys, got \(decoded)")
        }
        XCTAssertEqual(mods, [SidedModifier(kind: .control, side: .left),
                              SidedModifier(kind: .command, side: .left)])
        XCTAssertEqual(mode, .hold)
    }

    /// The current format must survive a round trip with both side and fire
    /// mode intact — losing either would turn "tap right Control" into
    /// something else on next launch.
    func testSidedModifierRoundTripPreservesSideAndMode() throws {
        let original = ButtonAction.modifierKeys(
            [SidedModifier(kind: .control, side: .right),
             SidedModifier(kind: .shift,   side: .left)], .tap)
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ButtonAction.self, from: encoded)
        XCTAssertEqual(decoded, original)
    }

    /// A saved set is normalized to ⌃⌥⇧⌘ order regardless of the order the
    /// user tapped the chips, so labels and posted event order stay stable.
    func testSidedModifierEncodesInCanonicalOrder() throws {
        let clickedOutOfOrder = ButtonAction.modifierKeys(
            [SidedModifier(kind: .command, side: .left),
             SidedModifier(kind: .control, side: .left)], .hold)
        let decoded = try JSONDecoder().decode(
            ButtonAction.self, from: try JSONEncoder().encode(clickedOutOfOrder))
        guard case .modifierKeys(let mods, _) = decoded else {
            return XCTFail("expected .modifierKeys, got \(decoded)")
        }
        XCTAssertEqual(mods.map(\.kind), [.control, .command])
    }

    /// Left and right of the same modifier must not collapse into one
    /// binding: distinct keycodes AND distinct device flags. The device flag
    /// is the only bit carrying the side, and right-control's 0x2000 sits
    /// outside the range of the other three pairs — easy to get wrong.
    func testLeftAndRightAreDistinct() {
        let l = SidedModifier(kind: .control, side: .left)
        let r = SidedModifier(kind: .control, side: .right)
        XCTAssertNotEqual(l, r)
        XCTAssertNotEqual(l.keyCode, r.keyCode)
        XCTAssertNotEqual(l.deviceFlag, r.deviceFlag)
        XCTAssertEqual(l.cgFlag, r.cgFlag, "both still mean 'control is down'")
        // Values pinned against IOKit/hidsystem/IOLLEvent.h:253-261.
        XCTAssertEqual(l.deviceFlag, 0x00000001)
        XCTAssertEqual(r.deviceFlag, 0x00002000)
    }

    // MARK: - keyUp mask gating for held modifiers

    /// A plain-key trigger driving a held modifier is the one case whose
    /// release edge arrives as `keyUp`, so the tap mask must include it.
    /// Regression guard: without keyUp the hold engages and never lets go,
    /// leaving the modifier stuck down across the whole OS.
    func testPlainKeyTriggerWithHoldNeedsKeyUp() {
        var m = ButtonMappings()
        // Firmware sends F5; user bound the button to hold ⌃.
        m.setTrigger(KeyTrigger(keyCode: UInt16(kVK_F5), modsRaw: 0), for: .mouseButton5)
        m.set(.modifierKeys([SidedModifier(kind: .control, side: .left)], .hold),
              for: .mouseButton5)
        XCTAssertTrue(m.needsKeyUpForHold)
    }

    /// A MODIFIER-key trigger gets both edges from flagsChanged, so keyUp
    /// would be dead weight — and keyUp in the mask means the tap sees every
    /// key release on the machine, which we don't take on without cause.
    func testModifierTriggerWithHoldDoesNotNeedKeyUp() {
        var m = ButtonMappings()
        m.setTrigger(KeyTrigger(keyCode: UInt16(kVK_Control), modsRaw: 0), for: .mouseButton4)
        m.set(.modifierKeys([SidedModifier(kind: .control, side: .left)], .hold),
              for: .mouseButton4)
        XCTAssertFalse(m.needsKeyUpForHold)
    }

    /// Tap needs no release edge at all — it posts its own down and up.
    func testPlainKeyTriggerWithTapDoesNotNeedKeyUp() {
        var m = ButtonMappings()
        m.setTrigger(KeyTrigger(keyCode: UInt16(kVK_F5), modsRaw: 0), for: .mouseButton5)
        m.set(.modifierKeys([SidedModifier(kind: .control, side: .left)], .tap),
              for: .mouseButton5)
        XCTAssertFalse(m.needsKeyUpForHold)
    }

    /// No triggers configured at all → nothing to gate on.
    func testNoTriggersNeedsNoKeyUp() {
        var m = ButtonMappings()
        m.set(.modifierKeys([SidedModifier(kind: .control, side: .left)], .hold),
              for: .mouseButton5)
        XCTAssertFalse(m.needsKeyUpForHold, "a hold on a non-remapped button "
            + "goes through the mouse-button path, which sees its own up event")
    }

    /// Every kind/side pair must map to a unique keycode and device flag —
    /// a copy-paste slip in either table would silently alias two bindings.
    func testAllSidedModifiersHaveUniqueCodesAndFlags() {
        var keyCodes = Set<CGKeyCode>()
        var deviceFlags = Set<UInt64>()
        for kind in ModifierKeyKind.allCases {
            for side in ModifierSide.allCases {
                let m = SidedModifier(kind: kind, side: side)
                XCTAssertTrue(keyCodes.insert(m.keyCode).inserted,
                              "duplicate keycode for \(m.label)")
                XCTAssertTrue(deviceFlags.insert(m.deviceFlag).inserted,
                              "duplicate device flag for \(m.label)")
            }
        }
        XCTAssertEqual(keyCodes.count, 8)
        XCTAssertEqual(deviceFlags.count, 8)
    }
}
