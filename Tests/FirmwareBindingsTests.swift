import XCTest
import Carbon.HIToolbox
@testable import BSKV3XHS

/// Wire bytes checked against frames Razer Synapse 4 sent to this mouse.
final class FirmwareBindingsTests: XCTestCase {

    func testKeyBindingMatchesSynapseCapture() {
        // Synapse: button 5 → keyboard "A" = 02/0C [01 05 00 02 02 00 04]
        let f = Razer.buttonAssignmentWrite(button: .button5, binding: .key(usage: 0x04))
        XCTAssertEqual(f[5], 0x0A)
        XCTAssertEqual(f[6], 0x02); XCTAssertEqual(f[7], 0x0C)
        XCTAssertEqual(Array(f[8..<18]), [0x01, 0x05, 0x00, 0x02, 0x02, 0x00, 0x04, 0, 0, 0])
    }

    func testTurboKeyMatchesSynapseCapture() {
        // Synapse: "A" + Enable Turbo (default 7/s) = [01 05 00 0D 04 00 04 00 8E]
        let f = Razer.buttonAssignmentWrite(button: .button5, binding: .turboKey(usage: 0x04, perSecond: 7))
        XCTAssertEqual(Array(f[8..<17]), [0x01, 0x05, 0x00, 0x0D, 0x04, 0x00, 0x04, 0x00, 0x8E])
    }

    func testHypershiftOffMatchesSynapseCapture() {
        // Synapse: [01 04 01 00 00]
        let f = Razer.buttonAssignmentWrite(button: .button4, layer: .hypershift, binding: .off)
        XCTAssertEqual(Array(f[8..<13]), [0x01, 0x04, 0x01, 0x00, 0x00])
    }

    func testParseReadReply() {
        // Mouse reply for button 4 bound to Left Ctrl: [01 04 01 02 02 00 E0]
        let b = Razer.parseButtonAssignment([0x01, 0x04, 0x01, 0x02, 0x02, 0x00, 0xE0, 0, 0, 0])
        XCTAssertEqual(b, .key(usage: 0xE0))
        XCTAssertEqual(Razer.parseButtonAssignment([0x01, 0x05, 0x00, 0x01, 0x01, 0x05]), .button(.button5))
    }

    func testStampKeepsCRC() {
        let f = Razer.frame(class: 0x02, id: 0x8C, args: [1, 5, 0])
        let s = Razer.stamp(f, tid: 0x23)
        XCTAssertEqual(s[1], 0x03, "tid masked to 0x00...0x1F")
        XCTAssertEqual(s[88], Razer.crc(s))
        XCTAssertEqual(Razer.parse(s)?.tid, 0x03)
    }

    func testKeyComboMapping() {
        let k = KeyCombo(keyCode: UInt16(kVK_LeftArrow), mods: [.control], label: "")
        XCTAssertEqual(FirmwareBindings.binding(for: .keyStroke(k), turbo: .disabled),
                       .key(usage: 0x50, mods: Razer.HIDModifier.lCtrl))
        // fn + F11 (Show Desktop) needs the Mac fn modifier → app handles it.
        let fn = KeyCombo(keyCode: UInt16(kVK_F11), mods: [.function], label: "")
        XCTAssertNil(FirmwareBindings.binding(for: .keyStroke(fn), turbo: .disabled))
    }

    func testSidedModifiers() {
        let rc = SidedModifier(kind: .control, side: .right)
        XCTAssertEqual(FirmwareBindings.binding(for: .modifierKeys([rc], .hold), turbo: .disabled),
                       .key(usage: 0xE4))
        let lc = SidedModifier(kind: .control, side: .left), rs = SidedModifier(kind: .shift, side: .right)
        XCTAssertEqual(FirmwareBindings.binding(for: .modifierKeys([rs, lc], .hold), turbo: .disabled),
                       .key(usage: 0xE5, mods: Razer.HIDModifier.lCtrl))
    }

