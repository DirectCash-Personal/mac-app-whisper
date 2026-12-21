import ApplicationServices
import XCTest
@testable import SuperWhisper

final class AIShortcutSelectionTests: XCTestCase {
    @MainActor func testConfirmationWaitsForWebEditorToSettleWithoutReapplying() async throws {
        var snapshots: [String?] = ["antes original depois", nil, "antes  depois", "antes novo\r\ntexto depois"]
        try await AISelectedText.confirmEdit(expected: "antes novo\ntexto depois", original: "antes original depois") { snapshots.removeFirst() }
        XCTAssertTrue(snapshots.isEmpty)
    }

    @MainActor func testWebKitAddsAParagraphTerminatorWhenReplacingTheSelection() async throws {
        try await AISelectedText.confirmEdit(expected: "Resposta final", original: "texto de teste", isWebEditor: true) {
            "Resposta final\n"
        }
    }

    @MainActor func testEmptyComposerConsumesItsPlaceholderLineBreakOnDictation() async throws {
        try await AISelectedText.confirmEdit(expected: "Primeiro\nSegundo\n", original: "\n", isWebEditor: true) {
            "Primeiro\nSegundo"
        }
    }

    func testParagraphConfirmationRejectsUnchangedDraftAndOtherDifferences() {
        let web = AISelectedText.EditConfirmation(expected: "Primeiro\nSegundo", original: "\n", isWebEditor: true)
        XCTAssertFalse(web.matches("\n"))
        XCTAssertFalse(web.matches("PrimeiroSegundo"))
        XCTAssertFalse(web.matches("Primeiro\nSegundo "))
        XCTAssertFalse(web.matches("Primeiro\nSegundo\n\n"))
        XCTAssertFalse(web.matches("Primeiro\nSegundoPrimeiro\nSegundo"))
        let unchanged = AISelectedText.EditConfirmation(expected: "texto", original: "texto\n", isWebEditor: true)
        XCTAssertFalse(unchanged.matches("texto\n"))
        let native = AISelectedText.EditConfirmation(expected: "texto", original: "outro", isWebEditor: false)
        XCTAssertFalse(native.matches("texto\n"))
    }

    @MainActor func testUnrelatedEditIsNeverConfirmed() async {
        do {
            try await AISelectedText.confirmEdit(expected: "antes novo depois", original: "antes original depois") { "outra coisa" }
            XCTFail("Não confirmar outro texto")
        } catch AISelectionError.unconfirmed {} catch { XCTFail(error.localizedDescription) }
    }

    @MainActor func testAXTimeoutStillRequiresConfirmationButDefiniteFailureStops() async throws {
        XCTAssertNoThrow(try AISelectedText.checkDispatch(.cannotComplete))
        XCTAssertThrowsError(try AISelectedText.checkDispatch(.attributeUnsupported))
        try await AISelectedText.confirmEdit(expected: "novo texto", original: "anterior") { "novo\u{00A0}texto" }
    }

