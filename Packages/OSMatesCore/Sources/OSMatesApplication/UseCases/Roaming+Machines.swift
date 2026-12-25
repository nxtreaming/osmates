import CryptoKit
import Foundation
import OSMatesDomain

// A roaming machine's checkpoints and moves (ADR-0260 points 8 to 13, 15, 18 and 19): `roam enable`, a checkpoint, a
// park, a move here, forced or not, `roam status` and `roam disable`.
extension Roaming {
    func serveMachines(_ request: RoamingRequest, progress: @escaping FileTransfers.Progress) async throws
        -> RoamingReply
    {
        switch request {
        case .enable(let machine, let store): .machine(try await enable(machine, store: store, progress: progress))
        case .checkpoint(let machine): .machine(try await checkpoint(machine, progress: progress))
        case .park(let machine): .machine(try await park(machine, progress: progress))
        case .moveHere(let machine, let name, let volume, let force):
            .machine(try await moveHere(machine, name: name, volume: volume, force: force, progress: progress))
        case .prefetch(let machine): .machine(try await prefetch(machine, progress: progress))
        case .status(let machine): .machines(try await status(machine))
        case .disable(let machine, false): .machine(try await disable(machine))
        case .disable(let machine, true): .machine(try await disableHere(machine))
        case .setCheckpointAtShutdown(let on): try setCheckpointAtShutdown(on)
        case .addStore, .testStore, .removeStore, .replaceCredential, .stores, .devices, .approve, .removeDevice,
            .join, .replaceRecoveryKey, .useRecoveryKey, .dismissRecoveryOffer:
            try await serve(request)
        }
    }

    private func setCheckpointAtShutdown(_ on: Bool) throws -> RoamingReply {
        guard let settings else { throw Self.noMachines }
        settings.setCheckpointsAtShutdown(on)
        return .done
    }

    static let noMachines = ServiceError.invalidInput("This osmatesd moves no machines.")

    var library: any RoamingBundles {
        get throws {
            guard let bundles else { throw Self.noMachines }
            return bundles
        }
    }

    // MARK: - Enable

    // The first checkpoint, then the pointer, with this Mac as the machine's Mac. On the machine's Mac, a pointer the
    // store lost, or one that doesn't verify, is made again one above the highest sequence this Mac kept, unless the
    // store's manifests say the machine went on elsewhere. Whoever took it, or a disable that stopped, may have deleted
    // more, so this checkpoint heads every object its manifest names (ADR-0260 point 6).
    private func enable(_ name: String, store: String, progress: @escaping FileTransfers.Progress) async throws
        -> RoamingMachineStatus
    {
        try await editions.require(.machineRoaming, .add)
        let library = try library
        let bundle = try await library.machine(named: name)
        let machine = bundle.configuration
        guard machine.operatingSystem == .windows || machine.operatingSystem == .linux else {
            throw ServiceError.roaming(.systemDoesNotRoam)
        }
        guard !machine.isTemplate, !machine.isEphemeral else {
            throw ServiceError.roaming(.kindDoesNotRoam(machine: machine.name))
        }
        let roamingID = machine.roaming?.roamingID ?? makeRoamingID()
        var context = try await context(store, roamingID: roamingID, name: machine.name)
        let me = context.me
        var unverified: String?
        if let roaming = machine.roaming {
            guard roaming.store == store else {
                throw ServiceError.roaming(.roamsAlready(machine: machine.name, store: roaming.store))
            }
            await endHistory(roamingID)
            let read = try await readPointer(&context)
            let standing = context.standing(of: bundle)
            switch standing {
            case .here, .enabling:
                switch read {
                case .accepted: return try await endEnable(bundle, in: &context)
                case .missing: break
                case .unverified(let etag, _): unverified = etag
                case .rolledBack: try movedAway(read, in: context)
                }
                try await checkLostPointer(in: &context)
                context.record.verifiesObjects = true
            case .parking, .arriving, .parked, .fork: try refuse(standing, read, in: context)
            }
        } else {
            // Its keys, which the first checkpoint seals for the store, are read first: a TPM this Mac can't open
            // refuses the enable before it records anything, and the machine stays as it was.
            _ = try await library.machineKeys(of: bundle.id)
            context.record.enabling = true
            try keep(context)
            try await library.setRoaming(.init(store: store, roamingID: roamingID, mac: nil), of: bundle.id)
        }
        let epoch = try await currentEpoch(bundle, in: &context)
        let sequence = context.record.highest + 1
        holdAwake(machine.name)
        defer { releaseAwake() }
        let sent = try await send(
            bundle, epoch: epoch, sequence: sequence, previous: context.record.pointer?.manifest, in: &context,
            progress: progress)
        let pointer = RoamingPointer(
            roamingID: roamingID, sequence: sequence, mac: me, manifest: sent.digest, checkpointAt: sent.manifest.madeAt
        )
        try await closing(sent) {
            if case .lost(let read) = try await writePointer(
                pointer, ifMatch: unverified, kind: .enable, in: &context)
            {
                try lost(read, in: context)
            }
        }
        try await finish(sent, sequence: sequence, bundle: bundle, in: &context)
        let enabled = try await endEnable(bundle, in: &context)
        startHistory(store: store, roamingID: roamingID, machine: machine.name)
        return enabled
    }

    // The pointer names this Mac, over the disks this bundle has: it is the machine's Mac from here on.
    private func endEnable(_ bundle: RoamingBundle, in context: inout MachineContext) async throws
        -> RoamingMachineStatus
    {
        if bundle.configuration.roaming?.mac != context.me {
            try await library.setRoaming(
                MachineRoaming(store: context.store, roamingID: context.roamingID, mac: context.me), of: bundle.id)
        }
        if context.record.enabling {
            context.record.enabling = false
            try keep(context)
        }
        return try await status(of: context, bundle: try await library.machine(named: bundle.name))
    }

    // A pointer gone from the store: a Mac that missed a forced move still keeps its own write as the newest pointer,
    // and only another Mac's checkpoint above it says the machine went on there. Only one this Mac opens and verifies
    // counts, signed by a Mac of the store with an epoch's key: anyone with the store's credential can put any other
    // object there. The newest such checkpoint names the Mac that has the machine, unless a roster removed it since,
    // and a security event records it.
    private func checkLostPointer(in context: inout MachineContext) async throws {
        let kept = context.record.pointer?.sequence ?? 0
        let chain = try context.session.chain()
        let others = Set(chain.newest.macs.map(\.device) + chain.removed.map(\.mac.device)).subtracting([context.me])
        var keys: [UInt64: MachineKey] = [:]
        for found in try await storeKeys(context) {
            keys[found.epoch] = MachineKey(found.key)
        }
        var newest: (signer: String, sequence: UInt64)?
        let prefix = RoamingObjectKey.manifests(context.roamingID)
        for listed in try await list(prefix, in: context.session) {
            let digest = String(listed.key.dropFirst(prefix.count))
            guard let object = try await context.session.store.get(listed.key, limit: Self.largestManifest),
                let claims = SealedManifest.claims(of: object.data, digest: digest), others.contains(claims.signer)
            else { continue }
            let found: (manifest: RoamingManifest, signer: String)
            do {
                found = try await signedManifest(digest, vouched: false, keys: keys, in: context)
            } catch {
                switch error {
                case ServiceError.roaming(.storeUnavailable), ServiceError.roaming(.storeRefused),
                    is CancellationError:
                    throw error
                default:
                    log("\(listed.key) doesn't verify here, so it counts for nothing: \(error)")
                    continue
                }
            }
            guard found.manifest.sequence > max(kept, newest?.sequence ?? 0) else { continue }
            newest = (found.signer, found.manifest.sequence)
        }
        guard let newest else { return }
        try noteNow(
            RoamingSecurityEvent(
                store: context.store, kind: .pointerMissing, roster: chain.newest.number,
                reason: "checkpoint \(newest.sequence) of \(newest.signer) is above this Mac's",
                roamingID: context.roamingID, sequence: newest.sequence),
            once: "lost \(context.roamingID) \(newest.sequence)", in: &context.session)
        let mac = chain.newest.mac(newest.signer) == nil ? nil : macName(newest.signer, context)
        throw ServiceError.roaming(
            .pointerLost(store: context.store, machine: context.name, mac: mac, sequence: newest.sequence))
    }

    // MARK: - Checkpoint

    private func checkpoint(_ name: String, progress: @escaping FileTransfers.Progress) async throws
        -> RoamingMachineStatus
    {
        try await editions.require(.machineRoaming, .keep)
        let bundle = try await library.machine(named: name)
        var context = try await machinesMac(bundle)
        try await checkpoint(bundle, in: &context, progress: progress)
        startHistory(store: context.store, roamingID: context.roamingID, machine: bundle.name)
        return try await status(of: context, bundle: bundle)
    }

