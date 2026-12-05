import Foundation
import OSMatesDomain

// ADR-0152.
extension VirtualMachineRunner {
    struct DiscState {
        var isChanging = false
        // The open disc in each drive, from 0: an event about another one is about a disc that left already.
        var loaded: [Int: OpenedDisc] = [:]
        // The person's eject under way in each drive, from 0, which the guest's own eject answers.
        var ejects: [Int: GuestEjectWait] = [:]
        var nextEject = 0
        // The disc going into each drive, from 0, and whether the guest ejected it before the insert returned.
        var inserting: [Int: (disc: OpenedDisc, guestEjected: Bool)] = [:]
    }

    struct GuestEjectWait {
        let operation: Int
        // The guest's eject came before the wait began.
        var guestEjected = false
        var continuation: CheckedContinuation<Bool, Never>?
        var timer: Task<Void, Never>?
    }

    // Only the drives and this runner hold the discs once the machine is made, so that a descriptor closes once its disc
    // left and its reads ended.
    func makeMachine(_ assignment: inout MachineAssignment, networkPath: EgressPath) async throws
        -> any RunningMachine
    {
        let opened = try await startDiscs(of: &assignment.spec, assignment: assignment)
        return try await engine.makeMachine(
            for: assignment.spec, sharedNetwork: assignment.sharedNetwork, networkPath: networkPath,
            discs: MachineDiscs(
                discs: opened, clones: assignment.discClones, startsFromThem: assignment.startsFromDisc),
            macOS: assignment.macOS)
    }

    // A disc that does not open leaves its drive empty and its record goes, as a share that does not open is left out;
    // a required one fails the start, and so does any of a machine that starts from its discs, whose disk has no boot
    // loader, keeping its record (ADR-0204). Only a required drive's own disc, and drive 1's copy of an ISO in the
    // machine's bundle, may be inside the library.
    private func startDiscs(of spec: inout VirtualMachineSpec, assignment: MachineAssignment) async throws
        -> [OpenedDisc?]
    {
        var opened: [OpenedDisc?] = []
        for (index, drive) in (spec.discDrives ?? []).enumerated() {
            guard let disc = drive.disc else {
                opened.append(nil)
                continue
            }
            let isOwn =
                drive.required
                ? assignment.ownDiscs.contains { Self.samePath($0, disc) }
                : index == 0 && assignment.copiedDisc.map { Self.samePath($0, disc) } == true
            do {
                let image = try await open(disc, outside: isOwn ? [] : assignment.protectedFolders, within: nil)
                opened.append(image)
                discs.loaded[index] = image
            } catch {
                let name = DiscFile.name(of: disc)
                if drive.required {
                    throw ServiceError.discUnavailable(disc: name, reason: error)
                }
                if assignment.startsFromDisc {
                    throw StartFailure.nothingToStartFrom(disc: name, reason: error)
                }
                log("Disc drive \(index + 1) is empty: \(error.sentence(name: name))")
                spec.discDrives?[index].disc = nil
                opened.append(nil)
                setDisc(nil, inDrive: index)
                await record(.discUnavailable(drive: index + 1, name: name, reason: error.description))
            }
        }
        return opened
    }

    private static func samePath(_ one: URL, _ other: URL) -> Bool {
        one.standardizedFileURL.path(percentEncoded: false) == other.standardizedFileURL.path(percentEncoded: false)
    }

