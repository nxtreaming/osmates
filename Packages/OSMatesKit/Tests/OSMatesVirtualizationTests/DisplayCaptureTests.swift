import AppKit
import Testing

@testable import OSMatesVirtualization

// Screenshots and the frame stream take the display's area of the window, without its overlays (ADR-0048).
@MainActor
@Suite struct DisplayCaptureTests {
    @Test func takesTheDisplaysAreaWithoutTheWindowsChildWindows() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 552), styleMask: [.titled], backing: .buffered,
            defer: true)
        let display = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        window.contentView?.addSubview(display)
        let configuration = try #require(DisplayCapture.configuration(of: display, width: 1600, height: 1000))
        #expect(!configuration.includeChildWindows)
        #expect(configuration.sourceRect == CGRect(x: 0, y: window.frame.height - 500, width: 800, height: 500))
        #expect(configuration.width == 1600 && configuration.height == 1000)
        #expect(DisplayCapture.configuration(of: NSView(), width: 1600, height: 1000) == nil)
    }
}