    // The machine's context on its Mac, its pointer read again; a rolled-back one is answered first. A running history
    // job ends before anything else.
    func machinesMac(_ bundle: RoamingBundle) async throws -> MachineContext {
        guard let roaming = bundle.configuration.roaming else {
            throw ServiceError.roaming(.notRoaming(machine: bundle.name))
        }
        var context = try await context(roaming.store, roamingID: roaming.roamingID, name: bundle.name)
        await endHistory(roaming.roamingID)
        let read = try await readPointer(&context)
        let standing = context.standing(of: bundle)
        switch standing {
        case .here: try await settle(read, in: &context)
        case .enabling: throw ServiceError.roaming(.enableStopped(store: context.store, machine: context.name))
        case .parking, .arriving, .parked, .fork: try refuse(standing, read, in: context)
        }
        return context
    }

    // The pointer read on the machine's Mac, which answers one put back and goes no further without its own.
    private func settle(_ read: PointerRead, in context: inout MachineContext) async throws {
        switch read {
        case .accepted: break
        case .rolledBack(let pointer, _, let etag): try await answerRollback(pointer, etag: etag, in: &context)
        case .missing: throw ServiceError.roaming(.pointerGone(store: context.store, machine: context.name))
        case .unverified: try movedAway(read, in: context)
        }
    }

    // The machine's Mac writes its own pointer again, one above the highest sequence it saw, and its next checkpoint
    // heads every object its manifest names (ADR-0260 point 6).
    private func answerRollback(_ rolled: RoamingPointer, etag: String, in context: inout MachineContext) async throws {
        guard let kept = context.record.pointer else { throw ServiceError.roaming(.parked(machine: context.name)) }
        let answer = RoamingPointer(
            roamingID: context.roamingID, sequence: context.record.highest + 1, mac: context.me,
            manifest: kept.manifest, checkpointAt: kept.checkpointAt,
            forcedFrom: RoamingPointer.Force(mac: rolled.mac ?? context.me, sequence: rolled.sequence))
        guard case .landed = try await writePointer(answer, ifMatch: etag, kind: .rollbackAnswer, in: &context) else {
            throw ServiceError.roaming(
                .rollbackRefused(
                    store: context.store, machine: context.name, held: kept.sequence, found: rolled.sequence))
        }
        context.record.verifiesObjects = true
        try keep(context)
        try noteNow(
            RoamingSecurityEvent(
                store: context.store, kind: .rollbackAnswered, roster: try context.session.chain().newest.number,
                reason: "pointer \(rolled.sequence) replaced", roamingID: context.roamingID, sequence: answer.sequence),
            in: &context.session)
        await noteMachine(
            .roamingRollback(store: context.store, held: kept.sequence, found: rolled.sequence, answered: true),
            roamingID: context.roamingID)
    }

    // ADR-0260 point 9's steps, on the machine's Mac.
    func checkpoint(
        _ bundle: RoamingBundle, in context: inout MachineContext, progress: @escaping FileTransfers.Progress
    )
        async throws
    {
        guard let kept = context.record.pointer else { throw ServiceError.roaming(.parked(machine: context.name)) }
        holdAwake(context.name)
        defer { releaseAwake() }
        let epoch = try await currentEpoch(bundle, in: &context)
        let sequence = max(kept.sequence, context.record.highest) + 1
        let sent = try await send(
            bundle, epoch: epoch, sequence: sequence, previous: kept.manifest, in: &context, progress: progress)
        let pointer = RoamingPointer(
            roamingID: context.roamingID, sequence: sequence, mac: context.me, manifest: sent.digest,
            checkpointAt: sent.manifest.madeAt)
        try await closing(sent) {
            if case .lost(let read) = try await writePointer(
                pointer, ifMatch: kept.etag, kind: .checkpoint, in: &context)
            {
                try lost(read, in: context)
            }
            try await recheck(sent, key: epoch.1, in: &context)
        }
        try await finish(sent, sequence: sequence, bundle: bundle, in: &context)
    }

