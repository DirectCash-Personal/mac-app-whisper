import AppKit
import XCTest
@testable import SuperWhisper

final class DictationDeliveryTests: XCTestCase {
    func testDeliveryRequiresSameApplicationWindowFieldValueAndInsertionPoint() {
        let field = AXUIElementCreateApplication(999991)
        let window = AXUIElementCreateApplication(999992)
        let other = AXUIElementCreateApplication(999993)
        let range = CFRange(location: 3, length: 2)
        let destination = PasteService.Destination(applicationPID: 999990, element: field, window: window,
                                                    originalValue: "abcdef", selectedRange: range)
        XCTAssertTrue(destination.matches(applicationPID: 999990, element: field, window: window, value: "abcdef", range: range))
        XCTAssertFalse(destination.matches(applicationPID: 12, element: field, window: window, value: "abcdef", range: range))
        XCTAssertFalse(destination.matches(applicationPID: 999990, element: other, window: window, value: "abcdef", range: range))
        XCTAssertFalse(destination.matches(applicationPID: 999990, element: field, window: other, value: "abcdef", range: range))
        XCTAssertFalse(destination.matches(applicationPID: 999990, element: field, window: window, value: "abcXef", range: range))
        XCTAssertFalse(destination.matches(applicationPID: 999990, element: field, window: window, value: "abcdef", range: CFRange(location: 4, length: 0)))
    }

    func testInsertionAndUnicodeReplacementPreserveSurroundingText() {
        XCTAssertEqual(PasteService.replacingSelection(in: "Antes depois", range: CFRange(location: 6, length: 0), with: "novo "), "Antes novo depois")
        let original = "Antes ação depois"
        let range = (original as NSString).range(of: "ação")
        XCTAssertEqual(PasteService.replacingSelection(in: original, range: CFRange(location: range.location, length: range.length), with: "áudio"), "Antes áudio depois")
        XCTAssertNil(PasteService.replacingSelection(in: original, range: CFRange(location: Int.max, length: 0), with: "novo"))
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