    // One budget for the open, the engine's preparation and its attach, without the wait for the turn. The drive changes
    // in a lifecycle turn, so that no pause, suspend or snapshot overlaps it, and the new disc is ready before the old
    // one goes.
    func applyDisc(_ change: DiscChange) async throws {
        try await refuseDiscChangeNow()
        guard let machine, await machine.takesDiscs else {
            throw ServiceError.discNotNow(machine: machineName, .atStart)
        }
        let drives = assignment?.spec.discDrives ?? []
        guard let index = change.index(among: drives), !drives[index].required else {
            let required = change.index(among: drives) != nil
            throw ServiceError.noDiscDrive(machine: machineName, drive: change.drive, required: required)
        }
        let opening = ContinuousClock.now
        var opened: OpenedDisc?
        if let disc = change.disc {
            do {
                opened = try await open(disc, outside: assignment?.protectedFolders ?? [], within: timing.discOpen)
            } catch {
                throw ServiceError.discUnavailable(disc: DiscFile.name(of: disc), reason: error)
            }
        }
        let budget = timing.discOpen - (ContinuousClock.now - opening)
        try await withLifecycleTurn {
            let deadline = ContinuousClock.now + budget
            try await refuseDiscChangeNow()
            discs.isChanging = true
            publishDiscs()
            defer {
                discs.isChanging = false
                publishDiscs()
            }
            var prepared: (any PreparedDisc)?
            if let opened {
                prepared = try await withRunningMachine {
                    try await $0.prepareDisc(opened, for: index, within: Self.left(deadline))
                }
            }
            do {
                if let current = disc(inDrive: index) {
                    try await ejectDisc(index, name: DiscFile.name(of: current), for: change)
                }
                if let prepared {
                    try await insert(prepared, into: index, drive: change.drive, deadline: deadline)
                }
            } catch {
                prepared?.discard()
                throw error
            }
        }
    }

    // The guest sees the disc while the insert is under way, and may eject it before the insert returns.
    private func insert(
        _ prepared: any PreparedDisc, into index: Int, drive: Int, deadline: ContinuousClock.Instant
    ) async throws {
        let disc = prepared.opened
        discs.inserting[index] = (disc, false)
        defer { discs.inserting[index] = nil }
        _ = try await withRunningMachine { try await $0.insertDisc(prepared, into: index, within: Self.left(deadline)) }
        // Settled before the records' awaits: a later guest eject finds the disc loaded, and a run that ended keeps no
        // descriptor but the path for its next start.
        let ejected = discs.inserting[index]?.guestEjected == true
        discs.inserting[index] = nil
        if !ejected, !runEnded {
            discs.loaded[index] = disc
        }
        setDisc(ejected ? nil : disc.path, inDrive: index)
        await record(.discInserted(drive: drive, name: disc.name))
        guard ejected else { return }
        log("The guest ejected \(disc.name) from disc drive \(index + 1) as it went in.")
        await record(.discEjected(drive: index + 1, name: disc.name, by: .guest))
    }

    private static func left(_ deadline: ContinuousClock.Instant) -> Duration {
        max(.zero, deadline - .now)
    }

    private func refuseDiscChangeNow() async throws {
        guard let machine, await machine.isRunning, state == .running || state == .paused else {
            throw ServiceError.discNotNow(machine: machineName, state == .starting ? .starting : .stopping)
        }
        if pauseReason != nil { throw ServiceError.discNotNow(machine: machineName, .paused) }
        if isShuttingDown || isSuspending { throw ServiceError.discNotNow(machine: machineName, .stopping) }
        if installation != nil { throw ServiceError.discNotNow(machine: machineName, .creating) }
    }

    // A disc the guest holds stays in until the guest ejects it or the person forces it out. The wait is in place before
    // the guest is asked, so that an answer that comes at once is not taken for the guest's own eject.
    private func ejectDisc(_ index: Int, name: String, for change: DiscChange) async throws {
        let wasHeld = await machine?.discs().first { $0.drive == index + 1 }?.isHeldByGuest ?? false
        let operation = beginEject(index)
        defer { endEject(index, operation) }
        let ejection = try await withRunningMachine { try await $0.ejectDisc(from: index, force: change.force) }
        switch ejection {
        case .empty:
            // Only the guest's eject, on the engine, empties a drive behind the runner's back.
            if discs.ejects[index]?.guestEjected == true {
                await record(.discEjected(drive: index + 1, name: name, by: .guest))
            }
        case .ejected:
            await record(.discEjected(drive: index + 1, name: name, by: change.force && wasHeld ? .forced : .person))
        case .askedGuest:
            log("Disc drive \(index + 1): the guest holds \(name), so it was asked to eject it.")
            guard await guestEjects(index, operation) else {
                throw ServiceError.discHeldByGuest(
                    machine: machineName, disc: name, system: assignment?.spec.system, change: change)
            }
            await record(.discEjected(drive: index + 1, name: name, by: .person))
        }
        discs.loaded[index] = nil
        setDisc(nil, inDrive: index)
    }

