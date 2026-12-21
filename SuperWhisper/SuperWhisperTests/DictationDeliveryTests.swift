import AppKit
import XCTest
@testable import SuperWhisper

final class DictationDeliveryTests: XCTestCase {
    func testDeliveryRequiresSameApplicationWindowFieldValueAndInsertionPoint() {
        let field = AXUIElementCreateApplication(999991)
        let window = AXUIElementCreateApplication(999992)
        let other = AXUIElementCreateApplication(999993)
        let range = CFRange(location: 3, length: 2)
        let destination = PasteService.NumericTarget(applicationPID: 999990, element: field, window: window,
                                                    originalValue: "abcdef", selectedRange: range)
        XCTAssertTrue(destination.matches(applicationPID: 999990, element: field, window: window, value: "abcdef", range: range))
        XCTAssertFalse(destination.matches(applicationPID: 12, element: field, window: window, value: "abcdef", range: range))
        XCTAssertFalse(destination.matches(applicationPID: 999990, element: other, window: window, value: "abcdef", range: range))
        XCTAssertFalse(destination.matches(applicationPID: 999990, element: field, window: other, value: "abcdef", range: range))
        XCTAssertFalse(destination.matches(applicationPID: 999990, element: field, window: window, value: "abcXef", range: range))
        XCTAssertFalse(destination.matches(applicationPID: 999990, element: field, window: window, value: "abcdef", range: CFRange(location: 4, length: 0)))
    }

    func testInsertionAndUnicodeReplacementPreserveSurroundingText() {
        XCTAssertEqual(AIShortcutPrompt.replacingSelection(in: "Antes depois", range: CFRange(location: 6, length: 0), selectedText: "", replacement: "novo "), "Antes novo depois")
        let original = "Antes ação depois"
        let range = (original as NSString).range(of: "ação")
        XCTAssertEqual(AIShortcutPrompt.replacingSelection(in: original, range: CFRange(location: range.location, length: range.length), selectedText: "ação", replacement: "áudio"), "Antes áudio depois")
        XCTAssertNil(AIShortcutPrompt.replacingSelection(in: original, range: CFRange(location: Int.max, length: 0), selectedText: "", replacement: "novo"))
    }

    @MainActor func testDictationCopiesAndEditsTheCapturedDestinationWithoutStealingFocus() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let destination = RecordingDestination()
        let result = try await PasteService(pasteboard: board)
            .deliverDictation("Ditado", to: destination, autoPaste: true)
        XCTAssertTrue(result.copied && result.inserted)
        XCTAssertEqual(destination.edits, ["Ditado"])
        XCTAssertEqual(destination.restores, 0)
        XCTAssertEqual(board.string(forType: .string), "Ditado")
    }

    @MainActor func testDeliveryCopiesWhenAutoPasteIsDisabled() async throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("DictationDeliveryTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        let result = try await PasteService(pasteboard: pasteboard)
            .deliverDictation("Texto do ditado", to: nil, autoPaste: false)

        XCTAssertEqual(pasteboard.string(forType: .string), "Texto do ditado")
        XCTAssertTrue(result.copied)
        XCTAssertFalse(result.inserted)
        XCTAssertNil(result.copyError)
        XCTAssertNil(result.insertionError)
    }

    @MainActor func testDeliveryKeepsAutomaticCopyWhenDestinationIsUnavailable() async throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("DictationDeliveryTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        let result = try await PasteService(pasteboard: pasteboard)
            .deliverDictation("Texto recuperável", to: nil, autoPaste: true)

        XCTAssertEqual(pasteboard.string(forType: .string), "Texto recuperável")
        XCTAssertTrue(result.copied)
        XCTAssertFalse(result.inserted)
        XCTAssertNil(result.copyError)
        XCTAssertEqual(result.insertionError, .unavailable)
        XCTAssertEqual(result.message, "Texto copiado. O campo de destino está indisponível.")
    }

    func testDeliveryResultSeparatesCopyFailureFromInsertionFailure() {
        let copyFailure = PasteService.DictationDeliveryResult(
            copied: false, inserted: true, copyError: .copyUnavailable, insertionError: nil
        )
        let insertionFailure = PasteService.DictationDeliveryResult(
            copied: true, inserted: false, copyError: nil, insertionError: .changed
        )

        XCTAssertTrue(copyFailure.needsCopy)
        XCTAssertEqual(copyFailure.message, "Texto inserido. Não foi possível copiar o texto.")
        XCTAssertFalse(insertionFailure.needsCopy)
        XCTAssertEqual(insertionFailure.message, "Texto copiado. O campo ou a seleção mudou.")
    }

    func testManualRecoveryCopyRunsDismissalAfterCopySucceeds() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("DictationDeliveryTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        var dismissed = false

        try SuccessView.copyRecoveryText("Texto recuperado", to: pasteboard) {
            dismissed = true
        }

        XCTAssertEqual(pasteboard.string(forType: .string), "Texto recuperado")
        XCTAssertTrue(dismissed)
    }

    @MainActor func testUnavailableDestinationRejectsDelivery() async {
        do {
            try await PasteService().pasteText("Teste", to: nil)
            XCTFail("Um destino inexistente não pode receber texto")
        } catch {
            XCTAssertTrue(error is PasteService.DeliveryError)
        }
    }
}
