import AppKit
import XCTest
@testable import Fanito

@MainActor
final class ButtonFeedbackTests: XCTestCase {
    func testButtonFeedbackKeepsHitAreaAndActionOnNativeControl() throws {
        var clicks = 0
        let panel = PanelButton(title: "Fan", symbol: "link") { clicks += 1 }
        let settings = FanitoFlatButton("Reset") { clicks += 1 }
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        let frame = NSRect(x: 18, y: 12, width: 110, height: 28)
        for button in [panel as FanitoButton, settings] {
            parent.addSubview(button)
            button.frame = frame
            button.layoutSubtreeIfNeeded()
            let face = try XCTUnwrap(button.subviews.first)
            for pressed in [true, false] {
                button.highlight(pressed)
                button.layoutSubtreeIfNeeded()
                XCTAssertTrue(button.subviews.first === face)
                XCTAssertEqual(button.frame, frame)
                XCTAssertEqual(face.frame, button.bounds)
                XCTAssertTrue(parent.hitTest(NSPoint(x: frame.minX + 1, y: frame.midY)) === button)
            }
            button.performClick(nil)
            button.removeFromSuperview()
        }
        XCTAssertEqual(clicks, 2)
    }
}
