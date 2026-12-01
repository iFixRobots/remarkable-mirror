import XCTest
@testable import ReMarkableMirror

final class TabletInputTests: XCTestCase {
    func testModifierFlagsChangedUsesExplicitPressedStateWithoutDrift() {
        var reducer = TabletInputReducer(mode: .touchAndType)
        let leftShift = TabletHardwareKey(
            macKeyCode: 56,
            charactersIgnoringModifiers: nil,
            modifiers: [.shift]
        )

        let downEvent = reducer.modifierFlagsChanged(leftShift, isPressed: true)
        XCTAssertNotNil(downEvent)
        XCTAssertTrue(reducer.hasHeldKey(macKeyCode: 56))

        // Duplicate pressed=true notification must not toggle key off.
        XCTAssertNil(reducer.modifierFlagsChanged(leftShift, isPressed: true))
        XCTAssertTrue(reducer.hasHeldKey(macKeyCode: 56))

        let upEvent = reducer.modifierFlagsChanged(leftShift, isPressed: false)
        XCTAssertNotNil(upEvent)
        XCTAssertFalse(reducer.hasHeldKey(macKeyCode: 56))

        // Duplicate pressed=false notification must not spuriously re-press key.
        XCTAssertNil(reducer.modifierFlagsChanged(leftShift, isPressed: false))
    }

    func testHardwareTextPolicySuppressesPlainHardwareEchoButAllowsComposition() {
        XCTAssertFalse(
            TabletHardwareTextPolicy.shouldEmitCommit(
                "a",
                directHardwareCharacters: "a",
                beganWithMarkedText: false,
                wasMarkedText: false
            )
        )
        XCTAssertTrue(
            TabletHardwareTextPolicy.shouldEmitCommit(
                "á",
                directHardwareCharacters: "a",
                beganWithMarkedText: true,
                wasMarkedText: false
            )
        )
    }

    func testActiveCommandFailureMapsEOFToRetryableConnectionClosed() {
        let eofFailure = RMM1InputSession.activeCommandFailure(from: RMM1InputLineError.endOfFile)
        XCTAssertEqual(eofFailure.kind, .connectionClosed)
        XCTAssertFalse(eofFailure.isPersistent)

        let protocolFailure = RMM1InputSession.activeCommandFailure(from: RMM1InputLineError.lineTooLong)
        XCTAssertEqual(protocolFailure.kind, .protocolMismatch)
        XCTAssertTrue(protocolFailure.isPersistent)
    }
}
