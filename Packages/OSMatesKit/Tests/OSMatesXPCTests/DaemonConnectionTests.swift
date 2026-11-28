import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesXPC

// ADR-0093 points 5 and 9: a client tries once more after an osmatesd that restarts, and the app that finishes an update
// waits for the LaunchAgent it registers again.
@Suite(.timeLimit(.minutes(1))) struct DaemonConnectionTests {
    static let restarting = ServiceIdentity(
        build: AppBuild(version: "0.2.0", signature: "aaaa1111"), application: "/Applications/OSMates.app",
        processIdentifier: 512, phase: .restarting)

    @Test func retriesALookupFailureOnlyWhenAsked() async throws {
        let service = "com.osmates.OSMates.Tests.\(UUID().uuidString)"
        let plain = DaemonConnection(machServiceName: service, build: "aaaa1111")
        let finishing = DaemonConnection(
            machServiceName: service, build: "aaaa1111", retryingLookup: true,
            lookupRetry: (.milliseconds(100), .seconds(1)))

        let started = ContinuousClock.now
        await #expect(throws: XPCTransportError.self) { _ = try await plain.send(.status) }
        let plainTook = ContinuousClock.now - started
        let retrying = ContinuousClock.now
        do {
            _ = try await finishing.send(.status)
            Issue.record("an unserved service answered")
        } catch {
            #expect(error is XPCTransportError, "\(error)")
        }

        #expect(plainTook < .milliseconds(900))
        #expect(ContinuousClock.now - retrying >= .seconds(1))
    }

    // The outer deadline fails a wait that never ends instead of holding the run.
    @Test func anOpeningOsmatesdNeverAnswersFailsAsUnreachableWithinTheLimit() async throws {
        let daemon = SilentDaemon()
        defer { daemon.end() }
        let started = ContinuousClock.now

        do {
            _ = try await withDeadline(.seconds(10)) {
                try await DaemonConnection.answered(within: .milliseconds(200)) { try await daemon.reply() }
            }
            Issue.record("an opening nobody answered went through")
        } catch {
            let explanation = Explanation(error)
            #expect(explanation.code == "serviceUnreachable", "\(error)")
            #expect(explanation.description.contains("did not answer within"), "\(explanation)")
        }

        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(daemon.asked == 1)
    }

    @Test func anOpeningAnsweredInTimeGivesItsReply() async throws {
        let reply = try await DaemonConnection.answered(within: .seconds(5)) { .done }

        guard case .done = reply else {
            Issue.record("\(reply)")
            return
        }
    }

    static func rule(repeatable: Bool, restartPause: Duration = .zero) -> RetryRule {
        RetryRule(
            retriesLookup: false, lookup: (.milliseconds(500), .seconds(10)), restartPause: restartPause,
            repeatable: repeatable)
    }

    static let cut = XPCTransportError.transportFailed("Connection interrupted")

    @Test func retriesOnceAfterRestarting() {
        var rule = Self.rule(repeatable: false, restartPause: .seconds(1))

        #expect(rule.retry(after: ServiceError.otherBuild(Self.restarting), isFirst: false) == .seconds(1))
        #expect(rule.retry(after: ServiceError.otherBuild(Self.restarting), isFirst: true) == nil, "once")
        var serving = Self.restarting
        serving.phase = .outdated
        var other = Self.rule(repeatable: false)
        #expect(other.retry(after: ServiceError.otherBuild(serving), isFirst: true) == nil, "an outdated osmatesd")
    }

    // osmatesd that answered restarting takes no new session, so the cut message never reached it.
    @Test func retriesTheCutFirstMessageAfterRestartingOnce() {
        var rule = Self.rule(repeatable: false)

        #expect(rule.retry(after: ServiceError.otherBuild(Self.restarting), isFirst: true) == .zero)
        #expect(rule.retry(after: Self.cut, isFirst: false) == nil, "a later message may have been taken")
        #expect(rule.retry(after: Self.cut, isFirst: true) == .zero)
        #expect(rule.retry(after: Self.cut, isFirst: true) == nil)
    }

    // An osmatesd of the same build may have done the work before its reply was cut.
    @Test func retriesACutFirstMessageOnlyForARequestThatChangesNothing() {
        var change = Self.rule(repeatable: DaemonRequest.deleteMachine(named: "dev").isReadOnly)
        var read = Self.rule(repeatable: DaemonRequest.listVirtualMachines.isReadOnly)

        #expect(change.retry(after: Self.cut, isFirst: true) == nil)
        #expect(read.retry(after: Self.cut, isFirst: true) == .zero)
        #expect(read.retry(after: Self.cut, isFirst: true) == nil)
        #expect(read.retry(after: ServiceError.noSuchMachine("dev"), isFirst: true) == nil)
    }
}