    private func closing(_ sent: Sent, _ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            await sent.files.close()
            throw error
        }
    }

    // The epoch a checkpoint goes out in, `roam enable`'s first one included (ADR-0260 point 15): the newest one this
    // Mac accepts while it began at or after the newest roster that ended every earlier epoch, every Mac it is sealed
    // to is in the newest roster, this Mac opens it and holds no other key of its number or a later one. Otherwise the
    // next one, above every epoch this Mac accepts or holds, with a new key. Either joins the local key protector,
    // whose keys stay as they are, and the TPM's state is sealed again with it.
    private func currentEpoch(_ bundle: RoamingBundle, in context: inout MachineContext) async throws -> (
        UInt64, MachineKey
    ) {
        var followed = false
        for _ in 1...Self.attempts {
            let local = try await library.machineKeys(of: bundle.id)
            let localTop = local.epochs.keys.max() ?? 0
            let rosters = context.session.state.rosters
            let found = try await storeEpochs(context)
            let chain = try context.session.chain()
            // One sealed for a roster past the newest has the rosters read again first, as `putKeyProtector` does.
            if !followed, found.contains(where: { ($0.protector?.roster ?? 0) > chain.newest.number }) {
                followed = true
                try await refreshAsMember(&context.session)
            }
            if try holdsOthers(than: rosters, in: &context) { continue }
            // Anything else at a key protector's place is whatever someone with the store's credential put there.
            let newest = found.first { $0.accepted != nil || $0.isNewer }
            if newest?.isNewer == true {
                throw ServiceError.roaming(.keyProtectorTooNew(store: context.store, machine: context.name))
            }
            if let current = newest, let protector = current.accepted, let key = current.key,
                let machineKey = MachineKey(key), protector.began >= chain.epochsFrom,
                chain.newest.recipients.isSuperset(of: protector.recipients), current.epoch >= localTop,
                local.epochs[current.epoch].map({ $0 == key }) ?? true
            {
                // An approval puts its roster before it seals the epoch for the Mac it let in.
                if Set(protector.recipients) != chain.newest.recipients {
                    guard try await sealAgain(current, protector, key: key, for: chain.newest, in: &context) else {
                        continue
                    }
                }
                if local.epochs[current.epoch] == nil {
                    try await seal(local, adding: (current.epoch, key), bundle: bundle, chain: chain)
                }
                if try holdsOthers(than: rosters, in: &context) { continue }
                return (current.epoch, machineKey)
            }
            let top = max(localTop, newest?.epoch ?? 0)
            guard top < RoamingObjectKey.lastEpoch else {
                throw ServiceError.roaming(
                    .storeDamaged(store: context.store, reason: .keysUsedUp(machine: context.name)))
            }
            let made = MachineKey.make()
            let protector = try RoamingKeyProtector.seal(
                made, roamingID: context.roamingID, epoch: top + 1, began: chain.newest.number, for: chain.newest,
                signedBy: context.signer)
            // Another Mac's protector that took the number is weighed as the store's newest, from the start.
            guard try await putKeyProtector(protector, key: made, in: &context) == made,
                let madeKey = MachineKey(made)
            else { continue }
            try await seal(local, adding: (top + 1, made), bundle: bundle, chain: chain)
            if try holdsOthers(than: rosters, in: &context) { continue }
            return (top + 1, madeKey)
        }
        throw ServiceError.roaming(
            .storeUnavailable(store: context.store, reason: .keysKeptChanging(machine: context.name)))
    }

    // Whether this Mac holds other rosters than the ones a send chose by, which the session then has: it read one since,
    // or made one, a removal or an approval.
    private func holdsOthers(than rosters: [Data], in context: inout MachineContext) throws -> Bool {
        if let kept = try stores().first(where: { $0.name == context.store })?.rosters,
            !context.session.state.rosters.starts(with: kept)
        {
            context.session.state.rosters = kept
            _ = try context.session.member()
        }
        return context.session.state.rosters != rosters
    }

    // False when the key protector changed since it was read.
    private func sealAgain(
        _ current: StoreEpoch, _ protector: RoamingKeyProtector, key: Data, for roster: Roster,
        in context: inout MachineContext
    ) async throws -> Bool {
        guard let etag = current.etag else { return false }
        let sealed = try RoamingKeyProtector.seal(
            key, roamingID: context.roamingID, epoch: current.epoch, began: protector.began, for: roster,
            signedBy: context.signer)
        let objectKey = RoamingObjectKey.keyProtector(context.roamingID, epoch: current.epoch)
        if case .replaced = try await replace(objectKey, sealed.bytes, ifMatch: etag, in: &context.session) {
            return true
        }
        return false
    }

    private func seal(
        _ local: MachineKeys, adding epoch: (UInt64, Data), bundle: RoamingBundle, chain: RosterChain
    ) async throws {
        var epochs = local.epochs
        epochs[epoch.0] = epoch.1
        guard let keys = MachineKeys(epochs) else { throw ServiceError.tpmKeyUnavailable(machine: bundle.name) }
        try await library.sealKeys(keys, of: bundle.id, to: try recipients(chain.newest))
    }

    // The roster's Macs and its recovery recipient, which covers the store's machines (ADR-0260 point 15).
    func recipients(_ roster: Roster) throws -> [KeyProtector.Recipient] {
        try roster.macs.map { KeyProtector.Recipient(try $0.agreementKey.agreementKey()) } + [
            try roster.recovery.recipient()
        ]
    }

    struct Sent {
        let digest: String
        let manifest: RoamingManifest
        let files: any RoamingCheckpointFiles
        // What step 3 or 4 found existing that the last manifest doesn't name, and where to read it again.
        let existing: [String: Source]
        let began: Duration
        // The marks its index names, none once its build's marks missed a chunk, and the checkpoints since the last
        // that read every chunk.
        let changes: UUID?
        let sinceFullRead: Int
    }

    // The engine's marks, where they hold every chunk changed since the index of the last checkpoint, whose IDs an
    // unmarked chunk then takes (point 18). Every `comparesMarksEvery`th such checkpoint reads every chunk anyway and
    // compares.
    struct Narrowing {
        let index: RoamingIndex
        let changes: DiskChanges
        let compares: Bool

        // Nil where the chunk is read.
        func kept(disk: String, chunk: Int) -> ChunkID? {
            guard !compares, let marks = changes.disk(disk)?.marks, !marks.contains(chunk),
                let chunks = index.disk(disk)?.chunks, chunks.indices.contains(chunk)
            else { return nil }
            return chunks[chunk]
        }

        // Read, unmarked, and other than the index has it.
        func missed(disk: String, chunk: Int, id: ChunkID) -> Bool {
            guard compares, let marks = changes.disk(disk)?.marks, !marks.contains(chunk),
                let chunks = index.disk(disk)?.chunks, chunks.indices.contains(chunk)
            else { return false }
            return chunks[chunk] != id
        }
    }

    enum Source {
        case chunk(disk: String, offset: UInt64, length: Int)
        case file(Data)
    }

    // Steps 1 to 4: the snapshot, the chunks the last manifest doesn't name, the small files and the manifest, each
    // created once. A disk is read whole and hashed, its holes and chunks of zeros taking the zero ID, unless the index
    // of the last checkpoint stands for it, or the engine's marks name the chunks changed since (point 18). After a
    // rollback was answered each object is headed first and created again where it is gone.
    private func send(
        _ bundle: RoamingBundle, epoch: (UInt64, MachineKey), sequence: UInt64, previous: String?,
        in context: inout MachineContext, progress: @escaping FileTransfers.Progress
    ) async throws -> Sent {
        let library = try library
        let verifying = context.record.verifiesObjects
        let last = verifying ? [] : try await lastChunks(bundle, epoch: epoch, previous: previous, in: context)
        await progress(JobProgress(fraction: 0, .takingCheckpoint(machine: context.name)))
        if let left = context.record.sending {
            await library.discardCheckpoint(left, of: bundle.id)
            context.record.sending = nil
        }
        let files = try await library.checkpoint(bundle.id, sequence: sequence)
        do {
            context.record.sending = files.snapshot
            try keep(context)
            let began = clock.now
            let roamingID = context.roamingID
            let total = files.disks.reduce(UInt64(0)) { $0 + $1.size }
            let unchanged = verifying ? nil : reusable(files, epoch: epoch.0, previous: previous, me: context.me)
            let narrowing =
                verifying || unchanged != nil
                ? nil
                : try await marks(bundle, files, epoch: epoch.0, previous: previous, in: context)
            var missed: [String: [Int]] = [:]
            let machineName = context.name
            func sending(_ done: UInt64) -> JobProgress {
                JobProgress(
                    fraction: Double(done) / Double(max(total, 1)),
                    .sending(machine: machineName, done, of: total))
            }
            var done: UInt64 = 0
            var sent = Set<ChunkID>()
            var existing: [String: Source] = [:]
            var disks: [RoamingManifest.Disk] = []
            for disk in files.disks {
                if let kept = unchanged?.disk(disk.name) {
                    disks.append(kept)
                    done += disk.size
                    await progress(sending(done))
                    continue
                }
                var chunks: [ChunkID] = []
                for (number, offset) in stride(from: UInt64(0), to: disk.size, by: chunkSize).enumerated() {
                    try Task.checkCancellation()
                    let length = Int(min(UInt64(chunkSize), disk.size - offset))
                    if let kept = narrowing?.kept(disk: disk.name, chunk: number) {
                        chunks.append(kept)
                        done += UInt64(length)
                        await progress(sending(done))
                        continue
                    }
                    let data = try await files.read(disk: disk.name, at: offset, length: length)
                    let id = data.map(epoch.1.chunkID) ?? .zero
                    if narrowing?.missed(disk: disk.name, chunk: number, id: id) == true {
                        missed[disk.name, default: []].append(number)
                    }
                    if let data, id != .zero, !last.contains(id), sent.insert(id).inserted {
                        let key = RoamingObjectKey.chunk(context.roamingID, id)
                        if try await !create(
                            key, verifying: verifying, in: &context,
                            { try epoch.1.sealChunk(data, id: id, roamingID: roamingID) })
                        {
                            existing[key] = .chunk(disk: disk.name, offset: offset, length: length)
                        }
                    }
                    chunks.append(id)
                    done += UInt64(length)
                    await progress(sending(done))
                }
                disks.append(RoamingManifest.Disk(name: disk.name, size: disk.size, chunks: chunks))
            }
            var named: [RoamingManifest.File] = []
            for (name, data) in files.files.sorted(by: { $0.key < $1.key }) {
                let sealed = try epoch.1.sealFile(data, named: name, roamingID: context.roamingID)
                let key = RoamingObjectKey.file(context.roamingID, sealed.digest)
                if try await !create(key, verifying: verifying, in: &context, { sealed.object }) {
                    existing[key] = .file(sealed.object)
                }
                named.append(RoamingManifest.File(name: name, digest: sealed.digest))
            }
            if let narrowing, narrowing.compares {
                if missed.isEmpty {
                    log(
                        RoamingMarksComparison(machine: context.name, sequence: sequence, changes: narrowing.changes.id)
                            .spoken)
                } else {
                    try noteMissed(missed, narrowing, sequence: sequence, in: &context)
                }
            }
            let manifest = RoamingManifest(
                roamingID: context.roamingID, epoch: epoch.0, sequence: sequence, previous: previous,
                chunkSize: chunkSize, disks: disks, files: named, oldestReader: RoamingManifest.oldestFormatReader,
                libtpmsProfile: files.libtpmsProfile, hardware: files.hardware, madeAt: Self.wholeSeconds(clock.date))
            let sealed = try manifest.sealed(by: context.signer, manifestKey: epoch.1.manifestKey)
            _ = try await put(RoamingObjectKey.manifest(context.roamingID, sealed.digest), sealed.object, in: &context)
            // The pointer write keeps the record without it before its request leaves: a pointer may name it from then.
            context.record.sending = nil
            let sinceFullRead =
                if let unchanged { unchanged.sinceFullRead } else if let narrowing, !narrowing.compares {
                    narrowing.index.sinceFullRead + 1
                } else { 0 }
            return Sent(
                digest: sealed.digest, manifest: manifest, files: files, existing: existing, began: began,
                changes: context.record.marksMissed == build ? nil : files.changes?.id, sinceFullRead: sinceFullRead)
        } catch {
            await files.discard()
            context.record.sending = nil
            try? keep(context)
            throw error
        }
    }

    // The index that stands for the snapshot's disks, where it is this Mac's of the last checkpoint, in this epoch and
    // chunk size, and lists the same disks: its chunks are those still in the store.
    private func reusable(_ files: any RoamingCheckpointFiles, epoch: UInt64, previous: String?, me: String)
        -> RoamingIndex?
    {
        guard let index = files.unchanged, index.manifest == previous, index.device == me, index.epoch == epoch,
            index.chunkSize == chunkSize,
            index.disks.map({ RoamingDiskSize(name: $0.name, size: $0.size) }) == files.disks
        else { return nil }
        return index
    }

    // The index of the last checkpoint, as `reusable` takes it, where the snapshot's marks hold every chunk changed since
    // it, and its build's marks missed none of this machine's. Of a beta or a build without a release, every one
    // compares.
    private func marks(
        _ bundle: RoamingBundle, _ files: any RoamingCheckpointFiles, epoch: UInt64, previous: String?,
        in context: MachineContext
    ) async throws -> Narrowing? {
        guard let changes = files.changes, context.record.marksMissed != build,
            let index = try await library.index(of: bundle.id), index.manifest == previous, index.device == context.me,
            index.epoch == epoch, index.chunkSize == chunkSize,
            index.disks.map({ RoamingDiskSize(name: $0.name, size: $0.size) }) == files.disks, changes.cover(index)
        else { return nil }
        return Narrowing(index: index, changes: changes, compares: index.sinceFullRead + 1 >= comparesMarksEvery)
    }

    // A miss is a bug of the engine's marks: the checkpoint sends what it read, and the machine's checkpoints read
    // every chunk until another build runs. The trail and the log name the chunks, never what they hold, and the
    // checkpoints since the last full read, which kept them unread.
    private func noteMissed(
        _ missed: [String: [Int]], _ narrowing: Narrowing, sequence: UInt64, in context: inout MachineContext
    ) throws {
        let (last, narrowed) = (narrowing.index.sequence, UInt64(clamping: narrowing.index.sinceFullRead))
        let miss = RoamingMarksMiss(
            store: context.store, roamingID: context.roamingID, machine: context.name, sequence: sequence,
            changes: narrowing.changes.id, build: build, chunks: missed,
            stale: narrowed == 0 || last == 0 ? nil : last - min(narrowed, last) + 1...last)
        log(
            "\(context.name)'s checkpoint \(sequence) found chunks changed that the engine's marks "
                + "\(narrowing.changes.id.uuidString) left out, so it sent what it read: \(miss.spoken). "
                + (miss.spokenStale.map { "Its \($0) kept them unread, with what they held before. " } ?? "")
                + "Its checkpoints read every chunk until another build runs.")
        audit?.note(.roamingMarksMissed(miss))
        context.record.marksMissed = build
        try keep(context)
    }

    // The chunks of the last checkpoint, from this Mac's index when it describes it, else from its manifest.
    private func lastChunks(
        _ bundle: RoamingBundle, epoch: (UInt64, MachineKey), previous: String?, in context: MachineContext
    ) async throws -> Set<ChunkID> {
        guard let previous else { return [] }
        if let index = try await library.index(of: bundle.id), index.manifest == previous, index.epoch == epoch.0,
            index.device == context.me
        {
            return Set(index.disks.flatMap(\.chunks))
        }
        guard let manifest = try? await manifest(previous, vouched: true, keys: [epoch.0: epoch.1], in: context),
            manifest.epoch == epoch.0
        else { return [] }
        return manifest.chunkIDs
    }

    // Created, or found existing; `verifying` heads it first so that an object that is there isn't sent again.
    private func create(
        _ key: String, verifying: Bool, in context: inout MachineContext, _ object: () throws -> Data
    ) async throws -> Bool {
        if verifying, try await context.session.store.head(key) != nil { return false }
        return try await put(key, try object(), in: &context)
    }

    // Step 6: when this checkpoint began within two minutes of this Mac's forced write, each object it found existing
    // is headed two minutes after that write, since the Mac that lost the machine may delete it until then, and
    // created again from the snapshot when it is gone.
    private func recheck(_ sent: Sent, key: MachineKey, in context: inout MachineContext) async throws {
        guard let forced = forcedWrite(context), sent.began < forced + Self.forcedWindow, !sent.existing.isEmpty
        else { return }
        try await clock.sleep(until: forced + Self.forcedWindow)
        for (objectKey, source) in sent.existing.sorted(by: { $0.key < $1.key }) {
            guard try await context.session.store.head(objectKey) == nil else { continue }
            switch source {
            case .file(let object):
                _ = try await put(objectKey, object, in: &context)
            case .chunk(let disk, let offset, let length):
                let data = try await sent.files.read(disk: disk, at: offset, length: length) ?? Data(count: length)
                _ = try await put(objectKey, try key.sealChunk(data, roamingID: context.roamingID).object, in: &context)
            }
        }
    }

    static let forcedWindow = Duration.seconds(120)

    // On this osmatesd's clock; one an earlier osmatesd wrote is counted back from the Mac's clock, a clock that went
    // back counting the whole window.
    private func forcedWrite(_ context: MachineContext) -> Duration? {
        if let forced = forcedWrites[context.roamingID] { return forced }
        guard let written = context.record.forcedWrite else { return nil }
        let since = max(clock.date.timeIntervalSince(written), 0)
        guard since < Self.forcedWindow / .seconds(1) else { return nil }
        return clock.now - .seconds(since)
    }

    private func finish(_ sent: Sent, sequence: UInt64, bundle: RoamingBundle, in context: inout MachineContext)
        async throws
    {
        await sent.files.close()
        try await library.setIndex(
            RoamingIndex(
                device: context.me, epoch: sent.manifest.epoch, sequence: sequence, manifest: sent.digest,
                chunkSize: sent.manifest.chunkSize, disks: sent.manifest.disks, changes: sent.changes,
                sinceFullRead: sent.sinceFullRead),
            of: bundle.id)
        context.record.manifestSequence = max(context.record.manifestSequence, sequence)
        context.record.verifiesObjects = false
        try keep(context)
    }

    // MARK: - Park

    // A last checkpoint, then the pointer names no Mac; the TPM's state and the local key protector go, and the disks
    // and the index stay as the seed (ADR-0260 point 10). A park that stopped goes on from what the store has.
    private func park(_ name: String, progress: @escaping FileTransfers.Progress) async throws -> RoamingMachineStatus {
        try await editions.require(.machineRoaming, .remove)
        let library = try library
        guard let roaming = try await library.machine(named: name).configuration.roaming else {
            throw ServiceError.roaming(.notRoaming(machine: name))
        }
        holding.insert(roaming.roamingID)
        defer { holding.remove(roaming.roamingID) }
        // Read once held: a start that passed its gate before runs from then on (ADR-0260 point 12).
        let bundle = try await library.machine(named: name)
        guard !bundle.isRunning, !bundle.isSuspended else {
            throw ServiceError.roaming(.shutDownToPark(machine: bundle.name))
        }
        var context = try await context(roaming.store, roamingID: roaming.roamingID, name: bundle.name)
        await endHistory(roaming.roamingID)
        let parkedHere = MachineRoaming(store: roaming.store, roamingID: roaming.roamingID, mac: nil)
        let read = try await readPointer(&context)
        let standing = context.standing(of: bundle)
        switch standing {
        case .here: try await settle(read, in: &context)
        case .enabling: throw ServiceError.roaming(.enableStopped(store: context.store, machine: context.name))
        case .parking:
            guard case .accepted = read else { try movedAway(read, in: context) }
            try await library.park(bundle.id, roaming: parkedHere)
            return try await status(of: context, bundle: try await library.machine(named: name))
        case .arriving, .parked, .fork: try refuse(standing, read, in: context)
        }
        try await checkpoint(bundle, in: &context, progress: progress)
        guard let kept = context.record.pointer else { throw ServiceError.roaming(.parked(machine: bundle.name)) }
        // A start, a growth or a revert counted since the first read would fail the park after its pointer.
        let now = try await library.machine(named: name)
        guard !now.isRunning, !now.isSuspended else {
            throw ServiceError.roaming(.shutDownToPark(machine: bundle.name))
        }
        let parked = RoamingPointer(
            roamingID: context.roamingID, sequence: kept.sequence + 1, mac: nil, manifest: kept.manifest,
            checkpointAt: kept.checkpointAt)
        if case .lost(let read) = try await writePointer(parked, ifMatch: kept.etag, kind: .park, in: &context) {
            try lost(read, in: context)
        }
        try await library.park(bundle.id, roaming: parkedHere)
        return try await status(of: context, bundle: try await library.machine(named: name))
    }

    // MARK: - Move here

    // ADR-0260 points 8 and 11. `force` replaces a pointer that names another Mac only while it names the Mac and the
    // sequence the person was shown.
    private func moveHere(
        _ machine: String, name: String?, volume: String?, force: RoamingPointer.Force?,
        progress: @escaping FileTransfers.Progress
    ) async throws -> RoamingMachineStatus {
        try await editions.require(.machineRoaming, .add)
        var (context, found) = try await find(machine)
        holding.insert(context.roamingID)
        defer { holding.remove(context.roamingID) }
        // Read once held, as a park does.
        var bundle: RoamingBundle?
        if found != nil {
            bundle = try await library.machine(roamingID: context.roamingID)
        }
        if let bundle, bundle.isRunning || bundle.isSuspended {
            throw ServiceError.roaming(.shutDownToMoveHere(machine: bundle.name))
        }
        await endHistory(context.roamingID)
        holdAwake(context.name)
        defer { releaseAwake() }
        let read = try await readPointer(&context)
        let standing = context.standing(of: bundle)
        switch read {
        case .missing:
            switch standing {
            case .enabling: throw ServiceError.roaming(.enableStopped(store: context.store, machine: context.name))
            case .here: throw ServiceError.roaming(.pointerGone(store: context.store, machine: context.name))
            case .parking, .parked, .fork:
                throw ServiceError.roaming(
                    .storeDamaged(store: context.store, reason: .noPointer(machine: context.name)))
            case .arriving:
                return try await goOn(over: nil, bundle: bundle, name: name, volume: volume, in: &context, progress)
            }
        case .rolledBack(_, _, let etag):
            switch standing {
            case .arriving:
                return try await goOn(over: etag, bundle: bundle, name: name, volume: volume, in: &context, progress)
            case .here, .enabling, .parking, .parked, .fork: try movedAway(read, in: context)
            }
        case .unverified(let etag, let reason):
            guard force != nil else {
                throw ServiceError.roaming(
                    .objectUnverified(store: context.store, key: context.pointerKey, reason: reason))
            }
            let newest = try await newestAccepted(in: context).digest
            let vetted = try await vet((newest, false), bundle: bundle, in: context)
            try await prefetchFirst(vetted.manifest, bundle: bundle, in: context, progress)
            try await parkFork(bundle, in: context)
            // This Mac may never have read the pointer that was there, and a Mac that did takes a lower one for a
            // rollback. The date in seconds, which the store checks in each request, is above any count of writes.
            let date = UInt64(max(clock.date.timeIntervalSince1970, 0))
            context.record.highest = max(context.record.highest, date)
            try await take(newest, vetted, forcedFrom: nil, kind: .forcedMove, etag: etag, in: &context)
            noteForced("the pointer didn't verify", in: &context)
            return try await arrive(
                (newest, false), vetted: vetted, bundle: bundle, name: name, volume: volume, in: &context, progress)
        case .accepted(let pointer, _, let etag):
            switch standing {
            case .here, .enabling:
                // The machine's disks are here already.
                guard let bundle else { throw ServiceError.roaming(.parked(machine: context.name)) }
                return try await endEnable(bundle, in: &context)
            case .arriving where context.record.pointer?.written == true:
                try await parkFork(bundle, in: context)
                return try await arrive(
                    (pointer.manifest, true), vetted: nil, bundle: bundle, name: name, volume: volume, in: &context,
                    progress)
            // One of this Mac's that its record doesn't know may be an older one put back.
            case .arriving, .parking, .parked, .fork: break
            }
            let mac = pointer.mac == context.me ? nil : pointer.mac
            if let mac, force?.mac != mac || force?.sequence != pointer.sequence {
                throw ServiceError.roaming(
                    .onAnotherMac(
                        store: context.store, machine: context.name, mac: mac, name: macName(mac, context),
                        since: pointer.checkpointAt, sequence: pointer.sequence))
            }
            guard let kept = context.record.pointer else { throw ServiceError.roaming(.parked(machine: context.name)) }
            let target = try await newest(above: kept, in: &context)
            let vetted = try await vet(target, bundle: bundle, in: context)
            try await prefetchFirst(vetted.manifest, bundle: bundle, in: context, progress)
            try await parkFork(bundle, in: context)
            let forcedFrom = mac.map { RoamingPointer.Force(mac: $0, sequence: pointer.sequence) }
            try await take(
                target.digest, vetted, forcedFrom: forcedFrom, kind: forcedFrom == nil ? .moveHere : .forcedMove,
                etag: etag, in: &context)
            if let forcedFrom {
                noteForced("taken from \(forcedFrom.mac) at \(forcedFrom.sequence)", in: &context)
            } else if let bundle, let index = try await library.index(of: bundle.id),
                index.manifest == target.digest, index.device == context.me
            {
                // Back on the Mac whose index names the checkpoint, the move takes its chunks from the bundle: the next
                // checkpoint heads every object, so that one a move elsewhere found missing is created again (point 8).
                context.record.verifiesObjects = true
            }
            return try await arrive(
                target, vetted: vetted, bundle: bundle, name: name, volume: volume, in: &context, progress)
        }
    }

    // A move here that stopped, whose pointer is gone or was put back: this Mac writes it again, above the highest
    // sequence it saw, over the one at `etag`.
    private func goOn(
        over etag: String?, bundle: RoamingBundle?, name: String?, volume: String?, in context: inout MachineContext,
        _ progress: @escaping FileTransfers.Progress
    ) async throws -> RoamingMachineStatus {
        guard let kept = context.record.pointer else { throw ServiceError.roaming(.parked(machine: context.name)) }
        try await checkLostPointer(in: &context)
        var target = (digest: kept.manifest, vouched: true)
        if !kept.written {
            target = try await newest(above: kept, in: &context)
        }
        let vetted = try await vet(target, bundle: bundle, in: context)
        try await parkFork(bundle, in: context)
        context.record.verifiesObjects = true
        try await take(target.digest, vetted, forcedFrom: nil, kind: .moveHere, etag: etag, in: &context)
        return try await arrive(
            target, vetted: vetted, bundle: bundle, name: name, volume: volume, in: &context, progress)
    }

    // What the store refuses stops the move before the pointer names this Mac. Short of room, or with a cache that
    // fails, the move reads the chunks from the store as it writes them.
    private func prefetchFirst(
        _ manifest: RoamingManifest, bundle: RoamingBundle?, in context: MachineContext,
        _ progress: @escaping FileTransfers.Progress
    ) async throws {
        do {
            try await prefetch(manifest, bundle: bundle, in: context, progress)
        } catch ServiceError.insufficientSpace {
            log("\(context.roamingID) moves without a prefetch: its volume is short of room")
        } catch let error as ServiceError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log("\(context.roamingID) moves without a prefetch: \(error)")
        }
    }

    // A fork's bundle names this Mac: parked before the pointer names this Mac, nothing starts or checkpoints its old
    // disks until the move ends (ADR-0260 point 8 step 4).
    private func parkFork(_ bundle: RoamingBundle?, in context: MachineContext) async throws {
        guard let bundle, let roaming = bundle.configuration.roaming, roaming.mac == context.me else { return }
        try await library.setRoaming(
            MachineRoaming(store: roaming.store, roamingID: roaming.roamingID, mac: nil), of: bundle.id)
    }

    struct Vetted {
        let manifest: RoamingManifest
        let keyData: Data
        let key: MachineKey
        let configuration: MachineConfiguration
    }

    // A checkpoint this Mac can't take, read before the pointer names this Mac and again before its state arrives.
    private func vet(_ target: (digest: String, vouched: Bool), bundle: RoamingBundle?, in context: MachineContext)
        async throws -> Vetted
    {
        let manifest = try await manifest(target.digest, vouched: target.vouched, in: context)
        guard manifest.sequence >= context.record.manifestSequence else {
            throw ServiceError.roaming(
                .rollbackRefused(
                    store: context.store, machine: context.name, held: context.record.manifestSequence,
                    found: manifest.sequence))
        }
        if manifest.oldestReader.compare(version, options: .numeric) == .orderedDescending
            || manifest.libtpmsProfile.map({ !libtpmsProfiles.contains($0) }) == true
        {
            throw ServiceError.roaming(
                .manifestTooNew(store: context.store, machine: context.name, oldestReader: manifest.oldestReader))
        }
        let keyData = try await storeKeyData(context, epoch: manifest.epoch)
        guard let key = MachineKey(keyData) else { throw ServiceError.tpmKeyUnavailable(machine: context.name) }
        guard let settingsFile = manifest.file(RoamingFileName.configuration) else {
            throw ServiceError.roaming(
                .storeDamaged(store: context.store, reason: .checkpointWithoutSettings))
        }
        let configuration = try await settings(settingsFile, key: key, in: context)
        guard configuration.id == bundle?.id ?? configuration.id else {
            throw ServiceError.roaming(
                .objectUnverified(
                    store: context.store, key: RoamingObjectKey.file(context.roamingID, settingsFile.digest),
                    reason: "its settings are another machine's"))
        }
        return Vetted(manifest: manifest, keyData: keyData, key: key, configuration: configuration)
    }

    private func noteForced(_ reason: String, in context: inout MachineContext) {
        let roster = (try? context.session.chain().newest.number) ?? 0
        _ = try? noteNow(
            RoamingSecurityEvent(
                store: context.store, kind: .forcedMove, roster: roster, reason: reason, roamingID: context.roamingID,
                sequence: context.record.pointer?.sequence),
            in: &context.session)
    }

    // Step 2: the pointer names this Mac, and the machine is `arriving` here until its state did. It goes above its
    // manifest too, which a removed Mac may have signed above its own pointer.
    private func take(
        _ manifest: String, _ vetted: Vetted, forcedFrom: RoamingPointer.Force?, kind: RoamingPointerWrite.Kind,
        etag: String?, in context: inout MachineContext
    ) async throws {
        context.record.highest = max(context.record.highest, vetted.manifest.sequence)
        let taken = RoamingPointer(
            roamingID: context.roamingID, sequence: context.record.highest + 1, mac: context.me, manifest: manifest,
            checkpointAt: Self.wholeSeconds(clock.date), forcedFrom: forcedFrom)
        guard case .lost(let read) = try await writePointer(taken, ifMatch: etag, kind: kind, in: &context) else {
            return
        }
        if case .accepted(let pointer, _, _) = read, let mac = pointer.mac, mac != context.me {
            throw ServiceError.roaming(
                .onAnotherMac(
                    store: context.store, machine: context.name, mac: mac, name: macName(mac, context),
                    since: pointer.checkpointAt, sequence: pointer.sequence))
        }
        try movedAway(read, in: context)
    }

    // Before a move, `manifests/` holds none this Mac accepts above the pointer's sequence, but for the pointer's own
    // and for the checkpoint of the Mac the pointer names whose pointer write didn't land, one above it, which the move
    // takes instead.
    private func newest(above pointer: RoamingMachineState.Pointer, in context: inout MachineContext) async throws
        -> (digest: String, vouched: Bool)
    {
        var newest = (digest: pointer.manifest, vouched: true)
        for found in try await manifests(in: context)
        where found.manifest.sequence > pointer.sequence && found.digest != pointer.manifest {
            if found.manifest.sequence == pointer.sequence + 1, let mac = pointer.mac, found.signer == mac {
                newest = (found.digest, false)
                continue
            }
            try noteNow(
                RoamingSecurityEvent(
                    store: context.store, kind: .pointerRollback, roster: try context.session.chain().newest.number,
                    reason: "manifest \(found.manifest.sequence) above pointer \(pointer.sequence)",
                    roamingID: context.roamingID, sequence: pointer.sequence),
                once: "manifest \(context.roamingID) \(found.digest)", in: &context.session)
            throw ServiceError.roaming(
                .rollbackRefused(
                    store: context.store, machine: context.name, held: found.manifest.sequence,
                    found: pointer.sequence))
        }
        return newest
    }

    private func newestAccepted(in context: MachineContext) async throws -> (
        digest: String, manifest: RoamingManifest
    ) {
        guard let newest = try await manifests(in: context).max(by: { $0.manifest.sequence < $1.manifest.sequence })
        else { throw ServiceError.roaming(.storeDamaged(store: context.store, reason: .noCheckpoint)) }
        return (newest.digest, newest.manifest)
    }

    // Steps 3 to 8, after the pointer names this Mac. A refusal or a cancel parks the pointer again; a store that
    // can't be reached leaves the move to go on when it is asked again.
    private func arrive(
        _ target: (digest: String, vouched: Bool), vetted: Vetted?, bundle: RoamingBundle?, name: String?,
        volume: String?, in context: inout MachineContext, _ progress: @escaping FileTransfers.Progress
    ) async throws -> RoamingMachineStatus {
        do {
            return try await receive(
                target, vetted: vetted, bundle: bundle, name: name, volume: volume, in: &context, progress)
        } catch {
            guard Self.refuses(error) else { throw error }
            let undo = context
            await Task { await self.parkAgain(undo) }.value
            throw error
        }
    }

    // A store out of reach leaves the move to go on; anything else, a full volume or a local write among them, ends it.
    private static func refuses(_ error: any Error) -> Bool {
        switch error {
        case ServiceError.roaming(.storeUnavailable), ServiceError.roaming(.writeUnresolved): false
        default: true
        }
    }

    // Unstructured, so that a cancelled move still parks its pointer.
    private func parkAgain(_ context: MachineContext) async {
        var context = context
        guard let kept = context.record.pointer, kept.mac == context.me, kept.written else { return }
        let parked = RoamingPointer(
            roamingID: context.roamingID, sequence: kept.sequence + 1, mac: nil, manifest: kept.manifest,
            checkpointAt: kept.checkpointAt)
        _ = try? await writePointer(parked, ifMatch: kept.etag, kind: .park, in: &context)
    }

    private func receive(
        _ target: (digest: String, vouched: Bool), vetted given: Vetted?, bundle: RoamingBundle?, name: String?,
        volume: String?, in context: inout MachineContext, _ progress: @escaping FileTransfers.Progress
    ) async throws -> RoamingMachineStatus {
        let library = try library
        let vetted: Vetted
        if let given {
            vetted = given
        } else {
            vetted = try await vet(target, bundle: bundle, in: context)
        }
        let (manifest, keyData, key, configuration) = (
            vetted.manifest, vetted.keyData, vetted.key, vetted.configuration
        )
        await progress(JobProgress(fraction: 0, .receiving(machine: context.name)))
        let reception = try await library.receive(
            RoamingArrival(
                manifest: manifest, configuration: configuration, name: name, volume: volume,
                roaming: MachineRoaming(store: context.store, roamingID: context.roamingID, mac: nil)),
            into: bundle?.id)
        let index = reception.seedIndex
        let trusted =
            index?.device == context.me && index?.epoch == manifest.epoch && index?.chunkSize == manifest.chunkSize
        do {
            let total = manifest.disks.reduce(UInt64(0)) { $0 + $1.size }
            var done: UInt64 = 0
            for disk in manifest.disks {
                let known = trusted ? index?.disk(disk.name) : nil
                for (position, id) in disk.chunks.enumerated() {
                    try Task.checkCancellation()
                    let offset = UInt64(position) * UInt64(manifest.chunkSize)
                    let length = Int(min(UInt64(manifest.chunkSize), disk.size - offset))
                    done += UInt64(length)
                    let place = (disk: disk.name, offset: offset, length: length)
                    if try await !has(id, at: position, known: known, in: reception, place, key) {
                        try await write(id, to: reception, place, key, manifest, context)
                    }
                    await progress(
                        JobProgress(
                            fraction: Double(done) / Double(max(total, 1)),
                            .received(machine: context.name, done, of: total)))
                }
            }
            for file in manifest.files {
                try await reception.setFile(file.name, try await openFile(file, key: key, in: context))
            }
            try await reception.commit(sequence: manifest.sequence, saveBefore: bundle != nil && index == nil)
        } catch {
            await reception.discard()
            throw error
        }
        let machine = reception.machine
        do {
            var epochs = try await storeKeys(context).reduce(into: [UInt64: Data]()) { $0[$1.epoch] = $1.key }
            epochs[manifest.epoch] = keyData
            guard let keys = MachineKeys(epochs) else { throw ServiceError.tpmKeyUnavailable(machine: context.name) }
            try await library.sealKeys(keys, of: machine, to: try recipients(context.session.chain().newest))
            try await library.setIndex(
                RoamingIndex(
                    device: context.me, epoch: manifest.epoch, sequence: manifest.sequence, manifest: target.digest,
                    chunkSize: manifest.chunkSize, disks: manifest.disks),
                of: machine)
            try await library.setRoaming(
                MachineRoaming(store: context.store, roamingID: context.roamingID, mac: context.me), of: machine)
        } catch {
            // The state that arrived is the machine's newest: a park of the pointer follows, so it goes from here too.
            if Self.refuses(error) {
                try? await library.park(
                    machine, roaming: MachineRoaming(store: context.store, roamingID: context.roamingID, mac: nil))
            }
            throw error
        }
        try? chunkCache?.discardAll(of: context.roamingID)
        context.record.pointer?.arriving = false
        context.record.manifestSequence = max(context.record.manifestSequence, manifest.sequence)
        try keep(context)
        guard let arrived = await library.machine(roamingID: context.roamingID) else {
            throw ServiceError.invalidInput("\(context.name) didn't join this Mac's library.")
        }
        return try await status(of: context, bundle: arrived)
    }

    typealias Place = (disk: String, offset: UInt64, length: Int)

    // Whether the staged disk holds the chunk already: by this Mac's index when it describes the seed, else by hashing
    // the seed (point 18).
    private func has(
        _ id: ChunkID, at position: Int, known: RoamingManifest.Disk?, in reception: any RoamingReception,
        _ place: Place, _ key: MachineKey
    ) async throws -> Bool {
        if let known {
            return position < known.chunks.count && known.chunks[position] == id
        }
        let seed = try await reception.seed(disk: place.disk, at: place.offset, length: place.length)
        return (seed.map(key.chunkID) ?? .zero) == id
    }

    private func write(
        _ id: ChunkID, to reception: any RoamingReception, _ place: Place, _ key: MachineKey,
        _ manifest: RoamingManifest, _ context: MachineContext
    ) async throws {
        guard id != .zero else {
            try await reception.zero(disk: place.disk, at: place.offset, length: place.length)
            return
        }
        let objectKey = RoamingObjectKey.chunk(context.roamingID, id)
        let limit = manifest.chunkSize + 64
        // A prefetched object that doesn't open is read again from the store.
        if let prefetched = try? chunkCache?.chunk(id, of: context.roamingID, limit: limit),
            let data = try? key.openChunk(
                prefetched, id: id, roamingID: context.roamingID, largest: manifest.chunkSize),
            data.count == place.length
        {
            try await reception.write(data, disk: place.disk, at: place.offset)
            return
        }
        let object = try await object(objectKey, limit: limit, in: context)
        let data = try opened(context, objectKey) { () throws(SealedObject.Problem) in
            try key.openChunk(object, id: id, roamingID: context.roamingID, largest: manifest.chunkSize)
        }
        guard data.count == place.length else {
            throw ServiceError.roaming(
                .objectUnverified(store: context.store, key: objectKey, reason: "it isn't the chunk's size"))
        }
        try await reception.write(data, disk: place.disk, at: place.offset)
    }

    private func settings(_ file: RoamingManifest.File, key: MachineKey, in context: MachineContext) async throws
        -> MachineConfiguration
    {
        let data = try await openFile(file, key: key, in: context)
        let configuration: MachineConfiguration
        do {
            configuration = try MachineConfiguration.decode(data)
        } catch {
            throw ServiceError.roaming(
                .objectUnverified(
                    store: context.store, key: RoamingObjectKey.file(context.roamingID, file.digest),
                    reason: "its settings don't read"))
        }
        // As a pulled template's are (ADR-0186).
        do {
            try configuration.validate()
        } catch {
            throw ServiceError.roaming(
                .objectUnverified(
                    store: context.store, key: RoamingObjectKey.file(context.roamingID, file.digest),
                    reason: "its settings aren't valid"))
        }
        return configuration
    }

    func openFile(_ file: RoamingManifest.File, key: MachineKey, in context: MachineContext) async throws -> Data {
        let objectKey = RoamingObjectKey.file(context.roamingID, file.digest)
        let object = try await object(objectKey, limit: RoamingFileName.largest + 64, in: context)
        return try opened(context, objectKey) { () throws(SealedObject.Problem) in
            try key.openFile(
                object, digest: file.digest, named: file.name, roamingID: context.roamingID,
                largest: RoamingFileName.largest)
        }
    }

    private func opened<T>(_ context: MachineContext, _ key: String, _ body: () throws(SealedObject.Problem) -> T)
        throws -> T
    {
        do {
            return try body()
        } catch {
            throw ServiceError.roaming(
                .objectUnverified(store: context.store, key: key, reason: "it doesn't open as this machine's"))
        }
    }

    // A machine by the name this Mac's library gives a roaming machine, by its roamingID in one of this Mac's stores,
    // or by the name its newest checkpoint gives it.
    func find(_ machine: String) async throws -> (MachineContext, RoamingBundle?) {
        let library = try library
        if let bundle = try? await library.machine(named: machine), let roaming = bundle.configuration.roaming {
            return (try await context(roaming.store, roamingID: roaming.roamingID, name: bundle.name), bundle)
        }
        for state in try stores() where state.store != nil {
            if RoamingIDs.isID(machine) {
                let bundle = await library.machine(roamingID: machine)
                let context = try await context(state.name, roamingID: machine, name: bundle?.name ?? machine)
                // A move here that stopped goes on without a bundle, or once its pointer is gone.
                switch context.standing(of: bundle) {
                case .here, .enabling, .parking, .arriving, .fork: return (context, bundle)
                case .parked:
                    if bundle?.configuration.roaming?.store == state.name { return (context, bundle) }
                    if try await context.session.store.head(context.pointerKey) != nil { return (context, bundle) }
                }
                continue
            }
            for listed in try await listed(in: state.name) where listed.storedName == machine {
                let bundle = await library.machine(roamingID: listed.roamingID)
                return (try await context(state.name, roamingID: listed.roamingID, name: machine), bundle)
            }
        }
        throw ServiceError.roaming(.notInAnyStore(machine: machine))
    }

    // MARK: - Status

    private func status(_ machine: String?) async throws -> [RoamingMachineStatus] {
        var all: [RoamingMachineStatus] = []
        let me = try keys()
        for state in try stores() where state.store != nil {
            do {
                all += try await listed(in: state.name)
            } catch let error as ServiceError {
                for record in state.machines {
                    let bundle = await bundles?.machine(roamingID: record.roamingID)
                    all.append(
                        RoamingMachineStatus(
                            store: state.name, roamingID: record.roamingID, machine: bundle?.name,
                            place: Self.place(bundle?.configuration.roaming, record: record, me: me),
                            mac: record.pointer?.mac, sequence: record.pointer?.sequence,
                            checkpointAt: record.pointer?.checkpointAt, problem: unread(error, record.roamingID)))
                }
            }
        }
        // Each read replaces the last one's: a machine it no longer lists has no problem left.
        readProblems = [:]
        for status in all where status.problem != nil || status.place == .missing {
            readProblems[status.roamingID] = status
        }
        guard let machine else { return all }
        let named = all.filter { $0.machine == machine || $0.roamingID == machine }
        guard !named.isEmpty else { throw ServiceError.roaming(.notInAnyStore(machine: machine)) }
        return named
    }

    // Each machine with a pointer in the store, each of this Mac's that roams through it and has none there, and each
    // whose move here stopped, read without settling anything. One the library doesn't have takes the name and system
    // its newest checkpoint gives it.
    private func listed(in store: String) async throws -> [RoamingMachineStatus] {
        var session = try await open(store)
        _ = try await refresh(&session, forChange: false)
        let here = await bundles?.machines(roamingThrough: store) ?? []
        let known = here.compactMap(\.configuration.roaming?.roamingID) + session.state.machines.map(\.roamingID)
        var found: [RoamingMachineStatus] = []
        for roamingID in Set(try await machineIDs(in: session)).union(known).sorted() {
            let bundle = await bundles?.machine(roamingID: roamingID)
            let context = MachineContext(
                session: session, record: session.state.machine(roamingID) ?? RoamingMachineState(roamingID: roamingID),
                name: bundle?.name ?? roamingID)
            let isGone: Bool
            do {
                isGone = try await session.store.head(RoamingObjectKey.pointer(roamingID)) == nil
            } catch is ServiceError {
                // Its read gives the reason, and the others are still listed.
                isGone = false
            }
            if isGone {
                guard bundle?.configuration.roaming?.store == store || context.standing(of: bundle) == .arriving
                else { continue }
            }
            found.append(try await status(of: context, bundle: bundle, reading: true))
        }
        return found
    }

    private func storedMachine(_ digest: String, in context: MachineContext) async throws -> MachineConfiguration? {
        let manifest = try await manifest(digest, vouched: true, in: context)
        guard let file = manifest.file(RoamingFileName.configuration) else { return nil }
        return try await settings(file, key: try await storeKey(context, epoch: manifest.epoch), in: context)
    }

    // One the library doesn't have takes the name and system that its newest checkpoint gives it.
    func status(of context: MachineContext, bundle: RoamingBundle?, reading: Bool = false) async throws
        -> RoamingMachineStatus
    {
        var context = context
        var problem: Explanation?
        var unverified: RoamingMachineStatus.Checkpoint?
        var isMissing = false
        var newest: String?
        if reading {
            do {
                switch try await readPointer(&context, settling: false) {
                case .missing:
                    // A move here that stopped goes on by its kept pointer.
                    newest = context.record.pointer?.manifest
                    switch context.standing(of: bundle) {
                    case .here:
                        problem =
                            ServiceError.roaming(.pointerGone(store: context.store, machine: context.name)).explanation
                    // Enabling it again, or its move here, makes the pointer again.
                    case .enabling, .arriving: break
                    case .parking, .parked, .fork: isMissing = true
                    }
                case .unverified(_, let reason):
                    problem = unverifiedPointer(reason, context.standing(of: bundle), in: context)
                    do {
                        let accepted = try await newestAccepted(in: context)
                        newest = accepted.digest
                        unverified = .init(sequence: accepted.manifest.sequence, madeAt: accepted.manifest.madeAt)
                    } catch let error as ServiceError {
                        switch context.standing(of: bundle) {
                        // Enabling it again needs no checkpoint of the store.
                        case .here, .enabling: break
                        case .parking, .arriving, .parked, .fork: problem = error.explanation
                        }
                    }
                // Its move here goes on over it.
                case .rolledBack where context.standing(of: bundle) == .arriving:
                    newest = context.record.pointer?.manifest
                case .rolledBack(let pointer, _, _):
                    problem =
                        ServiceError.roaming(
                            .rollbackRefused(
                                store: context.store, machine: context.name,
                                held: context.record.pointer?.sequence ?? 0,
                                found: pointer.sequence)
                        ).explanation
                case .accepted(let pointer, _, _): newest = pointer.manifest
                }
            } catch let error as ServiceError {
                problem = unread(error, context.roamingID)
            }
        }
        let standing = context.standing(of: bundle)
        // A copy whose pointer is gone names no Mac or checkpoint.
        let kept = isMissing ? nil : context.record.pointer
        var place = isMissing ? .missing : RoamingMachineStatus.Place(standing, pointer: kept)
        if place == .missing, problem != nil, !isMissing {
            // There is one, which this Mac never read: another Mac may have the machine.
            place = .anotherMac
        }
        var stored: MachineConfiguration?
        if bundle == nil, let newest {
            stored = try? await storedMachine(newest, in: context)
        }
        return RoamingMachineStatus(
            store: context.store, roamingID: context.roamingID, machine: bundle?.name, storedName: stored?.name,
            system: stored?.operatingSystem, place: place, mac: kept?.mac,
            macName: kept?.mac.map { macName($0, context) }, sequence: kept?.sequence,
            checkpointAt: kept?.checkpointAt, prefetched: prefetched(context.roamingID),
            problem: problem ?? stopped(standing, context.record, store: context.store, name: context.name),
            unverified: unverified)
    }

    // An error that leaves the pointer unread: the step the last read found stands (ADR-0260 point 26).
    private func unread(_ error: ServiceError, _ roamingID: String) -> Explanation {
        readProblems[roamingID]?.withNextStep(error.explanation) ?? error.explanation
    }

    // A pointer that doesn't verify, as a request says it, with the step its standing takes: on the machine's Mac
    // enabling roaming again makes the pointer again; elsewhere a forced move takes the newest checkpoint that verifies
    // (ADR-0260 point 6).
    private func unverifiedPointer(_ reason: String, _ standing: RoamingStanding, in context: MachineContext)
        -> Explanation
    {
        let problem = RoamingProblem.objectUnverified(store: context.store, key: context.pointerKey, reason: reason)
        var explanation = ServiceError.roaming(problem).explanation
        switch standing {
        case .here, .enabling: explanation.actions = [.roam(machine: context.name, store: context.store)]
        case .parking, .arriving, .parked, .fork: explanation.actions = [.moveHere(machine: context.name, force: true)]
        }
        return explanation
    }

    // What a request that stopped left, with no read. One still under way has its answer to come.
    func stopped(_ standing: RoamingStanding, _ record: RoamingMachineState, store: String, name: String)
        -> Explanation?
    {
        guard machineRequests[name] == nil, machineRequests[record.roamingID] == nil else { return nil }
        if standing == .enabling {
            return ServiceError.roaming(.enableStopped(store: store, machine: name)).explanation
        }
        guard !record.unresolved.isEmpty else { return nil }
        return ServiceError.roaming(.writeUnresolved(store: store, machine: name)).explanation
    }

    static func place(_ roaming: MachineRoaming?, record: RoamingMachineState, me keys: DeviceKeys)
        -> RoamingMachineStatus.Place
    {
        RoamingMachineStatus.Place(
            RoamingStanding(roaming, record: record, me: keys.deviceID.hexText), pointer: record.pointer)
    }

    // MARK: - Disable

    // Where the machine's disks are: its pointer and objects leave the store, and it stays here as a machine that
    // doesn't roam. The objects go only after a read of the pointer names this Mac's own write, or for an enable that
    // never wrote one, whose objects are this Mac's alone.
    private func disable(_ name: String) async throws -> RoamingMachineStatus {
        try await editions.require(.machineRoaming, .remove)
        let library = try library
        let bundle = try await library.machine(named: name)
        guard let roaming = bundle.configuration.roaming else {
            throw ServiceError.roaming(.notRoaming(machine: name))
        }
        holding.insert(roaming.roamingID)
        defer { holding.remove(roaming.roamingID) }
        var context = try await context(roaming.store, roamingID: roaming.roamingID, name: bundle.name)
        await endHistory(roaming.roamingID)
        let read = try await readPointer(&context)
        let standing = context.standing(of: bundle)
        switch standing {
        case .here, .enabling:
            switch read {
            case .missing:
                try await checkLostPointer(in: &context)
                if context.record.pointer != nil {
                    throw ServiceError.roaming(.pointerGone(store: context.store, machine: context.name))
                }
            case .accepted(let pointer, _, _):
                try await context.session.store.delete(context.pointerKey)
                audit?.note(
                    .roamingPointer(
                        RoamingPointerWrite(
                            store: context.store, roamingID: context.roamingID, machine: context.name, kind: .disable,
                            sequence: pointer.sequence, manifest: pointer.manifest)))
            case .unverified, .rolledBack: try movedAway(read, in: context)
            }
        case .parking, .arriving, .parked, .fork: try refuse(standing, read, in: context)
        }
        if let left = context.record.sending {
            await library.discardCheckpoint(left, of: bundle.id)
        }
        for object in try await list(RoamingObjectKey.machine(context.roamingID), in: context.session) {
            try await context.session.store.delete(object.key)
        }
        try await sealHere(bundle, standing)
        try await library.setIndex(nil, of: bundle.id)
        try await library.setRoaming(nil, of: bundle.id)
        try forget(context.roamingID, in: context.store)
        try? chunkCache?.discardAll(of: context.roamingID)
        return RoamingMachineStatus(
            store: context.store, roamingID: context.roamingID, machine: bundle.name, place: .missing)
    }

    // Without the store, for one this Mac can't reach or whose access key stopped working: where its disks are the
    // machine's by what this Mac kept, it stays here as a machine that doesn't roam. The store keeps its checkpoints
    // and pointer, which another Mac of the store can still move.
    private func disableHere(_ name: String) async throws -> RoamingMachineStatus {
        try await editions.require(.machineRoaming, .remove)
        let library = try library
        let bundle = try await library.machine(named: name)
        guard let roaming = bundle.configuration.roaming else {
            throw ServiceError.roaming(.notRoaming(machine: name))
        }
        holding.insert(roaming.roamingID)
        defer { holding.remove(roaming.roamingID) }
        let me = try keys().deviceID.hexText
        let record = try stores().first { $0.name == roaming.store }?.machine(roaming.roamingID)
        let standing = RoamingStanding(roaming, record: record, me: me)
        switch standing {
        case .here, .enabling: break
        case .parking, .arriving, .parked, .fork: throw ServiceError.roaming(.parked(machine: bundle.name))
        }
        await endHistory(roaming.roamingID)
        if let left = record?.sending {
            await library.discardCheckpoint(left, of: bundle.id)
        }
        try await sealHere(bundle, standing)
        try await library.setIndex(nil, of: bundle.id)
        try await library.setRoaming(nil, of: bundle.id)
        try forget(roaming.roamingID, in: roaming.store)
        try? chunkCache?.discardAll(of: roaming.roamingID)
        log("\(roaming.roamingID) no longer roams through \(roaming.store) on this Mac; the store keeps its objects")
        return RoamingMachineStatus(
            store: roaming.store, roamingID: roaming.roamingID, machine: bundle.name, place: .missing)
    }

    // Its keys sealed to this Mac alone again. A key protector this Mac can't open, under an enable that stopped, was
    // never sealed for the store by it: it stays for Use Recovery Key… or a new TPM (ADR-0260 point 16).
    private func sealHere(_ bundle: RoamingBundle, _ standing: RoamingStanding) async throws {
        let library = try library
        let keys: MachineKeys
        do {
            keys = try await library.machineKeys(of: bundle.id)
        } catch ServiceError.tpmKeyUnavailable where standing == .enabling {
            return
        }
        try await library.sealKeys(keys, of: bundle.id, to: [])
    }

    // MARK: - Words

    static func bytes(_ count: UInt64) -> String {
        Wording.english.fileSize(count, style: .binary)
    }

    static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}
