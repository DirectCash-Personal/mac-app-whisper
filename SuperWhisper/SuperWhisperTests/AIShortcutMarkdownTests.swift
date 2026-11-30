import XCTest
@testable import SuperWhisper

final class AIShortcutMarkdownTests: XCTestCase {
    func testPlainTextKeepsLineBreaksAndLiteralPipes() {
        XCTAssertEqual(AIShortcutMarkdown.blocks(from: "Primeira linha\nSegunda | linha"), [
            .paragraph("Primeira linha\nSegunda | linha")
        ])
    }

    func testCodeFenceKeepsMarkdownCharactersAndIndentation() {
        XCTAssertEqual(AIShortcutMarkdown.blocks(from: "## Resposta\n```swift\n  let link = \"https://example.com\"\n# literal\n```\nFim"), [
            .heading(level: 2, text: "Resposta"),
            .code(language: "swift", text: "  let link = \"https://example.com\"\n# literal"),
            .paragraph("Fim")
        ])
        XCTAssertEqual(AIShortcutMarkdown.blocks(from: "~~~\n**código sem fechamento**"), [
            .code(language: "", text: "**código sem fechamento**")
        ])
    }

    func testListsQuotesAndTablePreserveContent() {
        XCTAssertEqual(AIShortcutMarkdown.blocks(from: "> Citação\n- Um\n2. Dois\n\n| Nome | Valor |\n| :--- | ---: |\n| A\\|B | 7 |"), [
            .quote("Citação"), .bullet("Um"), .numbered(marker: "2.", text: "Dois"),
            .table([["Nome", "Valor"], ["A\\|B", "7"]])
        ])
    }

    func testMixedListsPreserveDepthAndDedent() {
        let markdown = "- Publicar\n  1. Assinar\n\t- Validar\n  2. Conferir\n- Arquivar"
        XCTAssertEqual(AIShortcutMarkdown.blocks(from: markdown), [
            .bullet("Publicar"), .numbered(marker: "1.", text: "Assinar", depth: 1),
            .bullet("Validar", depth: 2), .numbered(marker: "2.", text: "Conferir", depth: 1),
            .bullet("Arquivar")
        ])
    }

    func testInlineFormattingAndOnlyWebLinks() throws {
        let formatted = AIShortcutMarkdown.inlineText("**Forte** e *itálico*\n[Web](https://example.com) [Arquivo](file:///tmp/private) [App](superwhisper://run)")
        XCTAssertEqual(String(formatted.characters), "Forte e itálico\nWeb Arquivo App")
        XCTAssertTrue(formatted.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(formatted.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true })
        XCTAssertEqual(formatted.runs.compactMap(\.link), [URL(string: "https://example.com")!])
        XCTAssertFalse(AIShortcutMarkdown.allowsLink(try XCTUnwrap(URL(string: "javascript:alert(1)"))))
        XCTAssertFalse(AIShortcutMarkdown.allowsLink(try XCTUnwrap(URL(string: "//example.com"))))
    }
}
