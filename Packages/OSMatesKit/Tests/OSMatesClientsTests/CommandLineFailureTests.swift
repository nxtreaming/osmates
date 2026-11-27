import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

// Every failure of a command that ran, as text or as the error object on standard error's last line (ADR-0130).
@Suite struct CommandLineFailureTests {
    static func object(_ failure: CommandLineFailure) throws -> (body: [String: Any], status: Int32) {
        let (lines, status) = CommandLineRecovery.render(failure, json: true)
        #expect(lines.count == 1)
        let line = try #require(lines.first)
        #expect(line.split(whereSeparator: \.isNewline).count == 1, "\(line)")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(Array(object.keys) == ["error"])
        return (try #require(object["error"] as? [String: Any]), status)
    }

    @Test func aStoppedMachineIsItsCodeWithTheStartAction() throws {
        let failure = CommandLineFailure.explained(ServiceError.machineNotRunning("dev").explanation)
        let (lines, status) = CommandLineRecovery.render(failure, json: true)
        #expect(
            lines == [
                #"{"error":{"actions":[{"command":"osmates vm start dev","destructive":false,"purpose":"start dev"}],"#
                    + #""code":"machineNotRunning","kind":"failed","message":"dev is not running. Start it first."}}"#
            ])
        #expect(status == 1)
        #expect(
            CommandLineRecovery.render(failure, json: false).lines == [
                "osmates: dev is not running.", "Start it first.", "To start dev: osmates vm start dev",
            ])
    }

    @Test func eachFailureExitsWithItsStatus() throws {
        let failed = Explanation(problem: "It failed.")
        let cases: [(CommandLineFailure, Int32)] = [
            (.explained(failed), 1),
            (.explained(ServiceError.noSuchMachine("dev").explanation), 1),
            (.explained(ServiceError.unsupportedImage(.vmdk).explanation), 65),
            (.explained(ServiceError.machineRequestRefused(Self.marsBase).explanation), 65),
            (.explained(ServiceError.updatePending("dev").explanation), 75),
            (.refused("--limit takes a number above 0."), 65),
            (.ownFailure(failed), 125),
            (.interrupted(ServiceError.jobCancelled(JobID()).explanation), 130),
            (.checkFailed(failed), 1),
            (.otherBuild(failed, steps: [], status: 125), 125),
            (.withSteps(failed, steps: [CommandLineStep(purpose: "sign out", command: "osmates account sign-out")]), 1),
            (.withSteps(ServiceError.accountUnreachable.explanation, steps: []), 75),
        ]
        for (failure, status) in cases {
            #expect(CommandLineRecovery.render(failure, json: false).status == status, "\(failure)")
            #expect(try Self.object(failure).status == status, "\(failure)")
        }
    }

    static let marsBase = MachineRequestProblem(.timeZone, .unknownMacTimeZone("Mars/Base"))

    // osmatesd's refusal of a request's value is found while the command runs: 65, with its code (ADR-0130 point 6).
    @Test func aMachineRequestsProblemIsWrongInputWithItsCode() throws {
        let failure = CommandLineFailure.explained(ServiceError.machineRequestRefused(Self.marsBase).explanation)
        let (lines, status) = CommandLineRecovery.render(failure, json: false)
        #expect(lines == ["osmates: macOS has no time zone Mars/Base: give an IANA zone such as Europe/London."])
        #expect(status == 65)
        let (body, jsonStatus) = try Self.object(failure)
        #expect(body["code"] as? String == "machineRequestRefused")
        #expect(body["kind"] as? String == "wrongInput")
        #expect(
            body["message"] as? String == "macOS has no time zone Mars/Base: give an IANA zone such as Europe/London.")
        #expect((body["actions"] as? [Any])?.isEmpty == true)
        #expect(jsonStatus == 65)
    }

    @Test func aRefusalWhileRunningIsWrongInputWithoutACode() throws {
        let (body, _) = try Self.object(.refused("--limit takes a number above 0."))
        #expect(body["code"] == nil)
        #expect(body["kind"] as? String == "wrongInput")
        #expect(body["message"] as? String == "--limit takes a number above 0.")
        #expect((body["actions"] as? [Any])?.isEmpty == true)
        #expect(
            CommandLineRecovery.render(.refused("--limit takes a number above 0."), json: false).lines == [
                "osmates: --limit takes a number above 0."
            ])
    }

    @Test func aCheckThatFailedAddsNoTextToItsResult() throws {
        let failure = CommandLineFailure.checkFailed(Explanation(problem: "The guest reads back another SHA-256."))
        #expect(CommandLineRecovery.render(failure, json: false).lines.isEmpty)
        let (body, status) = try Self.object(failure)
        #expect(body["message"] as? String == "The guest reads back another SHA-256.")
        #expect(status == 1)
    }

    @Test func actionsAreCommandsWithPlaceholdersPagesOrNeither() throws {
        for action in RecoveryActionSamples.all + RecoveryActionSamples.variants {
            let step = CommandLineRecovery.action(for: action)
            #expect(step.purpose == action.purpose && step.destructive == action.isDestructive)
            switch action {
            case .openPage(let link):
                #expect(step.url == link.url.absoluteString && step.command == nil)
            case .openLoginItems:
                #expect(step.url == nil && step.command == nil)
            default:
                #expect(step.command?.hasPrefix("osmates ") == true && step.url == nil, "\(action)")
            }
        }
        let (body, _) = try Self.object(
            .explained(Explanation(problem: "No workspace.", actions: [.pushWorkspace(machine: "dev")])))
        let actions = try #require(body["actions"] as? [[String: Any]])
        #expect(actions.first?["command"] as? String == "osmates workspace push dev <folder>")
    }

    @Test func anotherBuildsStepsAreActionsAndLines() throws {
        let explanation = Explanation(
            code: "otherBuild", problem: "This osmates is another copy.", suggestion: "Use the other one.")
        let failure = CommandLineFailure.otherBuild(
            explanation, steps: [CommandLineStep(purpose: "run this command with it", command: "/x/osmates vm list")],
            status: 1)
        #expect(
            CommandLineRecovery.render(failure, json: false).lines == [
                "osmates: This osmates is another copy.", "Use the other one.",
                "To run this command with it: /x/osmates vm list",
            ])
        let (body, _) = try Self.object(failure)
        #expect(body["code"] as? String == "otherBuild")
        let actions = try #require(body["actions"] as? [[String: Any]])
        #expect(actions.first?["command"] as? String == "/x/osmates vm list")
        #expect(actions.first?["destructive"] as? Bool == false)
    }

    // The guest's words are escaped and cut as in the text, and a line separator stays a \u escape.
    @Test func aGuestsLineSeparatorStaysInTheLine() throws {
        let failure = CommandLineFailure.explained(
            ServiceError.guestRequestFailed(HostileGuest.lineBreaking).explanation)
        let (lines, _) = CommandLineRecovery.render(failure, json: true)
        let line = try #require(lines.first)
        #expect(!line.unicodeScalars.contains { $0.value == 0x2028 || $0.value == 0x2029 })
        #expect(line.contains("\\u2028") && line.contains("\\u2029"))
        let (body, _) = try Self.object(failure)
        #expect(body["message"] as? String == failure.explanation.text.description)
    }

    @Test func namesEveryExitStatus() {
        let names = ExitStatus.allCases.map(\.rawValue)
        #expect(Set(names).count == names.count)
        let statuses = Set(ExitStatus.allCases.flatMap { Array($0.statuses) })
        for status: Int32 in [0, 1, 64, 65, 75, 124, 125, 130, 137, 255] {
            #expect(statuses.contains(status), "\(status)")
        }
        #expect(ExitStatus.common.map(\.status) == [0, 1, 64, 65, 75, 130])
        #expect(ExitStatus.signal.statuses == 129...192)
        #expect(CommandLineRecovery.exitStatus(for: .wrongInput) == ExitStatus.wrongInput.status)
    }

    // exit(3) keeps 8 bits: a Windows status past them, or a signal no guest has, exits 1, never what is left of it.
    @Test func aProgramsEndFitsAnExitStatus() {
        let ends: [(GuestProcessState, Int32)] = [
            (GuestProcessState(isRunning: false, exitCode: 3), 3),
            (GuestProcessState(isRunning: false, exitCode: 255), 255),
            (GuestProcessState(isRunning: false, exitCode: 256), 1),
            (GuestProcessState(isRunning: false, exitCode: 381), 1),
            (GuestProcessState(isRunning: false, exitCode: -1_073_741_819), 1),
            (GuestProcessState(isRunning: false, signal: 9), 137),
            (GuestProcessState(isRunning: false, signal: 40), 168),
            (GuestProcessState(isRunning: false, signal: 65), 1),
            (GuestProcessState(isRunning: false, signal: 0), 1),
            (GuestProcessState(isRunning: false, signal: .max), 1),
            (GuestProcessState(isRunning: false, exitCode: 0, timedOut: true), 124),
            (GuestProcessState(isRunning: false), 1),
        ]
        for (end, status) in ends {
            #expect(ExitStatus.status(of: end) == status, "\(end)")
            #expect(ExitStatus.allCases.contains { $0.statuses.contains(status) }, "\(end)")
        }
    }

    // One event a line, which decodes to the same value, whatever the guest named things.
    @Test func aLineOfJSONLinesIsOneLine() throws {
        let event = VirtualMachineEvent(
            sequence: 7, machine: VirtualMachineID(), name: HostileGuest.lineBreaking,
            date: Date(timeIntervalSince1970: 1_800_000_000),
            kind: .state(.stopped, detail: HostileGuest.hostile + HostileGuest.lineBreaking))
        let line = try CommandLineJSON.line(event)
        let text = String(decoding: line, as: UTF8.self)
        #expect(text.split(whereSeparator: \.isNewline).count == 1)
        #expect(
            !text.unicodeScalars.contains {
                $0.value == 0x2028 || $0.value == 0x2029 || (0x80...0x9F).contains($0.value)
            })
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(VirtualMachineEvent.self, from: line) == event)
    }
}
