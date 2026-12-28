import AppKit
import XCTest
@testable import TailRemote

@MainActor
final class HubWindowEditingTests: XCTestCase {
    private final class CommitRecorder: NSObject, NSTextFieldDelegate {
        var values: [String] = []
        func controlTextDidEndEditing(_ notification: Notification) {
            values.append((notification.object as? NSTextField)?.stringValue ?? "")
        }
    }

    func testClickOutsideCommitsAndClickInsideKeepsEditing() throws {
        _ = NSApplication.shared
        let window = HubWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let field = EditableTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        let recorder = CommitRecorder()
        field.delegate = recorder
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("dash.local", replacementRange: editor.selectedRange())

        // Queue the mouse-up first: a click inside runs the text view's tracking loop.
        window.postEvent(try click(.leftMouseUp, at: NSPoint(x: 60, y: 32), in: window), atStart: false)
        window.sendEvent(try click(.leftMouseDown, at: NSPoint(x: 60, y: 32), in: window))
        XCTAssertNotNil(field.currentEditor())
        XCTAssertEqual(recorder.values, [])

        window.sendEvent(try click(.leftMouseDown, at: NSPoint(x: 150, y: 150), in: window))
        XCTAssertNil(field.currentEditor())
        XCTAssertEqual(recorder.values, ["dash.local"])
    }

    private func click(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }
}
