import Foundation
import OSMatesDomain

// What the start after a stop forced in Windows' update work met (ADR-0060 decision 11).
public enum ForcedStartOutcome: Hashable, Sendable, CustomStringConvertible {
    case bootedWindows
    case reachedWindowsRE
    case askedForTheRecoveryKey
    // The failed state's detail, which names the stop code when the worker stopped a restart loop.
    case failed(String)
    // Windows RE's Startup Repair powers the machine off once it has rolled the update back.
    case turnedItselfOff

    public init?(state: VirtualMachineState, detail: String?) {
        switch state {
        case .failed: self = .failed(detail ?? "")
        case .stopped: self = .turnedItselfOff
        default: return nil
        }
    }

    public init?(screen: String) {
        if Self.asksForTheRecoveryKey(screen) {
            self = .askedForTheRecoveryKey
        } else if Self.showsWindowsRE(screen) {
            self = .reachedWindowsRE
        } else {
            return nil
        }
    }

    // A machine that turned itself off answers only through its next start.
    public var isAnswer: Bool {
        switch self {
        case .bootedWindows, .reachedWindowsRE, .askedForTheRecoveryKey: true
        case .failed(let detail): detail.hasPrefix("Windows restarted") && detail.contains("Stop code:")
        case .turnedItselfOff: false
        }
    }

    public var description: String {
        switch self {
        case .bootedWindows: "booted Windows"
        case .reachedWindowsRE: "reached Windows RE"
        case .askedForTheRecoveryKey: "asked for the BitLocker recovery key"
        case .failed(let detail): detail
        case .turnedItselfOff: "turned itself off"
        }
    }

    public static func showsWindowsRE(_ screen: String) -> Bool {
        ["Automatic Repair", "Choose an option", "Startup Repair", "couldn't be repaired"].contains {
            screen.contains($0)
        }
    }

    // The boot manager's recovery screen and Windows RE's prompt to unlock C:, which wait for input.
    public static func asksForTheRecoveryKey(_ screen: String) -> Bool {
        ["BitLocker recovery", "recovery key"].contains { screen.localizedCaseInsensitiveContains($0) }
    }

    // The repair actions in Startup Repair's log, as "Abort pending update installations".
    public static func repairs(inStartupRepairLog log: String) -> [String] {
        log.split(whereSeparator: \.isNewline).compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("Repair action:") else { return nil }
            let action = text.dropFirst("Repair action:".count).trimmingCharacters(in: .whitespaces)
            return action.isEmpty ? nil : action
        }
    }
}
