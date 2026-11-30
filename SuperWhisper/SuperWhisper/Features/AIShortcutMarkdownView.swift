import Foundation
import SwiftUI

enum AIShortcutMarkdownBlock: Equatable {
    case paragraph(String)
    case heading(level: Int, text: String)
    case quote(String)
    case code(language: String, text: String)
    case bullet(String, depth: Int = 0)
    case numbered(marker: String, text: String, depth: Int = 0)
    case table([[String]])
}

enum AIShortcutMarkdown {
    static func blocks(from source: String) -> [AIShortcutMarkdownBlock] {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var parsedBlocks: [AIShortcutMarkdownBlock] = []
        var paragraphLines: [String] = []
        var lineIndex = 0

        var listIndentation: [Int] = []

        func depthOfListItem(_ line: String) -> Int {
            var column = 0
            for character in line.prefix(while: { $0 == " " || $0 == "\t" }) {
                column += character == "\t" ? 4 - column % 4 : 1
            }
            while let last = listIndentation.last, last > column { listIndentation.removeLast() }
            if listIndentation.last != column { listIndentation.append(column) }
            return listIndentation.count - 1
        }

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            parsedBlocks.append(.paragraph(paragraphLines.joined(separator: "\n")))
            paragraphLines.removeAll()
        }

        while lineIndex < lines.count {
            let line = lines[lineIndex]
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.hasPrefix("```") || trimmedLine.hasPrefix("~~~") {
                flushParagraph()
                listIndentation.removeAll()
                let fenceCharacter = trimmedLine.first!
                let fence = String(trimmedLine.prefix { $0 == fenceCharacter })
                let language = String(trimmedLine.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                lineIndex += 1
                var codeLines: [String] = []
                while lineIndex < lines.count {
                    let possibleFence = lines[lineIndex].trimmingCharacters(in: .whitespaces)
                    if possibleFence.count >= fence.count && possibleFence.allSatisfy({ $0 == fenceCharacter }) {
                        lineIndex += 1
                        break
                    }
                    codeLines.append(lines[lineIndex])
                    lineIndex += 1
                }
                parsedBlocks.append(.code(language: language, text: codeLines.joined(separator: "\n")))
                continue
            }
            if lineIndex + 1 < lines.count, line.contains("|"), isTableSeparator(lines[lineIndex + 1]) {
                flushParagraph()
                listIndentation.removeAll()
                var rows = [tableCells(line)]
                lineIndex += 2
                while lineIndex < lines.count, lines[lineIndex].contains("|"), !lines[lineIndex].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(tableCells(lines[lineIndex]))
                    lineIndex += 1
                }
                parsedBlocks.append(.table(rows))
                continue
            }
            if trimmedLine.isEmpty {
                flushParagraph()
            } else if let headingMatch = trimmedLine.range(of: #"^#{1,6} "#, options: .regularExpression) {
                flushParagraph()
                listIndentation.removeAll()
                let marker = trimmedLine[headingMatch]
                parsedBlocks.append(.heading(level: marker.count - 1, text: String(trimmedLine[headingMatch.upperBound...])))
            } else if trimmedLine.hasPrefix(">") {
                flushParagraph()
                listIndentation.removeAll()
                parsedBlocks.append(.quote(String(trimmedLine.dropFirst()).trimmingCharacters(in: .whitespaces)))
            } else if trimmedLine.range(of: #"^[-*+] "#, options: .regularExpression) != nil {
                flushParagraph()
                parsedBlocks.append(.bullet(String(trimmedLine.dropFirst(2)), depth: depthOfListItem(line)))
            } else if let numberMatch = trimmedLine.range(of: #"^\d+[.)] "#, options: .regularExpression) {
                flushParagraph()
                parsedBlocks.append(.numbered(marker: String(trimmedLine[numberMatch]).trimmingCharacters(in: .whitespaces),
                                              text: String(trimmedLine[numberMatch.upperBound...]), depth: depthOfListItem(line)))
            } else {
                if line.first?.isWhitespace != true { listIndentation.removeAll() }
                paragraphLines.append(line)
            }
            lineIndex += 1
        }
        flushParagraph()
        return parsedBlocks
    }

    static func inlineText(_ source: String) -> AttributedString {
        guard var attributedText = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return AttributedString(source)
        }
        for run in Array(attributedText.runs) {
            if let link = run.link, !allowsLink(link) {
                attributedText[run.range].link = nil
            }
        }
        return attributedText
    }

    static func allowsLink(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil
    }

    private static func tableCells(_ line: String) -> [String] {
        var trimmedLine = line.trimmingCharacters(in: .whitespaces)
        if trimmedLine.hasPrefix("|") { trimmedLine.removeFirst() }
        if trimmedLine.hasSuffix("|") && !trimmedLine.hasSuffix("\\|") { trimmedLine.removeLast() }
        var cells: [String] = []
        var cell = ""
        var escaped = false
        for character in trimmedLine {
            if character == "|", !escaped {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                cell.append(character)
            }
            escaped = character == "\\" && !escaped
        }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let cells = tableCells(line)
        return line.contains("|") && !cells.isEmpty && cells.allSatisfy {
            $0.range(of: #"^:?-{3,}:?$"#, options: .regularExpression) != nil
        }
    }
}

struct AIShortcutMarkdownView: View {
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(AIShortcutMarkdown.blocks(from: source).enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: 14))
        .lineSpacing(4)
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            AIShortcutMarkdown.allowsLink(url) ? .systemAction : .discarded
        })
    }

    @ViewBuilder
    private func blockView(_ block: AIShortcutMarkdownBlock) -> some View {
        switch block {
        case .paragraph(let text):
            inline(text)
        case .heading(let level, let text):
            inline(text).font(.system(size: level == 1 ? 21 : (level == 2 ? 18 : 16), weight: .semibold))
        case .quote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1).fill(Color.secondary.opacity(0.6)).frame(width: 3)
                inline(text).foregroundStyle(.secondary)
            }.fixedSize(horizontal: false, vertical: true)
        case .code(let language, let text):
            VStack(alignment: .leading, spacing: 5) {
                if !language.isEmpty {
                    Text(language).font(.system(size: 10)).foregroundStyle(.secondary)
                }
                ScrollView(.horizontal) {
                    Text(text).font(.system(size: 12, design: .monospaced)).fixedSize(horizontal: true, vertical: true)
                }
                .scrollContentBackground(.hidden)
            }
            .padding(10)
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.13)))
        case .bullet(let text, let depth):
            HStack(alignment: .top, spacing: 8) {
                Text("•").accessibilityHidden(true)
                inline(text)
            }
            .padding(.leading, CGFloat(min(depth, 8)) * 16)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Nível \(depth + 1) da lista")
        case .numbered(let marker, let text, let depth):
            HStack(alignment: .top, spacing: 8) {
                Text(marker).monospacedDigit()
                inline(text)
            }
            .padding(.leading, CGFloat(min(depth, 8)) * 16)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Nível \(depth + 1) da lista")
        case .table(let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 8) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, cells in
                        GridRow {
                            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                                inline(cell).fontWeight(rowIndex == 0 ? .semibold : .regular)
                            }
                        }
                    }
                }
                .padding(8)
            }
            .scrollContentBackground(.hidden)
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.13)))
        }
    }

    private func inline(_ text: String) -> some View {
        Text(AIShortcutMarkdown.inlineText(text))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