    func testHostOnlyActionsFallBackToDefault() {
        var m = ButtonMappings()
        m.mouseButton4 = .typeText("hi")
        m.mouseButton5 = .disabled
        let plan = Dictionary(uniqueKeysWithValues: FirmwareBindings.normalPlan(m).map { ($0.button, $0) })
        XCTAssertEqual(plan[.mouseButton4]?.binding, .button(.button4))
        XCTAssertEqual(plan[.mouseButton4]?.firmwareOwned, false)
        XCTAssertEqual(plan[.mouseButton5]?.binding, .off)
        XCTAssertEqual(plan[.mouseButton5]?.firmwareOwned, true)
        XCTAssertEqual(plan[.rightClick]?.binding, .button(.right))
    }

    func testMediaAndDPI() {
        XCTAssertEqual(FirmwareBindings.binding(for: .multimedia(.volumeUp), turbo: .disabled),
                       Razer.FnBinding(fn: .mediaKeys, data: [0x00, 0xE9]))
        XCTAssertEqual(FirmwareBindings.binding(for: .sensitivity(.nextStage), turbo: .disabled), .dpiCycleUp)
        XCTAssertNil(FirmwareBindings.binding(for: .sensitivity(.specificStage(2)), turbo: .disabled))
    }

    func testDPIButtonDefaultsAndHostTrigger() {
        var m = ButtonMappings()
        var plan = Dictionary(uniqueKeysWithValues: FirmwareBindings.normalPlan(m).map { ($0.button, $0) })
        XCTAssertEqual(plan[.dpiCycle]?.binding, .dpiCycleUp, "factory DPI cycle")
        m.dpiCycle = .keyStroke(KeyCombo(keyCode: UInt16(kVK_ANSI_B), mods: [], label: "B"))
        plan = Dictionary(uniqueKeysWithValues: FirmwareBindings.normalPlan(m).map { ($0.button, $0) })
        XCTAssertEqual(plan[.dpiCycle]?.binding, .key(usage: 0x05))
        XCTAssertEqual(plan[.dpiCycle]?.firmwareOwned, true)
        m.dpiCycle = .typeText("hi")
        plan = Dictionary(uniqueKeysWithValues: FirmwareBindings.normalPlan(m).map { ($0.button, $0) })
        XCTAssertEqual(plan[.dpiCycle]?.binding, .key(usage: 0x6F), "F20 so the app can see the press")
        XCTAssertEqual(plan[.dpiCycle]?.hostTrigger, KeyTrigger(keyCode: UInt16(kVK_F20), modsRaw: 0))
    }

    func testLegacyButtonsDecodeWithoutDPI() throws {
        let json = #"{"mouseButton4":{"kind":"disabled"},"triggers":{}}"#
        let m = try JSONDecoder().decode(ButtonMappings.self, from: Data(json.utf8))
        XCTAssertEqual(m.mouseButton4, .disabled)
        XCTAssertEqual(m.dpiCycle, .passthrough)
        XCTAssertTrue(m.turbo.isEmpty)
    }

    func testDPIStagesMatchSynapseCapture() {
        // Synapse: 04/06 [01 03 05 00 01 90 01 90 00 00 01 03 20 03 20 00 00 02 06 40 06 40 00 00 03 0C 80 0C 80 00 00 04 19 00 19 00 00 00]
        let f = Razer.dpiStagesWrite(active: 3, stages: [(400, 400), (800, 800), (1600, 1600), (3200, 3200), (6400, 6400)])
        let want: [UInt8] = [0x01, 0x03, 0x05,
                             0x00, 0x01, 0x90, 0x01, 0x90, 0x00, 0x00,
                             0x01, 0x03, 0x20, 0x03, 0x20, 0x00, 0x00,
                             0x02, 0x06, 0x40, 0x06, 0x40, 0x00, 0x00,
                             0x03, 0x0C, 0x80, 0x0C, 0x80, 0x00, 0x00,
                             0x04, 0x19, 0x00, 0x19, 0x00, 0x00, 0x00]
        XCTAssertEqual(f[5], 0x26)
        XCTAssertEqual(Array(f[8..<(8 + want.count)]), want)
    }

