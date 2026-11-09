import Foundation

// The account and password at the getty's prompt, then one command at root's prompt (ADR-0156).
public struct ConsoleSignIn: Codable, Hashable, Sendable {
    // The getty's prompt without its trailing space, as `desk login:`.
    public var prompt: String
    public var user: String
    public var password: String
    public var command: String

    public init(prompt: String, user: String, password: String, command: String) {
        self.prompt = prompt
        self.user = user
        self.password = password
        self.command = command
    }

    public func validate() throws {
        for (field, text) in [("prompt", prompt), ("user", user), ("password", password), ("command", command)] {
            guard !text.isEmpty, !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                throw VirtualMachineSpecError.invalidConsoleSignIn(field)
            }
        }
    }
}

// The guest's output is untrusted: it only ever gets the sign-in's own words back, once per prompt.
public struct ConsoleSignInDriver: Sendable {
    public enum Step: Hashable, Sendable {
        case account, password, shell, done
    }

    public let signIn: ConsoleSignIn
    public private(set) var step = Step.account
    public private(set) var attempts = 0
    private var line = ""
    private var escape = EscapeState.none

    static let lineLimit = 512
    public static let attemptLimit = 3

    public init(_ signIn: ConsoleSignIn) {
        self.signIn = signIn
    }

    public mutating func read(_ text: String) -> String? {
        for scalar in text.unicodeScalars {
            take(scalar)
        }
        return reply()
    }

    private mutating func reply() -> String? {
        let shown = line.trimmingCharacters(in: .whitespaces)
        switch step {
        case .account where shown == signIn.prompt, .password where shown == signIn.prompt,
            .shell where shown == signIn.prompt:
            guard attempts < Self.attemptLimit else {
                step = .done
                return nil
            }
            attempts += 1
            step = .password
            line = ""
            return signIn.user + "\n"
        case .password where shown.hasSuffix("Password:"):
            step = .shell
            line = ""
            return signIn.password + "\n"
        case .shell where shown.hasSuffix("#"):
            step = .done
            line = ""
            return signIn.command + "\n"
        default:
            return nil
        }
    }

    private enum EscapeState {
        case none, started, control, string, stringEnd
    }

    // CSI, OSC and DCS sequences go; a carriage return starts the line again, as the terminal draws it.
    private mutating func take(_ scalar: Unicode.Scalar) {
        switch escape {
        case .started:
            switch scalar {
            case "[": escape = .control
            case "]", "P", "_", "^": escape = .string
            default: escape = .none
            }
            return
        case .control:
            if (0x40...0x7E).contains(scalar.value) { escape = .none }
            return
        case .string:
            if scalar == "\u{07}" {
                escape = .none
            } else if scalar == "\u{1B}" {
                escape = .stringEnd
            }
            return
        case .stringEnd:
            escape = scalar == "\\" ? .none : .string
            return
        case .none:
            break
        }
        switch scalar {
        case "\u{1B}":
            escape = .started
        case "\n", "\r":
            line = ""
        case _ where scalar.value < 0x20 || scalar.value == 0x7F:
            break
        default:
            if line.unicodeScalars.count >= Self.lineLimit { line = "" }
            line.unicodeScalars.append(scalar)
        }
    }
}
