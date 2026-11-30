import AppKit
import SwiftUI
import XCTest
@testable import SuperWhisper

@MainActor
final class AIShortcutChatLayoutTests: XCTestCase {
    func testDraggingOverModelAndEffortMovesBorderlessPanel() throws {
        _ = NSApplication.shared
        let state = AIShortcutChatState()
        state.modelSummary = "claude-haiku-5-5"
        state.effortSummary = "high"
        let host = NSHostingView(rootView: AIShortcutChatView(state: state))
        let panel = AIShortcutResultPanel(chatFrame: NSRect(x: 150, y: 150, width: 680, height: 560))
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(panel.styleMask.contains(.titled))
        XCTAssertEqual(panel.contentRect(forFrameRect: panel.frame), panel.frame)
        let frameView = try XCTUnwrap(host.superview)
        for distanceFromTop in [20, 39] {
            let point = NSPoint(x: 25, y: 560 - distanceFromTop)
            let start = panel.frame.origin
            let target = try XCTUnwrap(host.hitTest(frameView.convert(point, from: nil)))
            func event(_ type: NSEvent.EventType, at location: NSPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 1,
                                                 windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                                                 clickCount: 1, pressure: 1))
            }
            target.mouseDown(with: try event(.leftMouseDown, at: point))
            target.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: point.x + 30, y: point.y + 10)))
            target.mouseUp(with: try event(.leftMouseUp, at: point))
            XCTAssertEqual(panel.frame.origin, NSPoint(x: start.x + 30, y: start.y + 10))
        }
        XCTAssertFalse(panel.isVisible)
    }

    func testOneLineComposerGrowsForWrappingAndNewlines() {
        let width: CGFloat = 240
        let empty = AIShortcutComposerMetrics.contentHeight(text: "", width: width)
        XCTAssertLessThanOrEqual(empty, 28)
        XCTAssertEqual(AIShortcutComposerMetrics.contentHeight(text: "Olá", width: width), empty)
        XCTAssertGreaterThan(AIShortcutComposerMetrics.contentHeight(text: "Olá\n", width: width), empty)
        let longText = String(repeating: "Pergunta com quebra automática. ", count: 20)
        XCTAssertGreaterThan(AIShortcutComposerMetrics.contentHeight(text: longText, width: width),
                             AIShortcutComposerMetrics.maximumHeight)
    }
}
