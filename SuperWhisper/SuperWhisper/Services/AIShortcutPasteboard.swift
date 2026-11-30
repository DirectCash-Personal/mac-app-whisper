import AppKit

/// Temporarily supplies a replacement to the originating editor's native Paste command.
/// All original representations must be available before the pasteboard is touched.
@MainActor
enum AIShortcutPasteboard {
    static func nativePasteMenuItem(for applicationPID: pid_t) -> AXUIElement? {
        guard let menuBar = menuAttribute(kAXMenuBarAttribute, from: AXUIElementCreateApplication(applicationPID)),
              CFGetTypeID(menuBar) == AXUIElementGetTypeID() else { return nil }
        for top in menuAttribute(kAXChildrenAttribute, from: menuBar as! AXUIElement) as? [AXUIElement] ?? [] {
            for menu in menuAttribute(kAXChildrenAttribute, from: top) as? [AXUIElement] ?? [] {
                if let command = (menuAttribute(kAXChildrenAttribute, from: menu) as? [AXUIElement] ?? []).first(where: {
                    (menuAttribute(kAXMenuItemCmdCharAttribute, from: $0) as? String)?.lowercased() == "v"
                        && (menuAttribute(kAXMenuItemCmdModifiersAttribute, from: $0) as? NSNumber)?.intValue == 0
                }) { return command }
            }
        }
        return nil
    }

    private static func menuAttribute(_ key: String, from element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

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
