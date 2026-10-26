import AppKit
import CoreServices

// The quit event a worker is asked to quit by: macOS's at a logout, restart or shutdown, or another process's, as the
// Dock's Quit. The menu's Quit and ⌘Q send none (ADR-0091).
public struct QuitEvent: Hashable, Sendable {
    public enum Sender: Hashable, Sendable {
        case loginWindow
        case dock
        // By bundle identifier, nil for a process without one.
        case other(String?)

        init(_ identifier: String?) {
            switch identifier {
            case "com.apple.loginwindow": self = .loginWindow
            case "com.apple.dock": self = .dock
            default: self = .other(identifier)
            }
        }
    }

    // `kAEQuitReason`'s code: `kAEReallyLogOut`, `kAERestart`, `kAEShutDown`, `kAEQuitAll` or another.
    public let reason: FourCharCode?
    public let sender: Sender

    public init(_ event: NSAppleEventDescriptor, senderIdentifier: (NSAppleEventDescriptor) -> String?) {
        let isQuit = event.eventClass == kCoreEventClass && event.eventID == kAEQuitApplication
        // AERegistry.h calls the reason a parameter, while quit events carry it as an attribute.
        let descriptor =
            isQuit
            ? event.attributeDescriptor(forKeyword: kAEQuitReason) ?? event.paramDescriptor(forKeyword: kAEQuitReason)
            : nil
        reason = descriptor.map { $0.descriptorType == typeType ? $0.typeCodeValue : $0.enumCodeValue }
        sender = Sender(senderIdentifier(event))
    }

    public var isMacOS: Bool {
        reason != nil || sender == .loginWindow
    }

    // Only the person at the Mac quits through the Dock; another process's quit takes no focus.
    public var activates: Bool {
        sender == .dock
    }

    // The quit AppKit is handling now, nil for the menu's Quit and ⌘Q.
    @MainActor
    public static func current() -> QuitEvent? {
        NSAppleEventManager.shared().currentAppleEvent.map { QuitEvent($0, senderIdentifier: Self.senderIdentifier) }
    }

    // The sender's pid is the Apple Event Manager's, read only.
    private static func senderIdentifier(_ event: NSAppleEventDescriptor) -> String? {
        guard let pid = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value, pid > 0 else {
            return nil
        }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }
}

extension QuitEvent: CustomStringConvertible {
    public var description: String {
        let code = reason.map { code in
            String(decoding: withUnsafeBytes(of: code.bigEndian) { Array($0) }, as: UTF8.self)
        }
        let from =
            switch sender {
            case .loginWindow: "loginwindow"
            case .dock: "the Dock"
            case .other(let identifier?): identifier
            case .other(nil): "a process without a bundle identifier"
            }
        return "reason \(code ?? "none"), sender \(from)"
    }
}
