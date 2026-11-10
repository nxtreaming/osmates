import Foundation
import OSMatesDomain

// Where the app is with an update when it launches or becomes active (ADR-0093 point 8).
public enum UpdateSituation: Hashable, Sendable {
    // osmatesd runs this build from this app, and nothing waits.
    case current
    // This app was replaced while it ran: it offers Relaunch only.
    case replaced
    // It runs from a read-only volume, so it does not finish the update.
    case readOnly(ServiceIdentity)
    // osmatesd runs from another copy of OSMates, which this app leaves alone.
    case otherCopy(ServiceIdentity)
    // The person chooses what happens to what runs.
    case pending(ServiceIdentity, UpdatePlan, [UpdatePlan.Offer])
    case finishing(UpdatePlan)
    case bringingBack([BringBack])
    // The update is finished, and these machines it marked failed to start or were skipped.
    case notBack([BringBack])
    // macOS waits for the person's approval in Login Items; the machines wait in their bundles.
    case needsApproval
    case failed(String)
    // osmatesd does not answer, which the library shows as it does without an update.
    case unavailable(String)

    // osmatesd runs this build, with or without every machine back.
    public var isFinished: Bool {
        switch self {
        case .current, .notBack: true
        default: false
        }
    }
}

// The new app's side of an update (ADR-0093 points 8, 9 and 16).
public actor UpdateTransition {
    public struct Timing: Sendable {
        public var poll: Duration
        // launchd may still remove the old job after an unregister (ADR-0040 point 7).
        public var registerRetry: (every: Duration, within: Duration)
        public var identityWait: Duration
        public var bringBackWait: Duration

        public init(
            poll: Duration = .seconds(1),
            registerRetry: (every: Duration, within: Duration) = (.milliseconds(500), .seconds(10)),
            identityWait: Duration = .seconds(30), bringBackWait: Duration = .seconds(30 * 60)
        ) {
            self.poll = poll
            self.registerRetry = registerRetry
            self.identityWait = identityWait
            self.bringBackWait = bringBackWait
        }
    }

    public typealias Progress = @Sendable (UpdateSituation) async -> Void

    private let service: any UpdateService
    private let app: any InstalledApp
    private let agent: any LaunchAgentControl
    // The login job and Remote's helper, registered again after osmatesd's agent each time (ADR-0123 point 7, ADR-0093
    // point 4).
    private let followers: [any LaunchAgentControl]
    private let lock: any BundleLock
    private let lockFile: URL
    private let processIdentifier: Int32
    // Nothing of this build runs, so that a registration of another build can be made again at no cost.
    private let isIdle: @Sendable () async -> Bool
    private let timing: Timing

    public init(
        service: any UpdateService, app: any InstalledApp, agent: any LaunchAgentControl,
        loginJob: any LaunchAgentControl, remoteHelper: any LaunchAgentControl, lock: any BundleLock, lockFile: URL,
        processIdentifier: Int32, isIdle: @escaping @Sendable () async -> Bool, timing: Timing = Timing()
    ) {
        self.service = service
        self.app = app
        self.agent = agent
        followers = [loginJob, remoteHelper]
        self.lock = lock
        self.lockFile = lockFile
        self.processIdentifier = processIdentifier
        self.isIdle = isIdle
        self.timing = timing
    }

    // ~/Library/Application Support/OSMates/finish-update.lock
    public static func lockFile(in applicationSupport: URL) -> URL {
        applicationSupport.appending(path: "OSMates/finish-update.lock")
    }

    public func check() async -> UpdateSituation {
        guard let own = app.own.build, await !app.isReplaced() else { return .replaced }
        let identity: ServiceIdentity
        do {
            identity = try await service.identity()
        } catch {
            return .unavailable(String(describing: error))
        }
        // Another copy of the same build serves this app as well as its own.
        guard Self.isSamePath(identity.application, app.launchPath) else {
            return identity.build == own ? .current : .otherCopy(identity)
        }
        let plan: UpdatePlan
        do {
            plan = try await service.plan()
        } catch {
            return .failed(Self.reason(error))
        }
        if identity.build == own, plan.holding.isEmpty {
            if agent.registeredBuild != own.signature, await isIdle() {
                return await registerAgain(own)
            }
            if agent.status == .enabled {
                for job in followers where job.status == .notRegistered {
                    try? await job.register(recording: nil, retrying: timing.registerRetry)
                }
            }
            return .current
        }
        if app.isOnReadOnlyVolume {
            return .readOnly(identity)
        }
        guard plan.holding.isEmpty else {
            return .pending(identity, plan, plan.offers(engineRevision: own.engine))
        }
        do {
            return try await finish(choices: [:]) { _ in }
        } catch {
            return .failed(Self.reason(error))
        }
    }

    // A registration this app did not record, as after an earlier osmatesd exited by itself; nothing runs.
    private func registerAgain(_ own: AppBuild) async -> UpdateSituation {
        do {
            try await agent.unregister()
            await unregisterFollowers()
            try await agent.register(recording: nil, retrying: timing.registerRetry)
            agent.recordRegistration(by: own.signature)
            await registerFollowers()
            return .current
        } catch LaunchAgentError.requiresApproval {
            await registerFollowers()
            return .needsApproval
        } catch {
            return .failed(Self.reason(error))
        }
    }

    // After osmatesd's agent, made or waiting for approval. A failure fails nothing: the next check registers them
    // again. The login job's run at the registration finds this login session recorded and starts nothing (ADR-0123
    // points 4 and 7); the helper's exits at once (ADR-0093 point 4).
    private func registerFollowers() async {
        for job in followers {
            try? await job.register(recording: nil, retrying: timing.registerRetry)
        }
    }

    private func unregisterFollowers() async {
        for job in followers {
            try? await job.unregister()
        }
    }

    // With the choices by item id; the others take their default. One finish at a time. `unattended`: a finish with
    // nobody at the Mac, `OSMates --finish-update`.
    @discardableResult
    public func finish(
        choices: [String: UpdateChoice], unattended: Bool = false, progress: @escaping Progress
    ) async throws
        -> UpdateSituation
    {
        guard let own = app.own.build, await !app.isReplaced() else { return .replaced }
        guard !app.isOnReadOnlyVolume else {
            throw LaunchAgentError.readOnlyVolume
        }
        let lease: any BundleLease
        do {
            lease = try await lock.acquire(
                at: lockFile, holder: WorkerLock(pid: processIdentifier, build: own.description))
        } catch BundleLockError.held(let holder) {
            let process = holder.map { " (process \($0.pid))" } ?? ""
            throw UpdateTransitionError.anotherFinish("Another OSMates finishes the update\(process).")
        }
        defer { withExtendedLifetime(lease) {} }
        let identity = try await service.identity()
        guard Self.isSamePath(identity.application, app.launchPath) else {
            throw UpdateTransitionError.otherCopy(identity)
        }
        var plan = try await service.plan()
        let refusals = plan.refusals(of: choices, engineRevision: own.engine)
        guard refusals.isEmpty else { throw UpdateTransitionError.notOffered(refusals.joined(separator: " ")) }
        let defaults = Dictionary(
            uniqueKeysWithValues: plan.offers(engineRevision: own.engine).compactMap { offer in
                offer.defaultChoice.map { (offer.id, $0) }
            })
        let chosen = defaults.merging(choices) { _, chosen in chosen }
        plan = try await service.drain(chosen, application: app.launchPath.path, unattended: unattended)
        await progress(.finishing(plan))
        // An osmatesd of this build ends the machines of another, and brings them back itself.
        let isCurrent = identity.build == own
        while isCurrent ? plan.items.contains(where: { $0.kind == .foreignMachine && $0.holds }) : plan.phase != .ready
        {
            // A step that failed waits for the person's next choice.
            if let failed = plan.holding.first(where: { $0.step == .failed }) {
                return .failed("\(failed.name): \(failed.reason ?? "its step failed")")
            }
            try await Task.sleep(for: timing.poll)
            // Drained, the earlier osmatesd answers another client of this build restarting, and launchd starts this
            // build's under the earlier registration, which `check()` makes again once nothing runs (point 8).
            if !isCurrent, await runs(own) {
                return try await followBringBack(progress)
            }
            plan = try await service.plan()
            await progress(.finishing(plan))
        }
        if isCurrent {
            return try await followBringBack(progress)
        }
        try await agent.unregister()
        await unregisterFollowers()
        do {
            try await agent.register(recording: nil, retrying: timing.registerRetry)
        } catch LaunchAgentError.requiresApproval {
            await registerFollowers()
            await progress(.needsApproval)
            return .needsApproval
        }
        try await waitForIdentity(of: own)
        agent.recordRegistration(by: own.signature)
        await registerFollowers()
        return try await followBringBack(progress)
    }

    private func runs(_ own: AppBuild) async -> Bool {
        guard let identity = try? await service.identity() else { return false }
        return identity.build == own && Self.isSamePath(identity.application, app.launchPath)
    }

    private func waitForIdentity(of own: AppBuild) async throws {
        let deadline = ContinuousClock.now + timing.identityWait
        var last = "it did not answer"
        while ContinuousClock.now < deadline {
            do {
                let identity = try await service.identity()
                if identity.build == own, Self.isSamePath(identity.application, app.launchPath) {
                    return
                }
                last = "\(identity) answered"
            } catch {
                last = Self.reason(error)
            }
            try await Task.sleep(for: timing.poll)
        }
        throw UpdateTransitionError.newDaemonSilent(
            "The new osmatesd did not answer within \(timing.identityWait.spoken): \(last).")
    }

    // Also for a finish run once this build's osmatesd already serves, while it may still bring machines back.
    public func followBringBack(_ progress: @escaping Progress) async throws -> UpdateSituation {
        let deadline = ContinuousClock.now + timing.bringBackWait
        while ContinuousClock.now < deadline {
            let machines = try await service.bringBackStatus()
            if !machines.isEmpty {
                await progress(.bringingBack(machines))
            }
            guard machines.contains(where: { !$0.isDone }) else {
                let notBack = machines.filter { $0.step != .started }
                let situation = notBack.isEmpty ? UpdateSituation.current : .notBack(notBack)
                await progress(situation)
                return situation
            }
            try await Task.sleep(for: timing.poll)
        }
        return .bringingBack(try await service.bringBackStatus())
    }

    // osmatesd names its app with links resolved, and the app may have been opened through one.
    public static func isSamePath(_ application: String, _ launchPath: URL) -> Bool {
        URL(filePath: application).resolvingSymlinksInPath().path == launchPath.resolvingSymlinksInPath().path
    }

    private static func reason(_ error: any Error) -> String {
        (error as? ServiceError)?.description ?? (error as? LaunchAgentError)?.description ?? String(describing: error)
    }
}

public enum UpdateTransitionError: Error, Hashable, Sendable, CustomStringConvertible {
    case anotherFinish(String)
    case otherCopy(ServiceIdentity)
    case newDaemonSilent(String)
    // A choice the item does not offer, as `--finish-update --choose` can give.
    case notOffered(String)

    public var description: String {
        switch self {
        case .anotherFinish(let reason): reason
        case .notOffered(let reason): reason
        case .otherCopy(let identity):
            "OSMates \(identity.build.version) at \(identity.application) runs the service; open that copy to finish."
        case .newDaemonSilent(let reason): reason
        }
    }
}