    func testHypershiftLayerMatchesSynapseCapture() {
        var m = ButtonMappings()
        m.mouseButton4 = .hypershiftKey
        // Synapse: Hypershift btn5 = Shift+Z → [01 05 01 02 02 02 1D]
        m.setHypershift(.keyStroke(KeyCombo(keyCode: UInt16(kVK_ANSI_Z), mods: [.shift], label: "⇧Z")), for: .mouseButton5)
        let hs = Dictionary(uniqueKeysWithValues: FirmwareBindings.hypershiftPlan(m).map { ($0.button, $0) })
        let f = Razer.buttonAssignmentWrite(button: .button5, layer: .hypershift, binding: hs[.mouseButton5]!.binding)
        XCTAssertEqual(Array(f[8..<15]), [0x01, 0x05, 0x01, 0x02, 0x02, 0x02, 0x1D])
        XCTAssertEqual(hs[.rightClick]?.binding, .button(.right), "unset slot keeps the factory function")
        var m2 = ButtonMappings(); m2.mouseButton4 = .passthrough
        XCTAssertEqual(FirmwareBindings.hypershiftPlan(m2).first { $0.button == .mouseButton5 }?.binding, .off,
                       "unset side-button slot is Off, like Synapse")
        XCTAssertEqual(hs[.mouseButton4]?.binding, Razer.FnBinding(fn: .hypershiftKey, data: [0x01]),
                       "Hypershift key stays Hypershift on its own layer")
        let normal = Dictionary(uniqueKeysWithValues: FirmwareBindings.normalPlan(m).map { ($0.button, $0) })
        XCTAssertEqual(normal[.mouseButton4]?.binding, Razer.FnBinding(fn: .hypershiftKey, data: [0x01]))
        XCTAssertFalse(FirmwareBindings.hypershiftSupports(.typeText("x")))
    }

    func testHypershiftButtonFactoryState() {
        // Mouse reads 01 39 00 0C 01 00 for the factory Hypershift button.
        var m = ButtonMappings()
        let n = FirmwareBindings.normalPlan(m).first { $0.button == .hypershift }!
        XCTAssertEqual(n.binding, Razer.FnBinding(fn: .hypershiftKey, data: [0x00]))
        XCTAssertFalse(n.firmwareOwned)
        let h = FirmwareBindings.hypershiftPlan(m).first { $0.button == .hypershift }!
        XCTAssertEqual(h.binding, n.binding, "stays Hypershift on its own layer")
        // Choosing "Razer Hypershift" for it again is the same factory state.
        m.hypershiftButton = .hypershiftKey
        XCTAssertEqual(FirmwareBindings.normalPlan(m).first { $0.button == .hypershift }!.binding, n.binding)
        // Remapped to a key → Hypershift layer no longer has an activator there.
        m.hypershiftButton = .keyStroke(KeyCombo(keyCode: UInt16(kVK_ANSI_Q), mods: [], label: "Q"))
        XCTAssertEqual(FirmwareBindings.normalPlan(m).first { $0.button == .hypershift }!.binding, .key(usage: 0x14))
        XCTAssertFalse(m.activatesHypershift(.hypershift))
    }

    func testTurboOfferedOnlyWhenFirmwareRepeats() {
        XCTAssertTrue(FirmwareBindings.supportsTurbo(.keyStroke(KeyCombo(keyCode: UInt16(kVK_ANSI_C), mods: [.command], label: "⌘C"))))
        XCTAssertTrue(FirmwareBindings.supportsTurbo(.mouseClick(.left)))
        XCTAssertFalse(FirmwareBindings.supportsTurbo(.multimedia(.volumeUp)))
        XCTAssertFalse(FirmwareBindings.supportsTurbo(.typeText("hi")))
        XCTAssertFalse(FirmwareBindings.supportsTurbo(.disabled))
    }