    func testDelayedDictationCannotPasteIntoAnotherResponderAtDispatch() {
        var editor = AISelectedTextReplacementCapabilities(
            hasWindow: true, isSecure: false, hasAcceptedTextRole: true, hasOriginalValue: true,
            hasNumericSelectionRange: true, hasTextMarkerRange: true, hasTextMarkerContext: false,
            hasEditableAncestor: true, selectedTextIsWritable: true, valueIsWritable: true,
            isBrowserWebElement: true, hasChildren: true, hasNativePasteCommand: true, isDictation: true
        )
        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: editor), .unavailable)
        editor.supportsReplaceRange = true
        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: editor), .replaceRange)
        editor.supportsTextOperation = true
        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: editor), .textOperation)
    }

    func testRichWebSelectionPrefersPasteOverLossyNumericRange() {
        var editor = AISelectedTextReplacementCapabilities(
            hasWindow: true, isSecure: false, hasAcceptedTextRole: true, hasOriginalValue: true,
            hasNumericSelectionRange: true, hasTextMarkerRange: true, hasTextMarkerContext: false,
            hasEditableAncestor: true, selectedTextIsWritable: true, valueIsWritable: true,
            isBrowserWebElement: true, hasChildren: true, hasNativePasteCommand: true,
            preferEditorSelection: true, supportsReplaceRange: true
        )
        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: editor), .nativeRangePaste)
        editor.hasNativePasteCommand = false
        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: editor), .unavailable)
        editor.isDictation = true
        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: editor), .replaceRange)
    }

    func testMarkerSelectionInEditableWebContentUsesNativePasteWithoutValueOrNumericRange() {
        let capabilities = AISelectedTextReplacementCapabilities(
            hasWindow: true,
            isSecure: false,
            hasAcceptedTextRole: false,
            hasOriginalValue: false,
            hasNumericSelectionRange: false,
            hasTextMarkerRange: true,
            hasTextMarkerContext: true,
            hasEditableAncestor: true,
            selectedTextIsWritable: false,
            valueIsWritable: false,
            isBrowserWebElement: true,
            hasChildren: true
        )

        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: capabilities), .nativeMarkerPaste)
    }

    func testReadOnlyMarkerSelectionNeverEnablesNativePaste() {
        let capabilities = AISelectedTextReplacementCapabilities(
            hasWindow: true,
            isSecure: false,
            hasAcceptedTextRole: false,
            hasOriginalValue: false,
            hasNumericSelectionRange: false,
            hasTextMarkerRange: true,
            hasTextMarkerContext: true,
            hasEditableAncestor: false,
            selectedTextIsWritable: false,
            valueIsWritable: false,
            isBrowserWebElement: true,
            hasChildren: true
        )

        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: capabilities), .unavailable)
    }

    func testMarkerPasteRequiresContextForPostEditValidation() {
        let capabilities = AISelectedTextReplacementCapabilities(
            hasWindow: true,
            isSecure: false,
            hasAcceptedTextRole: false,
            hasOriginalValue: false,
            hasNumericSelectionRange: false,
            hasTextMarkerRange: true,
            hasTextMarkerContext: false,
            hasEditableAncestor: true,
            selectedTextIsWritable: false,
            valueIsWritable: false,
            isBrowserWebElement: true,
            hasChildren: true
        )

        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: capabilities), .unavailable)
    }

    func testBrowserPlainFieldUsesFullValueInsteadOfDeceptiveSelectedTextSetter() {
        let capabilities = AISelectedTextReplacementCapabilities(
            hasWindow: true,
            isSecure: false,
            hasAcceptedTextRole: true,
            hasOriginalValue: true,
            hasNumericSelectionRange: true,
            hasTextMarkerRange: true,
            hasTextMarkerContext: true,
            hasEditableAncestor: true,
            selectedTextIsWritable: true,
            valueIsWritable: true,
            isBrowserWebElement: true,
            isKnownPlainWebControl: true,
            hasChildren: false
        )

        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: capabilities), .fullValue)
    }

    func testRichWebControlNeverUsesFullValueEvenWhenAccessibilityReportsNoChildren() {
        let capabilities = AISelectedTextReplacementCapabilities(
            hasWindow: true,
            isSecure: false,
            hasAcceptedTextRole: true,
            hasOriginalValue: true,
            hasNumericSelectionRange: true,
            hasTextMarkerRange: true,
            hasTextMarkerContext: false,
            hasEditableAncestor: true,
            selectedTextIsWritable: true,
            valueIsWritable: true,
            isBrowserWebElement: true,
            isKnownPlainWebControl: false,
            hasChildren: false
        )

        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: capabilities), .nativeRangePaste)
    }

    func testReadOnlyNumericControlDoesNotBorrowTheApplicationPasteCommand() {
        let capabilities = AISelectedTextReplacementCapabilities(
            hasWindow: true, isSecure: false, hasAcceptedTextRole: true, hasOriginalValue: true,
            hasNumericSelectionRange: true, hasTextMarkerRange: false, hasTextMarkerContext: false,
            hasEditableAncestor: false, selectedTextIsWritable: false, valueIsWritable: false,
            isBrowserWebElement: true, hasChildren: true
        )
        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: capabilities), .unavailable)
    }

    func testNativeTextControlUsesSelectedTextSetter() {
        let capabilities = AISelectedTextReplacementCapabilities(
            hasWindow: true,
            isSecure: false,
            hasAcceptedTextRole: true,
            hasOriginalValue: true,
            hasNumericSelectionRange: true,
            hasTextMarkerRange: false,
            hasTextMarkerContext: false,
            hasEditableAncestor: false,
            selectedTextIsWritable: true,
            valueIsWritable: true,
            isBrowserWebElement: false,
            hasChildren: false
        )

        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: capabilities), .selectedText)
    }

    func testSecureOrUnanchoredSelectionIsUnavailable() {
        let secure = AISelectedTextReplacementCapabilities(
            hasWindow: true,
            isSecure: true,
            hasAcceptedTextRole: true,
            hasOriginalValue: true,
            hasNumericSelectionRange: true,
            hasTextMarkerRange: true,
            hasTextMarkerContext: true,
            hasEditableAncestor: true,
            selectedTextIsWritable: true,
            valueIsWritable: true,
            isBrowserWebElement: false,
            hasChildren: false
        )
        let withoutWindow = AISelectedTextReplacementCapabilities(
            hasWindow: false,
            isSecure: false,
            hasAcceptedTextRole: true,
            hasOriginalValue: true,
            hasNumericSelectionRange: true,
            hasTextMarkerRange: true,
            hasTextMarkerContext: true,
            hasEditableAncestor: true,
            selectedTextIsWritable: true,
            valueIsWritable: true,
            isBrowserWebElement: false,
            hasChildren: false
        )

        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: secure), .unavailable)
        XCTAssertEqual(AISelectedTextReplacementStrategy.choose(for: withoutWindow), .unavailable)
    }

    func testTextMarkerIdentityComparesContentsInsteadOfObjectIdentity() {
        let startBytes: [UInt8] = [1, 2, 3, 4]
        let endBytes: [UInt8] = [5, 6, 7, 8]
        let movedEndBytes: [UInt8] = [5, 6, 7, 9]
        let first = makeMarkerRange(start: startBytes, end: endBytes)
        let equivalent = makeMarkerRange(start: startBytes, end: endBytes)
        let moved = makeMarkerRange(start: startBytes, end: movedEndBytes)

        XCTAssertTrue(AISelectedTextMarkerIdentity.matches(first, equivalent))
        XCTAssertFalse(AISelectedTextMarkerIdentity.matches(first, moved))
    }

    func testCollapsedNumericSelectionIsRestoredOnlyAtOriginalBoundary() {
        let captured = CFRange(location: 6, length: 5)

        XCTAssertEqual(AISelectedTextSelectionRestoreDecision.choose(
            captured: captured, current: CFRange(location: 6, length: 0), selectedTextIsEmpty: true
        ), .restore)
        XCTAssertEqual(AISelectedTextSelectionRestoreDecision.choose(
            captured: captured, current: CFRange(location: 11, length: 0), selectedTextIsEmpty: true
        ), .restore)
        XCTAssertEqual(AISelectedTextSelectionRestoreDecision.choose(
            captured: captured, current: captured, selectedTextIsEmpty: false
        ), .alreadySelected)
        XCTAssertEqual(AISelectedTextSelectionRestoreDecision.choose(
            captured: captured, current: CFRange(location: 8, length: 0), selectedTextIsEmpty: true
        ), .reject)
        XCTAssertEqual(AISelectedTextSelectionRestoreDecision.choose(
            captured: captured, current: CFRange(location: 6, length: 2), selectedTextIsEmpty: false
        ), .reject)
    }

    func testCollapsedMarkerSelectionMatchesOnlyOriginalStartOrEnd() {
        let captured = makeMarkerRange(start: [1], end: [5])
        let atStart = makeMarkerRange(start: [1], end: [1])
        let atEnd = makeMarkerRange(start: [5], end: [5])
        let elsewhere = makeMarkerRange(start: [3], end: [3])

        XCTAssertTrue(AISelectedTextMarkerIdentity.isCollapsed(atBoundaryOf: captured, current: atStart))
        XCTAssertTrue(AISelectedTextMarkerIdentity.isCollapsed(atBoundaryOf: captured, current: atEnd))
        XCTAssertFalse(AISelectedTextMarkerIdentity.isCollapsed(atBoundaryOf: captured, current: elsewhere))
    }

    private func makeMarkerRange(start: [UInt8], end: [UInt8]) -> AXTextMarkerRange {
        let startMarker = start.withUnsafeBufferPointer {
            AXTextMarkerCreate(nil, $0.baseAddress!, $0.count)
        }
        let endMarker = end.withUnsafeBufferPointer {
            AXTextMarkerCreate(nil, $0.baseAddress!, $0.count)
        }
        return AXTextMarkerRangeCreate(nil, startMarker, endMarker)
    }
}
