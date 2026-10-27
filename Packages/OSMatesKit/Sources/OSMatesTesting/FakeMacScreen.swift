import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A provisioned macOS machine's first login at 2880 x 1800 as Vision reads it, after the machine's input (ADR-0080).
public final class FakeMacScreen: TextRecognizer {
    public static let height = 1800

    private struct State {
        var opensUtilities = true
        var frontOverUtilities: String?
        var showsPrompt = true
        var quitsTerminal = true
        var sigtermEndsTerminal = true
        var missedCloses = 0
        var terminalEndedAt: Int?
        var reads = 0
        var preparations = 0
    }

    private let user: String
    private let input: @Sendable () -> [InputAction]
    private let state = Mutex(State())

    public init(user: String, input: @escaping @Sendable () -> [InputAction]) {
        self.user = user
        self.input = input
    }

    // False keeps Finder's window as it is after Go > Utilities.
    public var opensUtilities: Bool {
        get { state.withLock { $0.opensUtilities } }
        set { state.withLock { $0.opensUtilities = newValue } }
    }

    // An app in front of Finder once Utilities shows, as a dialog that took the focus.
    public var frontOverUtilities: String? {
        get { state.withLock { $0.frontOverUtilities } }
        set { state.withLock { $0.frontOverUtilities = newValue } }
    }

    // False keeps Terminal's window empty, as a shell that has not started yet.
    public var showsPrompt: Bool {
        get { state.withLock { $0.showsPrompt } }
        set { state.withLock { $0.showsPrompt = newValue } }
    }

    // False keeps Terminal in front after cmd+q, as one that asks before it quits.
    public var quitsTerminal: Bool {
        get { state.withLock { $0.quitsTerminal } }
        set { state.withLock { $0.quitsTerminal = newValue } }
    }

    // False keeps Terminal in front after SIGTERM, as one the signal did not reach.
    public var sigtermEndsTerminal: Bool {
        get { state.withLock { $0.sigtermEndsTerminal } }
        set { state.withLock { $0.sigtermEndsTerminal = newValue } }
    }

    // How many cmd+w Finder misses before one closes Utilities.
    public var missedCloses: Int {
        get { state.withLock { $0.missedCloses } }
        set { state.withLock { $0.missedCloses = newValue } }
    }

    // Terminal's process ends after the input so far, as SIGTERM ends it: Finder comes to the front.
    public func endTerminal() {
        let count = input().count
        state.withLock { state in
            if state.sigtermEndsTerminal {
                state.terminalEndedAt = count
            }
        }
    }

    public var reads: Int {
        state.withLock { $0.reads }
    }

    public func lines() -> [ScreenText] {
        let screen = state.withLock { $0 }
        var front = "Finder"
        var lines: [ScreenText] = []
        var inUtilities = false
        var typed = ""
        var missed = 0
        let actions = input()
        for index in 0...actions.count {
            if index == screen.terminalEndedAt, front == "Terminal" {
                front = "Finder"
                typed = ""
            }
            guard index < actions.count else { break }
            switch actions[index] {
            case .press(MacOSSetUp.goToUtilities) where front == "Finder" && screen.opensUtilities:
                inUtilities = true
            case .type(let text):
                typed += text
            case .press(MacOSSetUp.open) where front == "Finder" && inUtilities && typed.hasSuffix("Terminal"):
                front = "Terminal"
                typed = ""
            case .press(MacOSSetUp.quit) where front == "Terminal" && screen.quitsTerminal:
                front = "Finder"
                typed = ""
            case .press(MacOSSetUp.closeWindow) where front == "Finder" && missed < screen.missedCloses:
                missed += 1
            case .press(MacOSSetUp.closeWindow) where front == "Finder":
                inUtilities = false
            default:
                break
            }
        }
        let shown = inUtilities && front == "Finder" ? screen.frontOverUtilities ?? front : front
        lines.append(Self.line("• \(shown) File Edit View Window Help", x: 25, y: 4, width: 741, height: 51))
        lines.append(Self.line("Q 8 Tue Oct 20 11:51 AM", x: 2428, y: 13, width: 419, height: 34))
        if inUtilities, front == "Finder" {
            lines.append(Self.line("< > Utilities", x: 959, y: 330, width: 255, height: 38))
            lines.append(Self.line("Terminal", x: 1105, y: 640, width: 147, height: 36))
        }
        if front == "Terminal", screen.showsPrompt {
            lines.append(Self.line("Last login: Tue Oct 20 11:50:12 on console", x: 700, y: 420, width: 700))
            let prompt = "[\(user)@\(user)s-Virtual-Machine ~ % "
            lines.append(Self.line(prompt + typed.replacingOccurrences(of: "\n", with: ""), x: 700, y: 460, width: 900))
            if typed.hasPrefix(MacGuestTools.setUpCommand) {
                lines.append(
                    Self.line(
                        "OSMates is installing its guest agent. This window closes when it is done.", x: 700, y: 500,
                        width: 1200))
            }
        }
        return lines
    }

    public var preparations: Int {
        state.withLock { $0.preparations }
    }

    public func recognizeText(in png: Data) async throws -> [ScreenText] {
        state.withLock { $0.reads += 1 }
        return lines()
    }

    public func prepare() async {
        state.withLock { $0.preparations += 1 }
    }

    private static func line(_ text: String, x: Int, y: Int, width: Int, height: Int = 32) -> ScreenText {
        ScreenText(text: text, confidence: 1, x: x, y: y, width: width, height: height)
    }
}