    func testHypershiftLayerCanRemapLeftClick() {
        var m = ButtonMappings()
        m.setHypershift(.mouseClick(.right), for: .leftClick)
        let hs = FirmwareBindings.hypershiftPlan(m)
        XCTAssertEqual(hs.first { $0.button == .leftClick }?.binding, .button(.right))
        XCTAssertNil(FirmwareBindings.normalPlan(m).first { $0.button == .leftClick })
        let bytes = Razer.buttonAssignmentWrite(button: .left, layer: .hypershift, binding: .button(.right))
        XCTAssertEqual(Array(bytes[8..<14]), [0x01, 0x01, 0x01, 0x01, 0x01, 0x02])
    }

    func testLinkStatusParsesSynapseReply() {
        // Captured from the receiver: one mouse (0x00B9) linked, one empty slot.
        let t = Razer.parseLinkStatus([0x02, 0x01, 0x00, 0xB9, 0x00, 0xFF, 0xFF, 0, 0, 0])
        XCTAssertEqual(t, [0x00B9: 0x01])
        XCTAssertNil(Razer.parseLinkStatus([0x09]))
    }

    func testLowPowerMatchesSynapseEncoding() {
        // Synapse wrote 0x0D for 5 % and reads it back as 5 %.
        XCTAssertEqual(Razer.lowPowerWrite(percent: 5)[8], 0x0D)
        XCTAssertEqual(Razer.lowPowerPercent(fromByte: 0x0D), 5)
        XCTAssertEqual(Razer.lowPowerWrite(percent: 100)[8], 0xFF)
        XCTAssertEqual(Razer.lowPowerPercent(fromByte: 0xFF), 100)
        let w = Razer.lowPowerWrite(percent: 15)
        XCTAssertEqual(Array(w[5...7]), [0x01, 0x07, 0x01])
    }

    func testDPIClutchMatchesSynapse() {
        // Synapse DPI_Clutch 400: fnId 6, [05 01 90 01 90]; verified on the mouse.
        let b = FirmwareBindings.binding(for: .sensitivity(.clutch(400)), turbo: .disabled)
        XCTAssertEqual(b, Razer.FnBinding(fn: .dpi, data: [0x05, 0x01, 0x90, 0x01, 0x90]))
        let w = Razer.buttonAssignmentWrite(button: .button5, binding: b!)
        XCTAssertEqual(Array(w[8..<18]), [0x01, 0x05, 0x00, 0x06, 0x05, 0x05, 0x01, 0x90, 0x01, 0x90])
        XCTAssertTrue(FirmwareBindings.hypershiftSupports(.sensitivity(.clutch(800))))
    }

    func testSwitchOffLightingDecision() {
        var l = LightingSettings()
        XCTAssertFalse(DeviceController.lightsShouldBeOff(l, displayAsleep: true, idleSeconds: 9999))
        l.offWhenDisplayOff = true
        XCTAssertTrue(DeviceController.lightsShouldBeOff(l, displayAsleep: true, idleSeconds: 0))
        XCTAssertFalse(DeviceController.lightsShouldBeOff(l, displayAsleep: false, idleSeconds: 9999))
        l.offWhenIdle = true; l.idleOffMinutes = 2
        XCTAssertFalse(DeviceController.lightsShouldBeOff(l, displayAsleep: false, idleSeconds: 119))
        XCTAssertTrue(DeviceController.lightsShouldBeOff(l, displayAsleep: false, idleSeconds: 120))
    }

    /// The firmware's F19 / F20 must match with or without the Fn flag
    /// (real keyboard reports may carry it), but not with real modifiers.
    func testHostTriggerIgnoresFnFlag() {
        let t = KeyTrigger(keyCode: UInt16(kVK_F20), modsRaw: 0)
        XCTAssertTrue(t.matches([]))
        XCTAssertTrue(t.matches([.maskSecondaryFn, .maskNonCoalesced]))
        XCTAssertFalse(t.matches([.maskCommand]))
        XCTAssertFalse(t.matches([.maskShift, .maskSecondaryFn]))
    }
}
