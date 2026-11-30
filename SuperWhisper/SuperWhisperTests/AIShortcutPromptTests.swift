import XCTest
@testable import SuperWhisper

final class AIShortcutPromptTests: XCTestCase {
    func testMissingSelectionNeverReadsUnrelatedClipboard() {
        var clipboardReads = 0
        XCTAssertThrowsError(try AIShortcutPrompt.prepare(template: "Corrija {selection}", selection: nil) {
            clipboardReads += 1
            return "texto de outra pessoa"
        })
        XCTAssertEqual(clipboardReads, 0)
    }

    func testMissingSelectionWithBothMarkersRejectsBeforeReadingClipboard() {
        var clipboardReads = 0
        XCTAssertThrowsError(try AIShortcutPrompt.prepare(template: "{selection} {clipboard}", selection: "") {
            clipboardReads += 1
            return "texto alheio"
        })
        XCTAssertEqual(clipboardReads, 0)
    }

    func testClipboardOnlyTemplateUsesOnlyExplicitClipboardSource() throws {
        var clipboardReads = 0
        let prompt = try AIShortcutPrompt.prepare(template: "Revise {clipboard}", selection: nil) {
            clipboardReads += 1
            return "conteúdo escolhido"
        }
        XCTAssertEqual(prompt, "Revise conteúdo escolhido")
        XCTAssertEqual(clipboardReads, 1)
        XCTAssertFalse(AIShortcutPrompt.requiresSelection(template: "Revise {clipboard}"))
    }

    func testUTF16SourceRejectsMissingAndOutOfBoundsRanges() {
        XCTAssertNil(AIShortcutPrompt.selection(in: "texto alheio", range: CFRange(location: 0, length: 0)))
        XCTAssertNil(AIShortcutPrompt.selection(in: "texto", range: CFRange(location: Int.max, length: 1)))
        XCTAssertEqual(AIShortcutPrompt.selection(in: "texto ação", range: CFRange(location: 6, length: 4)), "ação")
    }

    func testReplacementPreservesTextOutsideUTF16Selection() {
        let originalValue = "Antes ação depois"
        let range = (originalValue as NSString).range(of: "ação")
        XCTAssertEqual(AIShortcutPrompt.replacingSelection(in: originalValue,
                                                          range: CFRange(location: range.location, length: range.length),
                                                          selectedText: "ação", replacement: "revisão"),
                       "Antes revisão depois")
    }

    func testReplacementRefusesChangedOrInvalidSelection() {
        XCTAssertNil(AIShortcutPrompt.replacingSelection(in: "texto atualizado", range: CFRange(location: 0, length: 5),
                                                        selectedText: "outro", replacement: "novo"))
        XCTAssertNil(AIShortcutPrompt.replacingSelection(in: "texto", range: CFRange(location: -1, length: 5),
                                                        selectedText: "texto", replacement: "novo"))
        XCTAssertNil(AIShortcutPrompt.replacingSelection(in: "texto", range: CFRange(location: 0, length: Int.max),
                                                        selectedText: "texto", replacement: "novo"))
    }

    func testSelectionCannotExpandClipboardPlaceholder() {
        XCTAssertEqual(
            AIShortcutPrompt.render(template: "Revise {selection}",
                                    selection: "Texto com {clipboard}", clipboard: "conteúdo privado"),
            "Revise Texto com {clipboard}"
        )
    }

    func testClipboardCannotExpandSelectionPlaceholder() {
        XCTAssertEqual(
            AIShortcutPrompt.render(template: "{selection}\n{clipboard}",
                                    selection: "seleção", clipboard: "{selection}"),
            "seleção\n{selection}"
        )
    }

    func testTemplateWithoutSelectionAppendsEntireSelection() {
        XCTAssertEqual(
            AIShortcutPrompt.render(template: "Corrija a gramática.",
                                    selection: "Texto\ncom várias linhas.", clipboard: ""),
            "Corrija a gramática.\n\nTexto\ncom várias linhas."
        )
    }

    func testRepeatedMarkersAndUnicodePreserveSourceText() {
        XCTAssertEqual(
            AIShortcutPrompt.render(template: "Português {selection} e {selectedText}, {clipboard}",
                                    selection: "ação {unknown}", clipboard: "área"),
            "Português ação {unknown} e ação {unknown}, área"
        )
    }
}
