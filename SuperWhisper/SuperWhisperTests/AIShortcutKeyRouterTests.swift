import XCTest
import Carbon.HIToolbox
@testable import SuperWhisper

final class AIShortcutKeyRouterTests: XCTestCase {
    private let option = UInt32(optionKey)
    private let commandShift = UInt32(cmdKey | shiftKey)

    private func action(_ identifier: String, keyCode: UInt32, modifiers: UInt32) -> AIShortcutAction {
        AIShortcutAction(id: identifier, title: identifier, prompt: "Revise {selection}", model: "gpt-6.2-sol",
                         effort: "low", anthropic: false, outputMode: "preview", keyCode: keyCode, modifiers: modifiers)
    }

    func testOriginalDTPBindingsInvokeTheirSavedAction() {
        for (keyCode, identifier) in [(UInt32(2), "d"), (17, "t"), (35, "p")] {
            var router = AIShortcutKeyRouter()
            XCTAssertEqual(router.route(keyCode: keyCode, modifiers: option, isKeyDown: true, isKeyUp: false,
                                        bindings: AIShortcutAction.initialActions, enabled: true, isRecording: false),
                           .invoke(identifier))
            XCTAssertEqual(router.route(keyCode: keyCode, modifiers: 0, isKeyDown: false, isKeyUp: true,
                                        bindings: [], enabled: true, isRecording: false), .consume)
            XCTAssertFalse(router.hasPressedKeys)
        }
    }

    func testCustomCombinationUsesSavedIdentifierWithoutFixedMapping() {
        var router = AIShortcutKeyRouter()
        let bindings = [action("custom-action", keyCode: 38, modifiers: commandShift)]
        XCTAssertEqual(router.route(keyCode: 38, modifiers: commandShift, isKeyDown: true, isKeyUp: false,
                                    bindings: bindings, enabled: true, isRecording: false), .invoke("custom-action"))
    }

    func testDuplicateCombinationsPassBothPressAndRelease() {
        var router = AIShortcutKeyRouter()
        let bindings = [action("first", keyCode: 2, modifiers: option), action("second", keyCode: 2, modifiers: option)]
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option, isKeyDown: true, isKeyUp: false,
                                    bindings: bindings, enabled: true, isRecording: false), .pass)
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option, isKeyDown: false, isKeyUp: true,
                                    bindings: bindings, enabled: true, isRecording: false), .pass)
        XCTAssertFalse(router.hasPressedKeys)
        XCTAssertNotNil(AIShortcutKeyRouter.configurationError(for: bindings))
    }

    func testNormalTypingAndShiftOnlyBindingAreNeverConsumed() {
        for modifiers in [UInt32(0), UInt32(shiftKey)] {
            var router = AIShortcutKeyRouter()
            let bindings = [action("invalid", keyCode: 2, modifiers: modifiers)]
            XCTAssertEqual(router.route(keyCode: 2, modifiers: modifiers, isKeyDown: true, isKeyUp: false,
                                        bindings: bindings, enabled: true, isRecording: false), .pass)
            XCTAssertFalse(router.hasPressedKeys)
        }
    }

    func testUnregisteredKeysAndExtraModifiersPassThrough() {
        var router = AIShortcutKeyRouter()
        let bindings = AIShortcutAction.initialActions
        XCTAssertEqual(router.route(keyCode: 38, modifiers: option, isKeyDown: true, isKeyUp: false,
                                    bindings: bindings, enabled: true, isRecording: false), .pass)
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option | UInt32(shiftKey), isKeyDown: true, isKeyUp: false,
                                    bindings: bindings, enabled: true, isRecording: false), .pass)
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option, isKeyDown: true, isKeyUp: false,
                                    hasAdditionalModifiers: true, bindings: bindings, enabled: true, isRecording: false), .pass)
    }

    func testRecorderReceivesConfiguredShortcutWithoutInvokingIt() {
        var router = AIShortcutKeyRouter()
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option, isKeyDown: true, isKeyUp: false,
                                    bindings: AIShortcutAction.initialActions, enabled: true, isRecording: true), .pass)
        // Saving the recorder changes its state before this same physical key is released.
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option, isKeyDown: false, isKeyUp: true,
                                    bindings: AIShortcutAction.initialActions, enabled: true, isRecording: false), .pass)
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option, isKeyDown: true, isKeyUp: false, isRepeat: true,
                                    bindings: AIShortcutAction.initialActions, enabled: true, isRecording: false), .pass)
    }

    func testConsumedRepeatAndReleaseStayConsumedAfterDisablingOrStartingRecorder() {
        var router = AIShortcutKeyRouter()
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option, isKeyDown: true, isKeyUp: false,
                                    bindings: AIShortcutAction.initialActions, enabled: true, isRecording: false), .invoke("d"))
        XCTAssertEqual(router.route(keyCode: 2, modifiers: 0, isKeyDown: true, isKeyUp: false, isRepeat: true,
                                    bindings: [], enabled: false, isRecording: true), .consume)
        XCTAssertEqual(router.route(keyCode: 2, modifiers: 0, isKeyDown: false, isKeyUp: true,
                                    bindings: [], enabled: false, isRecording: true), .consume)
        XCTAssertFalse(router.hasPressedKeys)
    }

    func testTwoHeldBindingsEachConsumeTheirOwnRelease() {
        var router = AIShortcutKeyRouter()
        let bindings = AIShortcutAction.initialActions
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option, isKeyDown: true, isKeyUp: false,
                                    bindings: bindings, enabled: true, isRecording: false), .invoke("d"))
        XCTAssertEqual(router.route(keyCode: 17, modifiers: option, isKeyDown: true, isKeyUp: false,
                                    bindings: bindings, enabled: true, isRecording: false), .invoke("t"))
        XCTAssertEqual(router.route(keyCode: 2, modifiers: 0, isKeyDown: false, isKeyUp: true,
                                    bindings: bindings, enabled: true, isRecording: false), .consume)
        XCTAssertTrue(router.hasPressedKeys)
        XCTAssertEqual(router.route(keyCode: 17, modifiers: 0, isKeyDown: false, isKeyUp: true,
                                    bindings: bindings, enabled: true, isRecording: false), .consume)
        XCTAssertFalse(router.hasPressedKeys)
    }

    func testDisabledBindingAndUnownedRepeatPreserveTyping() {
        var router = AIShortcutKeyRouter()
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option, isKeyDown: true, isKeyUp: false,
                                    bindings: AIShortcutAction.initialActions, enabled: false, isRecording: false), .pass)
        XCTAssertEqual(router.route(keyCode: 2, modifiers: option, isKeyDown: true, isKeyUp: false, isRepeat: true,
                                    bindings: AIShortcutAction.initialActions, enabled: true, isRecording: false), .pass)
    }

    func testEventModifiersMatchCarbonStoredBindingsAndIgnoreCapsLockState() {
        XCTAssertEqual(AIShortcutKeyRouter.carbonModifiers(for: [.maskCommand, .maskShift, .maskAlphaShift]), commandShift)
        XCTAssertEqual(AIShortcutKeyRouter.carbonModifiers(for: [.maskControl, .maskAlternate]), UInt32(controlKey | optionKey))
        XCTAssertNil(AIShortcutKeyRouter.configurationError(for: AIShortcutAction.initialActions))
    }
}