    private func beginEject(_ index: Int) -> Int {
        discs.nextEject += 1
        discs.ejects[index] = GuestEjectWait(operation: discs.nextEject)
        return discs.nextEject
    }

    private func endEject(_ index: Int, _ operation: Int) {
        guard let wait = discs.ejects[index], wait.operation == operation else { return }
        discs.ejects[index] = nil
        wait.timer?.cancel()
        wait.continuation?.resume(returning: wait.guestEjected)
    }

    // True once the guest ejected the disc of drive `index` within its wait.
    private func guestEjects(_ index: Int, _ operation: Int) async -> Bool {
        guard let wait = discs.ejects[index], wait.operation == operation else { return false }
        if wait.guestEjected { return true }
        let limit = timing.discGuestWait
        return await withCheckedContinuation { continuation in
            discs.ejects[index]?.continuation = continuation
            discs.ejects[index]?.timer = Task { [weak self] in
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                await self?.endGuestEjectWait(index, operation, ejected: false)
            }
        }
    }

    private func endGuestEjectWait(_ index: Int, _ operation: Int, ejected: Bool) {
        guard var wait = discs.ejects[index], wait.operation == operation else { return }
        wait.guestEjected = wait.guestEjected || ejected
        wait.timer?.cancel()
        wait.timer = nil
        let continuation = wait.continuation
        wait.continuation = nil
        discs.ejects[index] = wait
        continuation?.resume(returning: wait.guestEjected)
    }

    // The guest's START STOP UNIT on the engine: the answer to an eject under way, else its own, unless it is about a
    // disc that left already.
    func noteGuestEject(_ index: Int, disc: OpenedDisc) async {
        if discs.inserting[index]?.disc === disc {
            discs.inserting[index]?.guestEjected = true
            return
        }
        guard discs.loaded[index] === disc else { return }
        if let wait = discs.ejects[index] {
            return endGuestEjectWait(index, wait.operation, ejected: true)
        }
        discs.loaded[index] = nil
        log("The guest ejected \(disc.name) from disc drive \(index + 1).")
        setDisc(nil, inDrive: index)
        await record(.discEjected(drive: index + 1, name: disc.name, by: .guest))
    }

    // A disc the engine could not take as it built the machine, such as Virtualization.framework's clone of one on
    // another volume.
    func noteUnavailableDisc(_ index: Int, name: String, reason: DiscRefusal) async {
        log("Disc drive \(index + 1) is empty: \(reason.sentence(name: name))")
        discs.loaded[index] = nil
        setDisc(nil, inDrive: index)
        await record(.discUnavailable(drive: index + 1, name: name, reason: reason.description))
    }

    // At the run's end, failed start or not: a window kept after the stop holds no descriptor, and the drives keep
    // their paths for the next start.
    func releaseDiscs() {
        discs.loaded = [:]
    }

    private func disc(inDrive index: Int) -> URL? {
        guard let drives = assignment?.spec.discDrives, drives.indices.contains(index) else { return nil }
        return drives[index].disc
    }

    private func setDisc(_ disc: URL?, inDrive index: Int) {
        recordDisc(disc, inDrive: index)
        publishDiscs()
    }

    func publishDiscs() {
        let drives = assignment?.spec.discDrives
        let isChanging = discs.isChanging
        publish {
            $0.discDrives = drives
            $0.isChangingDisc = isChanging
        }
    }

    public func discDrives() async throws -> [DiscDrive] {
        assignment?.spec.discDrives ?? []
    }

    // `limit` nil waits as long as macOS's question does, as a start does for a share's folder.
    private func open(_ disc: URL, outside protected: [URL], within limit: Duration?) async throws(DiscRefusal)
        -> OpenedDisc
    {
        guard let discImages else { throw .unreadable("this worker opens no discs") }
        return try await discImages.open(disc, outside: protected, within: limit)
    }
}
