import Foundation
import OSMatesDomain

// `osmatesd --login`, which launchd runs each time it loads the login job: at each login and at each registration. It
// acts once per login session, and records the session before it reads the library, so each session gets one try; it
// asks osmatesd, which starts it, only when a machine starts at login or the install's team approved its report, whose
// daily round runs in osmatesd (ADR-0123 points 4 and 5, ADR-0239 point 10).
public enum LoginJob {
    public static let argument = "--login"

    public enum Outcome: Hashable, Sendable, CustomStringConvertible {
        case alreadyRan
        case nothingSet
        case asked(machines: [String])
        // No machine starts at login, and osmatesd started for the report to the team.
        case askedForTheTeam
        // An osmatesd of another build answered, which starts nothing for this build's job.
        case otherBuild(String)
        case notAnswered(String)
        // The session could not be read or recorded, so a registration could not be told from a login.
        case cannotTell(String)
        case libraryUnreadable(String)

        public var exitCode: Int32 {
            switch self {
            case .alreadyRan, .nothingSet, .asked, .askedForTheTeam, .otherBuild: 0
            case .notAnswered, .cannotTell, .libraryUnreadable: 1
            }
        }

        public var description: String {
            switch self {
            case .alreadyRan:
                "The login job already ran in this login session, so it starts nothing."
            case .nothingSet:
                "No machine starts at login and no team takes this Mac's report, so osmatesd was not started."
            case .asked(let machines):
                "Asked osmatesd to start \(machines.joined(separator: ", ")) at login."
            case .askedForTheTeam:
                "Started osmatesd for this Mac's report to its team; no machine starts at login."
            case .otherBuild(let build):
                "osmatesd of another build, \(build), answered, so no machine starts at this login."
            case .notAnswered(let reason):
                "osmatesd did not answer, so no machine starts at this login: \(reason)"
            case .cannotTell(let reason):
                "This login session cannot be told from the last one, so no machine starts at it: \(reason)"
            case .libraryUnreadable(let reason):
                "The library cannot be read, so no machine starts at this login: \(reason)"
            }
        }
    }

    // `teamApproved` reads the state of the report to the team; one that can't be read is no approval.
    public static func run(
        sessions: any LoginSessions, machines: @Sendable () async throws -> [MachineConfiguration],
        teamApproved: @Sendable () -> Bool = { false }, ask: @Sendable () async throws -> Void
    ) async -> Outcome {
        let session: LoginSession
        do {
            session = try sessions.current()
        } catch {
            return .cannotTell(Self.reason(error))
        }
        if sessions.recorded() == session {
            return .alreadyRan
        }
        do {
            try sessions.record(session)
        } catch {
            return .cannotTell(Self.reason(error))
        }
        let candidates: [MachineConfiguration]
        do {
            candidates = StartAtLogin.candidates(try await machines())
        } catch {
            return .libraryUnreadable(Self.reason(error))
        }
        guard !candidates.isEmpty || teamApproved() else { return .nothingSet }
        do {
            try await ask()
        } catch ServiceError.otherBuild(let identity) {
            return .otherBuild(identity.build.description)
        } catch {
            return .notAnswered(Self.reason(error))
        }
        return candidates.isEmpty ? .askedForTheTeam : .asked(machines: candidates.map(\.name))
    }

    private static func reason(_ error: any Error) -> String {
        (error as? ServiceError)?.description ?? String(describing: error)
    }
}
