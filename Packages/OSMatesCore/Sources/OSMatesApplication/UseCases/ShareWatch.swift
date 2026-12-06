import Foundation
import OSMatesDomain

// Notes the return paths of a machine's writable shares when it starts, compares them when it stops or an agent's
// session ends, and announces what programs in it changed, which the trail records a line a file and the person is
// told of (ADR-0168). The host cannot see who writes through a share, so the comparison is all there is. Every read
// runs off the requests' path, on a queue of its own, one machine's steps in order.
public actor ShareWatch: MachineEventSink {
    public struct Timing: Sendable {
        // How long a baseline an earlier osmatesd left waits for its machine's worker to rejoin before it is compared
        // as stopped.
        public var rejoinWait: Duration
        // The clock a wait for a repository's read counts on, which tests hold still.
        var readClock: @Sendable () -> ContinuousClock.Instant = { .now }

        public init(rejoinWait: Duration = VirtualMachineSupervisor.rejoinGrace + .seconds(30)) {
            self.rejoinWait = rejoinWait
        }
    }

    private let target: any ShareWatchTarget
    private let scanner: ShareScanner
    private let store: (any ShareWatchStore)?
    private let timing: Timing
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "com.osmates.OSMates.share-watch", qos: .utility, attributes: .concurrent)
    private let events: AsyncStream<VirtualMachineEvent>
    private let incoming: AsyncStream<VirtualMachineEvent>.Continuation

    // Running machines', an empty one for a machine without a writable share.
    private var baselines: [VirtualMachineID: ShareBaseline] = [:]
    private var work: [VirtualMachineID: (token: UUID, task: Task<Void, Never>)] = [:]
    private var sessionComparisons: Set<VirtualMachineID> = []
    // By folder, whether it holds a repository, and the reads that will say.
    private var repositories: [String: Bool] = [:]
    private var repositoryReads: [String: Task<Void, Never>] = [:]

    public init(
        target: any ShareWatchTarget, files: any ShareFiles, store: (any ShareWatchStore)? = nil,
        limits: ShareScanLimits = .standard, timing: Timing = Timing(), now: @escaping @Sendable () -> Date = { .now },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.target = target
        scanner = ShareScanner(files: files, limits: limits)
        self.store = store
        self.timing = timing
        self.now = now
        self.log = log
        (events, incoming) = AsyncStream.makeStream(
            of: VirtualMachineEvent.self, bufferingPolicy: .bufferingNewest(2000))
    }

    public nonisolated func note(_ event: VirtualMachineEvent) {
        incoming.yield(event)
    }

    // Once, for osmatesd's life: the baselines an earlier osmatesd left, then each event.
    public func run() async {
        takeBack()
        for await event in events {
            take(event)
        }
    }

    // A worker that rejoins keeps its run's baseline; a machine that ended while osmatesd was away is compared once
    // the wait for its worker is over.
    private func takeBack() {
        let ids: [VirtualMachineID]
        do {
            ids = try store?.machines() ?? []
        } catch {
            log("The baselines of shares an earlier osmatesd left cannot be listed: \(error)")
            return
        }
        for id in ids where baselines[id] == nil {
            do {
                if let baseline = try store?.load(id) {
                    baselines[id] = baseline
                }
            } catch {
                log("The baseline of the shares of \(id) cannot be read: \(error)")
            }
        }
        guard !ids.isEmpty else { return }
        let wait = timing.rejoinWait
        Task {
            try? await Task.sleep(for: wait)
            self.compareLeft(ids)
        }
    }

    private func compareLeft(_ ids: [VirtualMachineID]) {
        for id in ids {
            enqueue(id) {
                guard await self.target.machine(id) == nil else { return }
                await self.end(id, .stop)
            }
        }
    }

    func take(_ event: VirtualMachineEvent) {
        let id = event.machine
        switch event.kind {
        case .state(.starting, _):
            enqueue(id) { await self.begin(id) }
        case .state(.running, _):
            enqueue(id) { await self.keep(id) }
        case .state(let state, _) where state.isFinal:
            enqueue(id) { await self.end(id, .stop) }
        case .settingsChanged:
            enqueue(id) { await self.extend(id) }
        default:
            break
        }
    }

    // An agent's session ended: every running machine's writable shares are compared, since the host cannot tell
    // which program wrote them. A comparison that waits takes the ends that come meanwhile.
    public func sessionEnded() {
        for (id, baseline) in baselines where !baseline.shares.isEmpty && !sessionComparisons.contains(id) {
            sessionComparisons.insert(id)
            enqueue(id) { await self.compareAtSessionEnd(id) }
        }
    }

    // One machine's steps in the order their events came.
    private func enqueue(_ id: VirtualMachineID, _ step: @escaping @Sendable () async -> Void) {
        let previous = work[id]?.task
        let token = UUID()
        let task = Task {
            await previous?.value
            await step()
            self.finished(id, token)
        }
        work[id] = (token, task)
    }

    private func finished(_ id: VirtualMachineID, _ token: UUID) {
        if work[id]?.token == token {
            work[id] = nil
        }
    }

    func hasBaseline(of id: VirtualMachineID) -> Bool {
        baselines[id] != nil
    }

    // Until every step queued so far has run.
    func settled() async {
        while let (_, task) = work.values.first {
            await task.value
        }
    }

    // MARK: - Steps

    // A run that ended unseen is compared first.
    private func begin(_ id: VirtualMachineID) async {
        if baselines[id] != nil {
            await end(id, .stop)
        }
        guard let machine = await target.machine(id) else { return }
        var baseline = ShareBaseline(machine: machine.name, takenAt: now())
        for share in machine.shares where !share.readOnly {
            if let scan = await read(share, of: id, name: machine.name) {
                baseline.shares.append(ShareBaseline.Share(share: share, scan: scan))
            }
        }
        baselines[id] = baseline
        remember(baseline, of: id)
    }

    // A run osmatesd did not see start: the stored baseline if one is left, else one from now.
    private func keep(_ id: VirtualMachineID) async {
        guard baselines[id] == nil else { return }
        if let stored = try? store?.load(id) {
            baselines[id] = stored
            return
        }
        await begin(id)
    }

    // A share added or made writable while the machine runs joins the baseline; one removed or made read-only stays
    // until the next comparison.
    private func extend(_ id: VirtualMachineID) async {
        guard let machine = await target.machine(id) else { return }
        guard var baseline = baselines[id] else {
            await begin(id)
            return
        }
        let added = machine.shares.filter { !$0.readOnly && !baseline.holds($0.folder) }
        guard !added.isEmpty else { return }
        for share in added {
            if let scan = await read(share, of: id, name: machine.name) {
                baseline.shares.append(ShareBaseline.Share(share: share, scan: scan))
            }
        }
        baselines[id] = baseline
        remember(baseline, of: id)
    }

    private func end(_ id: VirtualMachineID, _ moment: ReturnPathReport.Moment) async {
        guard let baseline = baselines.removeValue(forKey: id) else { return }
        _ = await compare(baseline, of: id, moment)
        do {
            try store?.remove(id)
        } catch {
            log("The baseline of the shares of \(baseline.machine) cannot be removed: \(error)")
        }
    }

    // The scans of this comparison become the baseline of the shares still writable, and new ones join it.
    private func compareAtSessionEnd(_ id: VirtualMachineID) async {
        sessionComparisons.remove(id)
        guard let baseline = baselines[id], !baseline.shares.isEmpty, let machine = await target.machine(id) else {
            return
        }
        let scans = await compare(baseline, of: id, .sessionEnd)
        var next = ShareBaseline(machine: machine.name, takenAt: now())
        for share in machine.shares where !share.readOnly {
            let path = Self.path(of: share.folder)
            if let scan = scans[path] {
                next.shares.append(ShareBaseline.Share(share: share, scan: scan))
            } else if let scan = await read(share, of: id, name: machine.name) {
                next.shares.append(ShareBaseline.Share(share: share, scan: scan))
            }
        }
        baselines[id] = next
        remember(next, of: id)
    }

    // Each share read again against its baseline; what changed is announced at once, at most `listed` files of it.
    private func compare(_ baseline: ShareBaseline, of id: VirtualMachineID, _ moment: ReturnPathReport.Moment) async
        -> [String: ShareScan]
    {
        var changes: [ReturnPathChange] = []
        var scans: [String: ShareScan] = [:]
        for entry in baseline.shares {
            guard
                let scan = await read(
                    entry.share, of: id, name: baseline.machine, hooksFolders: entry.scan.hooksFolders,
                    announcingCut: false)
            else { continue }
            scans[Self.path(of: entry.share.folder)] = scan
            changes += scan.changes(since: entry.scan, share: entry.share)
        }
        if !changes.isEmpty {
            await target.announce(
                .returnPathsChanged(.bounded(changes, moment: moment)), for: id, name: baseline.machine)
        }
        return scans
    }

    // A share that cannot be read, or whose scan stopped short, is announced with the reason.
    private func read(
        _ share: SharedFolder, of id: VirtualMachineID, name: String, hooksFolders: [String] = [],
        announcingCut: Bool = true
    ) async -> ShareScan? {
        let path = Self.path(of: share.folder)
        switch await scan(path, hooksFolders: hooksFolders) {
        case .success(let scan):
            repositories[path] = !scan.repositories.isEmpty
            if announcingCut, let leftOut = scan.leftOut {
                await target.announce(
                    .returnPathsUnwatched(share: share.name, reason: "only part of it is checked: \(leftOut)"),
                    for: id, name: name)
            }
            return scan
        case .failure(let error):
            await target.announce(
                .returnPathsUnwatched(share: share.name, reason: "its folder cannot be read: \(error)"), for: id,
                name: name)
            return nil
        }
    }

    private nonisolated func scan(_ path: String, hooksFolders: [String]) async -> Result<ShareScan, any Error> {
        let scanner = scanner
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Result { try scanner.scan(path, hooksFolders: hooksFolders) })
            }
        }
    }

    private func remember(_ baseline: ShareBaseline, of id: VirtualMachineID) {
        do {
            if baseline.shares.isEmpty {
                try store?.remove(id)
            } else {
                try store?.save(baseline, of: id)
            }
        } catch {
            log("The baseline of the shares of \(baseline.machine) cannot be saved: \(error)")
        }
    }

    // MARK: - Repositories

    // The writable shares that hold a repository, as last read. A folder not read yet is read meanwhile, and `fresh`
    // reads each again; either waits up to `waiting` for those reads.
    public func repositoryShares(among shares: [SharedFolder], waiting: Duration = .zero, fresh: Bool = false) async
        -> [String]
    {
        let writable = shares.filter { !$0.readOnly }
        let deadline = timing.readClock() + waiting
        var reads: [String] = []
        for share in writable {
            let path = Self.path(of: share.folder)
            if fresh || repositories[path] == nil {
                startReading(path)
                reads.append(path)
            }
        }
        while timing.readClock() < deadline, reads.contains(where: { repositoryReads[$0] != nil }) {
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                break
            }
        }
        return writable.filter { repositories[Self.path(of: $0.folder)] == true }.map(\.name)
    }

    private func startReading(_ path: String) {
        guard repositoryReads[path] == nil else { return }
        let scanner = scanner
        let queue = queue
        repositoryReads[path] = Task {
            let holds = await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: scanner.holdsRepository(path)) }
            }
            self.noteRepository(path, holds: holds)
        }
    }

    private func noteRepository(_ path: String, holds: Bool?) {
        repositories[path] = holds ?? false
        repositoryReads[path] = nil
    }

    private static func path(of folder: URL) -> String {
        folder.standardizedFileURL.path(percentEncoded: false)
    }
}
