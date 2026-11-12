import Foundation
import OSMatesDomain

// GitHub's REST API for a repository's or an organization's self-hosted runners (ADR-0184).
public protocol GitHubRunnerRegistry: Sendable {
    // POST <scope>/actions/runners/generate-jitconfig: a runner that takes one job, and the configuration it starts
    // with.
    func register(_ registration: GitHubRunnerRegistration, authorization: GitHubAuthorization) async throws
        -> GitHubJITRunner
    // DELETE <scope>/actions/runners/<id>; one GitHub no longer has is gone already.
    func remove(runner: Int, of scope: GitHubRunnerScope, at api: URL, authorization: GitHubAuthorization)
        async throws
}

public struct GitHubRunnerRegistration: Hashable, Sendable {
    public var api: URL
    public var scope: GitHubRunnerScope
    public var name: String
    public var labels: [String]
    public var runnerGroup: Int
    // Relative to the runner's folder; nil is the runner's `_work`.
    public var workFolder: String?

    public init(
        api: URL, scope: GitHubRunnerScope, name: String, labels: [String], runnerGroup: Int,
        workFolder: String? = nil
    ) {
        self.api = api
        self.scope = scope
        self.name = name
        self.labels = labels
        self.runnerGroup = runnerGroup
        self.workFolder = workFolder
    }
}

// What GitHub answers for a registration; the configuration holds the runner's own credentials, so no log, reply or
// record carries it.
public struct GitHubJITRunner: Hashable, Sendable, CustomStringConvertible {
    public var id: Int
    public var name: String
    public var encodedConfiguration: String

    public init(id: Int, name: String, encodedConfiguration: String) {
        self.id = id
        self.name = name
        self.encodedConfiguration = encodedConfiguration
    }

    public var description: String {
        "runner \(id) (\(name))"
    }
}

// A credential's value in the header field its use for the API's host names, sent to that host only (ADR-0160).
public struct GitHubAuthorization: Hashable, Sendable, CustomStringConvertible {
    public var field: String
    // The use's prefix, then the value.
    public var value: String

    public init(field: String, value: String) {
        self.field = field
        self.value = value
    }

    public var description: String {
        "\(field) with a credential's value"
    }
}

public enum GitHubRunnerError: Error, Hashable, Sendable, CustomStringConvertible {
    // GitHub's status and its message.
    case refused(status: Int, message: String)
    case unreachable(String)
    case unexpectedAnswer(String)

    public var description: String {
        switch self {
        case .refused(let status, let message):
            message.isEmpty
                ? "GitHub refused it with HTTP \(status)" : "GitHub refused it with HTTP \(status): \(message)"
        case .unreachable(let reason): "GitHub could not be reached: \(reason)"
        case .unexpectedAnswer(let reason): "GitHub's answer could not be read: \(reason)"
        }
    }
}
