import AppKit
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// What the machine's filter decided lately, a window of its own beside the machine's, whose frame each machine keeps
// (ADR-0086 decision 15).
@MainActor
enum NetworkActivityWindow {
    private static var shown: NSWindow?

    static func show(for model: MachineWindowModel) {
        if let shown {
            shown.makeKeyAndOrderFront(nil)
            return
        }
        let view = NetworkActivityView(model: model.networkActivity(), machine: model.name)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.title = NetworkActivityWords.title(machine: model.name)
        window.isReleasedWhenClosed = false
        window.setContentSize(NetworkActivityView.defaultSize)
        let frameName = "OSMates network activity \(model.spec.id)"
        if !window.setFrameUsingName(frameName) {
            window.center()
        }
        window.setFrameAutosaveName(frameName)
        shown = window
        window.makeKeyAndOrderFront(nil)
    }

    // A rename while it shows (ADR-0235).
    static func retitle(for model: MachineWindowModel) {
        shown?.title = NetworkActivityWords.title(machine: model.name)
    }
}
