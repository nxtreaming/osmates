import AppKit

// What the window's toolbar and its accessory ask the window for; the worker's window controller answers.
@MainActor
@objc public protocol MachineWindowActions {
    func primaryAction(_ sender: Any?)
    func shutDownMachine(_ sender: Any?)
    func forceStopMachine(_ sender: Any?)
    func restartMachine(_ sender: Any?)
    func takeSnapshot(_ sender: Any?)
    func toggleKeyboardCapture(_ sender: Any?)
    func takeControl(_ sender: Any?)
    func resumeAgent(_ sender: Any?)
    func endAgentSession(_ sender: Any?)
    func undoAgentSession(_ sender: Any?)
    func showSnapshots(_ sender: Any?)
    func toggleFullScreenOnAllDisplays(_ sender: Any?)
    func toggleAppsOnly(_ sender: Any?)
}
