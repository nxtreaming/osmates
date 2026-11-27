import Foundation
import OSMatesAPI
import OSMatesApplication
import OSMatesDomain

// Every way a command fails once parsed, which `CommandLineRecovery.render` writes and exits with (ADR-0130).
public enum CommandLineFailure: Error, Sendable {
    // The explanation's kind gives the status: 1, 65 or 75.
    case explained(Explanation)
    // A ValidationError thrown while the command ran: the input is wrong, 65.
    case refused(String)
    // `vm exec` and `osmates run` fail themselves with 125, apart from the program's statuses (ADR-0071).
    case ownFailure(Explanation)
    // Control-C cancelled what the command started, 130.
    case interrupted(Explanation)
    // The command printed its result, which says what failed, and exits 1.
    case checkFailed(Explanation)
    // osmatesd of another build, with the commands that reach the one that runs, and the status ADR-0127 gives.
    case otherBuild(Explanation, steps: [CommandLineStep], status: Int32)
    // As `explained`, with what the command line can do instead, which no RecoveryAction names.
    case withSteps(Explanation, steps: [CommandLineStep])

    public var explanation: Explanation {
        switch self {
        case .explained(let explanation), .ownFailure(let explanation), .interrupted(let explanation),
            .checkFailed(let explanation), .otherBuild(let explanation, _, _), .withSteps(let explanation, _):
            explanation
        case .refused(let reason):
            Explanation(problem: reason, kind: .wrongInput)
        }
    }

    public var status: Int32 {
        switch self {
        case .explained(let explanation), .withSteps(let explanation, _):
            CommandLineRecovery.exitStatus(for: explanation.kind)
        case .refused: ExitStatus.wrongInput.status
        case .ownFailure: ExitStatus.ownFailure.status
        case .interrupted: ExitStatus.interrupted.status
        case .checkFailed: ExitStatus.checkFailed.status
        case .otherBuild(_, _, let status): status
        }
    }

    public var steps: [CommandLineStep] {
        switch self {
        case .otherBuild(_, let steps, _), .withSteps(_, let steps): steps
        default: []
        }
    }
}

// A step of a failure that is no `RecoveryAction`, as running the command with another copy of osmates.
public struct CommandLineStep: Hashable, Sendable {
    public var purpose: String
    public var command: String

    public init(purpose: String, command: String) {
        self.purpose = purpose
        self.command = command
    }
}

// With --json, `code` only when the explanation has one; an action has a command, a url, or neither (Login Items).
public struct CommandLineError: Codable, Hashable, Sendable {
    public struct Action: Codable, Hashable, Sendable {
        public var purpose: String
        public var destructive: Bool
        public var command: String?
        public var url: String?

        public init(purpose: String, destructive: Bool, command: String? = nil, url: String? = nil) {
            self.purpose = purpose
            self.destructive = destructive
            self.command = command
            self.url = url
        }
    }

    public struct Body: Codable, Hashable, Sendable {
        public var code: String?
        public var kind: ProblemKind
        public var message: String
        public var actions: [Action]

        public init(code: String?, kind: ProblemKind, message: String, actions: [Action]) {
            self.code = code
            self.kind = kind
            self.message = message
            self.actions = actions
        }
    }

    public var error: Body

    public init(error: Body) {
        self.error = error
    }
}

extension SchemaContext {
    public static var commandLine: SchemaContext { SchemaContext(errorObject: CommandLineError.Body.self) }
}
