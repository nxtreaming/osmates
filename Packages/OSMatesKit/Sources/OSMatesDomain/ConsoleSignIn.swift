import Foundation

// What the worker types on an installer boot's console, in answer to what the guest prints (ADR-0156, ADR-0173).
public enum ConsoleInput: Codable, Hashable, Sendable {
    case signIn(ConsoleSignIn)
    case answer(ConsoleAnswer)

    public func validate() throws {
        switch self {
        case .signIn(let signIn): try signIn.validate()
        case .answer(let answer): try answer.validate()
        }
    }
}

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
        try ConsoleInput.check([("prompt", prompt), ("user", user), ("password", password), ("command", command)])
    }
}

// One question an installer asks on the console, as a whole line, and the word that answers it, typed once
// (ADR-0173).
public struct ConsoleAnswer: Codable, Hashable, Sendable {
    public var prompt: String
    public var reply: String

    public init(prompt: String, reply: String) {
        self.prompt = prompt
        self.reply = reply
    }

    public func validate() throws {
        try ConsoleInput.check([("prompt", prompt), ("reply", reply)])
    }
}

extension ConsoleInput {
    static func check(_ fields: [(String, String)]) throws {
        for (field, text) in fields {
            guard !text.isEmpty, !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                throw VirtualMachineSpecError.invalidConsoleInput(field)
            }
        }
    }
}

// The guest's output is untrusted: it only ever gets the input's own words back, once per prompt.
public enum ConsoleInputDriver: Sendable {
    case signIn(ConsoleSignInDriver)
    case answer(ConsoleAnswerDriver)

    public init(_ input: ConsoleInput) {
        switch input {
        case .signIn(let signIn): self = .signIn(ConsoleSignInDriver(signIn))
        case .answer(let answer): self = .answer(ConsoleAnswerDriver(answer))
        }
    }

    public var isDone: Bool {
        switch self {
        case .signIn(let driver): driver.step == .done
        case .answer(let driver): driver.isDone
        }
    }

    public mutating func read(_ text: String) -> String? {
        switch self {
        case .signIn(var driver):
            defer { self = .signIn(driver) }
            return driver.read(text)
        case .answer(var driver):
            defer { self = .answer(driver) }
            return driver.read(text)
        }
    }
}

public struct ConsoleSignInDriver: Sendable {
    public enum Step: Hashable, Sendable {
        case account, password, shell, done
    }

    public let signIn: ConsoleSignIn
    public private(set) var step = Step.account
    public private(set) var attempts = 0
    private var lines = ConsoleLines()

    public static let attemptLimit = 3

    public init(_ signIn: ConsoleSignIn) {
        self.signIn = signIn
    }

    public mutating func read(_ text: String) -> String? {
        for scalar in text.unicodeScalars {
            _ = lines.take(scalar)
        }
        return reply()
    }

    private mutating func reply() -> String? {
        let shown = lines.line.trimmingCharacters(in: .whitespaces)
        switch step {
        case .account where shown == signIn.prompt, .password where shown == signIn.prompt,
            .shell where shown == signIn.prompt:
            guard attempts < Self.attemptLimit else {
                step = .done
                return nil
            }
            attempts += 1
            step = .password
            lines.clear()
            return signIn.user + "\n"
        case .password where shown.hasSuffix("Password:"):
            step = .shell
            lines.clear()
            return signIn.password + "\n"
        case .shell where shown.hasSuffix("#"):
            step = .done
            lines.clear()
            return signIn.command + "\n"
        default:
            return nil
        }
    }
}

// The prompt counts as a whole line, ended or still waiting for input, and is answered once.
public struct ConsoleAnswerDriver: Sendable {
    public let answer: ConsoleAnswer
    public private(set) var isDone = false
    private var lines = ConsoleLines()

    public init(_ answer: ConsoleAnswer) {
        self.answer = answer
    }

    public mutating func read(_ text: String) -> String? {
        guard !isDone else { return nil }
        for scalar in text.unicodeScalars {
            if let ended = lines.take(scalar), isPrompt(ended) {
                return answered()
            }
        }
        return isPrompt(lines.line) ? answered() : nil
    }

    private func isPrompt(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces) == answer.prompt
    }

    private mutating func answered() -> String {
        isDone = true
        return answer.reply + "\n"
    }
}

// The line the terminal draws: CSI, OSC and DCS sequences go, and a carriage return or a new line ends it.
struct ConsoleLines: Sendable {
    private(set) var line = ""
    private var escape = EscapeState.none

    static let lineLimit = 512

    private enum EscapeState {
        case none, started, control, string, stringEnd
    }

    mutating func clear() {
        line = ""
    }

    // The line a carriage return or a new line ended.
    mutating func take(_ scalar: Unicode.Scalar) -> String? {
        switch escape {
        case .started:
            switch scalar {
            case "[": escape = .control
            case "]", "P", "_", "^": escape = .string
            default: escape = .none
            }
            return nil
        case .control:
            if (0x40...0x7E).contains(scalar.value) { escape = .none }
            return nil
        case .string:
            if scalar == "\u{07}" {
                escape = .none
            } else if scalar == "\u{1B}" {
                escape = .stringEnd
            }
            return nil
        case .stringEnd:
            escape = scalar == "\\" ? .none : .string
            return nil
        case .none:
            break
        }
        switch scalar {
        case "\u{1B}":
            escape = .started
        case "\n", "\r":
            defer { line = "" }
            return line
        case _ where scalar.value < 0x20 || scalar.value == 0x7F:
            break
        default:
            if line.unicodeScalars.count >= Self.lineLimit { line = "" }
            line.unicodeScalars.append(scalar)
        }
        return nil
    }
}
