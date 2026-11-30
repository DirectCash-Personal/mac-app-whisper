import AppKit
import XCTest
@testable import SuperWhisper

final class AIShortcutPasteboardTests: XCTestCase {
    @MainActor func testNativePasteReceivesReplacementAndRestoresOriginalData() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let privateType = NSPasteboard.PasteboardType("com.superwhisper.test.original")
        board.setData(Data([0, 8, 255]), forType: privateType)
        try await AIShortcutPasteboard.withReplacement("novo", on: board) {
            XCTAssertEqual(board.string(forType: .string), "novo")
        }
        XCTAssertEqual(board.data(forType: privateType), Data([0, 8, 255]))
    }

    @MainActor func testLaterCopySurvivesFailedReplacement() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("anterior", forType: .string)
        do {
            try await AIShortcutPasteboard.withReplacement("resposta", on: board) {
                board.clearContents()
                board.setString("cópia mais recente", forType: .string)
                throw AISelectionError.selectionChanged
            }
            XCTFail("A origem recusou a substituição")
        } catch {}
        XCTAssertEqual(board.string(forType: .string), "cópia mais recente")
    }
}
