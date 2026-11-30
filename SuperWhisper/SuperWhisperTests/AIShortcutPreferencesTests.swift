import XCTest
import Carbon.HIToolbox
import Combine
@testable import SuperWhisper

final class AIShortcutPreferencesTests: XCTestCase {
    private var suiteName: String!
    private var isolatedDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "SuperWhisper.AIShortcutPreferencesTests.\(UUID().uuidString)"
        isolatedDefaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        isolatedDefaults.removePersistentDomain(forName: suiteName)
        isolatedDefaults = nil
        super.tearDown()
    }

    func testLegacyActionsKeepPromptsModelsEffortAndGainOriginalBindings() throws {
        let legacy = #"[{"id":"d","title":"Meu atalho","prompt":"Preservar {selection}","model":"modelo-personalizado","effort":"xhigh","anthropic":true,"outputMode":"copy"}]"#
        isolatedDefaults.set(legacy, forKey: "SW_AIShortcutActions")
        isolatedDefaults.set(true, forKey: "SW_AIShortcutsEnabled")
        let preferences = AIShortcutPreferences(defaults: isolatedDefaults)
        let migrated = try XCTUnwrap(preferences.action(for: "d"))
        XCTAssertEqual(migrated.title, "Meu atalho")
        XCTAssertEqual(migrated.prompt, "Preservar {selection}")
        XCTAssertEqual(migrated.model, "modelo-personalizado")
        XCTAssertEqual(migrated.effort, "xhigh")
        XCTAssertTrue(migrated.anthropic)
        XCTAssertEqual(migrated.outputMode, "copy")
        XCTAssertEqual(migrated.keyCode, 2)
        XCTAssertEqual(migrated.modifiers, UInt32(optionKey))
        XCTAssertEqual(preferences.action(for: "t")?.keyCode, 17)
        XCTAssertEqual(preferences.action(for: "p")?.keyCode, 35)
        XCTAssertTrue(preferences.enabled)
    }

    func testCustomActionAndChangedLegacyBindingSurviveReloadAndDeletion() throws {
        let preferences = AIShortcutPreferences(defaults: isolatedDefaults)
        let customID = preferences.createAction()
        let customIndex = try XCTUnwrap(preferences.actions.firstIndex { $0.id == customID })
        XCTAssertEqual(preferences.actions[customIndex].keyCode, 0)
        XCTAssertEqual(preferences.actions[customIndex].modifiers, 0)
        XCTAssertFalse(AIShortcutPreferences.actionConflictsWithDictation(action: preferences.actions[customIndex],
                                                                         keyCode: 0, modifiers: 0, customEnabled: true, forceF5: true))
        XCTAssertFalse(AIShortcutAction.isValidGlobalShortcut(keyCode: preferences.actions[customIndex].keyCode,
                                                            modifiers: preferences.actions[customIndex].modifiers))
        XCTAssertEqual(ShortcutRecorderView.displayString(keyCode: 0, modifiers: 0), "Sem combinação")
        preferences.actions[customIndex].prompt = "Prompt particular"
        preferences.actions[customIndex].model = "custom-model"
        preferences.actions[customIndex].effort = "max"
        try preferences.updateShortcut(id: customID, keyCode: 40, modifiers: UInt32(controlKey | shiftKey))
        try preferences.updateShortcut(id: "d", keyCode: 1, modifiers: UInt32(cmdKey | optionKey))

        let reloaded = AIShortcutPreferences(defaults: isolatedDefaults)
        XCTAssertEqual(reloaded.actions.count, 4)
        XCTAssertEqual(reloaded.action(for: customID), preferences.action(for: customID))
        XCTAssertEqual(reloaded.action(for: "d")?.keyCode, 1)
        XCTAssertEqual(reloaded.action(for: "d")?.modifiers, UInt32(cmdKey | optionKey))
        reloaded.removeAction(id: customID)
        reloaded.removeAction(id: "d")
        let afterDeletion = AIShortcutPreferences(defaults: isolatedDefaults)
        XCTAssertNil(afterDeletion.action(for: customID))
        XCTAssertNotNil(afterDeletion.action(for: "d"))
    }

    func testConflictingAndUnsafeBindingsAreRejectedWithoutChangingSavedAction() throws {
        let preferences = AIShortcutPreferences(defaults: isolatedDefaults)
        let originalAction = preferences.action(for: "d")
        XCTAssertThrowsError(try preferences.updateShortcut(id: "d", keyCode: 17, modifiers: UInt32(optionKey)))
        XCTAssertThrowsError(try preferences.updateShortcut(id: "d", keyCode: 18, modifiers: 0))
        XCTAssertThrowsError(try preferences.updateShortcut(id: "d", keyCode: 18, modifiers: UInt32(shiftKey)))
        XCTAssertThrowsError(try preferences.updateShortcut(id: "d", keyCode: UInt32.max, modifiers: UInt32(cmdKey)))
        XCTAssertEqual(preferences.action(for: "d"), originalAction)
        XCTAssertTrue(AIShortcutAction.isValidGlobalShortcut(keyCode: 0, modifiers: UInt32(optionKey | shiftKey)))
    }

    func testDictationCollisionValidationCoversEnablingResetAndExactF5Combination() throws {
        let preferences = AIShortcutPreferences(defaults: isolatedDefaults)
        try preferences.updateShortcut(id: "d", keyCode: 2, modifiers: UInt32(controlKey))
        XCTAssertThrowsError(try preferences.validateDictationBindings(keyCode: 2, modifiers: UInt32(controlKey),
                                                                      customEnabled: true, forceF5: true))
        XCTAssertNoThrow(try preferences.validateDictationBindings(keyCode: 2, modifiers: UInt32(controlKey),
                                                                 customEnabled: false, forceF5: true))
        try preferences.updateShortcut(id: "d", keyCode: 96, modifiers: UInt32(cmdKey))
        XCTAssertNoThrow(try preferences.validateDictationBindings(keyCode: 2, modifiers: UInt32(controlKey),
                                                                 customEnabled: true, forceF5: true))
        let customID = preferences.createAction()
        let actionIndex = try XCTUnwrap(preferences.actions.firstIndex { $0.id == customID })
        preferences.actions[actionIndex].keyCode = 96
        preferences.actions[actionIndex].modifiers = 0
        XCTAssertThrowsError(try preferences.validateDictationBindings(keyCode: 2, modifiers: UInt32(controlKey),
                                                                      customEnabled: true, forceF5: true))
        XCTAssertNoThrow(try preferences.validateDictationBindings(keyCode: 2, modifiers: UInt32(controlKey),
                                                                 customEnabled: true, forceF5: false))
    }

    func testLegacyEnabledAIReportsCollisionAndKeepsDictationAndAIPreferences() throws {
        isolatedDefaults.set(2, forKey: "SW_HotkeyKeyCode")
        isolatedDefaults.set(Int(optionKey), forKey: "SW_HotkeyModifiers")
        isolatedDefaults.set(true, forKey: "SW_CustomShortcutEnabled")
        isolatedDefaults.set(true, forKey: "SW_AIShortcutsEnabled")
        let preferences = AIShortcutPreferences(defaults: isolatedDefaults)
        XCTAssertTrue(preferences.enabled)
        XCTAssertTrue(preferences.shortcutStatus.contains("Ação D"))
        XCTAssertEqual(preferences.action(for: "d")?.keyCode, 2)
        XCTAssertEqual(preferences.action(for: "d")?.modifiers, UInt32(optionKey))
        XCTAssertEqual(isolatedDefaults.integer(forKey: "SW_HotkeyModifiers"), Int(optionKey))
        XCTAssertEqual(preferences.conflictingDictationActions(keyCode: 2, modifiers: UInt32(optionKey),
                                                              customEnabled: true, forceF5: true).map(\.id), ["d"])
    }

    func testActivationRejectsLegacyDictationCollisionUntilAIBindingIsChanged() throws {
        let preferences = AIShortcutPreferences(defaults: isolatedDefaults)
        XCTAssertThrowsError(try preferences.setEnabled(true, dictationKeyCode: 2, dictationModifiers: UInt32(optionKey),
                                                       customEnabled: true, forceF5: true))
        XCTAssertFalse(preferences.enabled)
        XCTAssertFalse(isolatedDefaults.bool(forKey: "SW_AIShortcutsEnabled"))
        try preferences.updateShortcut(id: "d", keyCode: 3, modifiers: UInt32(optionKey | cmdKey))
        try preferences.setEnabled(true, dictationKeyCode: 2, dictationModifiers: UInt32(optionKey), customEnabled: true, forceF5: true)
        XCTAssertTrue(preferences.enabled)
    }

    func testRecorderOwnershipTransfersWithoutReleasingAnotherRecorder() {
        let preferences = AIShortcutPreferences(defaults: isolatedDefaults)
        let firstOwner = UUID()
        let secondOwner = UUID()
        var suspensionStates: [Bool] = []
        let subscription = preferences.$isRecordingShortcut.dropFirst().sink { suspensionStates.append($0) }
        preferences.beginRecording(ownerID: firstOwner)
        XCTAssertEqual(preferences.recordingOwnerID, firstOwner)
        preferences.beginRecording(ownerID: secondOwner)
        preferences.endRecording(ownerID: firstOwner)
        XCTAssertTrue(preferences.isRecordingShortcut)
        XCTAssertEqual(preferences.recordingOwnerID, secondOwner)
        preferences.endRecording(ownerID: secondOwner)
        XCTAssertFalse(preferences.isRecordingShortcut)
        XCTAssertNil(preferences.recordingOwnerID)
        XCTAssertEqual(suspensionStates, [true, false])
        withExtendedLifetime(subscription) {}
    }
}
