import XCTest
@testable import VoiceInputCore

final class HotkeyStateMachineTests: XCTestCase {
    private let space = HotkeyStateMachine.spaceKeyCode
    private let keyA: Int64 = 0

    func testOptionSpaceDownEmitsPressedAndSwallows() {
        var m = HotkeyStateMachine()
        let out = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        XCTAssertEqual(out, .init(event: .pressed, swallow: true))
        XCTAssertTrue(m.isActive)
    }

    func testSpaceWithoutOptionPassesThrough() {
        var m = HotkeyStateMachine()
        let down = m.handle(.keyDown(keyCode: space, optionHeld: false, isRepeat: false))
        XCTAssertEqual(down, .init(event: nil, swallow: false))
        let up = m.handle(.keyUp(keyCode: space))
        XCTAssertEqual(up, .init(event: nil, swallow: false))
        XCTAssertFalse(m.isActive)
    }

    func testAutoRepeatIsIgnoredButSwallowed() {
        var m = HotkeyStateMachine()
        _ = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        for _ in 0..<3 {
            let out = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: true))
            XCTAssertEqual(out, .init(event: nil, swallow: true))
        }
        XCTAssertTrue(m.isActive)
    }

    func testReleaseViaSpaceUp() {
        var m = HotkeyStateMachine()
        _ = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        let out = m.handle(.keyUp(keyCode: space))
        XCTAssertEqual(out, .init(event: .released, swallow: true))
        XCTAssertFalse(m.isActive)
    }

    func testReleaseViaOptionUpThenSpaceUpIsSwallowedWithoutSecondRelease() {
        var m = HotkeyStateMachine()
        _ = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        let optionUp = m.handle(.flagsChanged(optionHeld: false))
        XCTAssertEqual(optionUp, .init(event: .released, swallow: false))
        XCTAssertFalse(m.isActive)
        let spaceUp = m.handle(.keyUp(keyCode: space))
        XCTAssertEqual(spaceUp, .init(event: nil, swallow: true))
    }

    func testCanPressAgainAfterRelease() {
        var m = HotkeyStateMachine()
        _ = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        _ = m.handle(.keyUp(keyCode: space))
        let out = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        XCTAssertEqual(out, .init(event: .pressed, swallow: true))
    }

    func testUnrelatedKeysAreIgnored() {
        var m = HotkeyStateMachine()
        XCTAssertEqual(m.handle(.keyDown(keyCode: keyA, optionHeld: true, isRepeat: false)),
                       .init(event: nil, swallow: false))
        XCTAssertEqual(m.handle(.keyUp(keyCode: keyA)), .init(event: nil, swallow: false))
        XCTAssertEqual(m.handle(.flagsChanged(optionHeld: true)), .init(event: nil, swallow: false))
        XCTAssertEqual(m.handle(.flagsChanged(optionHeld: false)), .init(event: nil, swallow: false))
        XCTAssertFalse(m.isActive)
    }

    func testUnrelatedKeyWhileActiveDoesNotRelease() {
        var m = HotkeyStateMachine()
        _ = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        XCTAssertEqual(m.handle(.keyDown(keyCode: keyA, optionHeld: true, isRepeat: false)),
                       .init(event: nil, swallow: false))
        XCTAssertEqual(m.handle(.keyUp(keyCode: keyA)), .init(event: nil, swallow: false))
        XCTAssertTrue(m.isActive)
    }

    func testResetEmitsReleasedOnlyWhenActive() {
        var m = HotkeyStateMachine()
        XCTAssertNil(m.reset())
        _ = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        XCTAssertEqual(m.reset(), .released)
        XCTAssertFalse(m.isActive)
    }

    func testResetKeepingSpaceSwallowsRepeatsUntilKeyUp() {
        var m = HotkeyStateMachine()
        _ = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        XCTAssertEqual(m.reset(keepSwallowingSpace: true), .released)
        XCTAssertFalse(m.isActive)
        for _ in 0..<3 {
            XCTAssertEqual(m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: true)),
                           .init(event: nil, swallow: true))
        }
        XCTAssertEqual(m.handle(.keyUp(keyCode: space)), .init(event: nil, swallow: true))
        // Space is released: further Space passes through again.
        XCTAssertEqual(m.handle(.keyDown(keyCode: space, optionHeld: false, isRepeat: false)),
                       .init(event: nil, swallow: false))
    }

    func testPlainResetStopsSwallowingSpace() {
        var m = HotkeyStateMachine()
        _ = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        _ = m.reset()
        XCTAssertEqual(m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: true)),
                       .init(event: nil, swallow: false))
    }

    func testFreshPressAfterMissedKeyUpStartsOver() {
        var m = HotkeyStateMachine()
        _ = m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false))
        _ = m.reset(keepSwallowingSpace: true)
        // The keyUp was lost; a new non-repeat press must still produce .pressed.
        XCTAssertEqual(m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false)),
                       .init(event: .pressed, swallow: true))
        XCTAssertTrue(m.isActive)
    }

    func testPressedPrecedesReleasedInSequence() {
        var m = HotkeyStateMachine()
        let events = [
            m.handle(.keyDown(keyCode: space, optionHeld: true, isRepeat: false)),
            m.handle(.keyUp(keyCode: space)),
        ].compactMap(\.event)
        XCTAssertEqual(events, [.pressed, .released])
    }
}
