import AppKit

/// Temporarily supplies a replacement to the originating editor's native Paste command.
/// All original representations must be available before the pasteboard is touched.
@MainActor
enum AIShortcutPasteboard {
    static func withReplacement(
        _ text: String,
        on pasteboard: NSPasteboard = .general,
        perform: () async throws -> Void
    ) async throws {
        let originalCount = pasteboard.changeCount
        var originalItems: [NSPasteboardItem] = []
        for item in pasteboard.pasteboardItems ?? [] {
            let copy = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), copy.setData(data, forType: type)
                else { throw AISelectionError.pasteUnavailable }
            }
            originalItems.append(copy)
        }
        guard pasteboard.changeCount == originalCount else { throw AISelectionError.pasteUnavailable }
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        var ownedCount = pasteboard.changeCount
        defer {
            if pasteboard.changeCount == ownedCount {
                pasteboard.clearContents()
                if !originalItems.isEmpty { pasteboard.writeObjects(originalItems) }
            }
        }
        guard pasteboard.setString(text, forType: .string) else { throw AISelectionError.pasteUnavailable }
        ownedCount = pasteboard.changeCount
        try await perform()
    }
}
