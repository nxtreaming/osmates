import Foundation
import OSMatesDomain

// This Network (ADR-0151).
extension RemoteSessions: RemoteDeviceService, RemoteDeviceHelperService {
    // What came of an ask of the device key, and the Macs a new key dropped.
    struct KeyDone {
        let outcome: DeviceKeyOutcome
        let dropped: [DeviceReference]
    }

    struct PendingDial {
        let dial: RemoteDial
        let mac: RemoteMac?
        let reply: CheckedContinuation<(RemoteDialOutcome, FileHandle?), Never>
        let timeout: Task<Void, Never>
    }

    func deviceBook() throws -> RemoteDeviceBook {
        if let devices { return devices }
        do {
            let loaded = try store.loadDevices()
            devices = loaded
            return loaded
        } catch {
            throw ServiceError.storageFailed("Remote's paired Macs cannot be read: \(error)")
        }
    }

    func changeDevices(_ body: (inout RemoteDeviceBook) throws -> Void) throws {
        var changed = try deviceBook()
        try body(&changed)
        do {
            try store.saveDevices(changed)
        } catch {
            throw ServiceError.storageFailed("Remote's paired Macs cannot be saved: \(error)")
        }
        devices = changed
    }

    // MARK: - The person's

    public func remoteDevices() async throws -> RemoteDevices {
        try deviceBook().listing
    }

    public func unpairDevice(_ name: String) async throws -> DeviceReference {
        let book = try deviceBook()
        let match: DeviceMatch
        do {
            match = try book.find(name)
        } catch {
            throw ServiceError.invalidInput(error.description)
        }
        switch match {
        case .paired(let mac):
            try changeDevices { $0.paired.removeAll { $0.id == mac.id } }
            changed()
            await endSessions(of: mac.id)
            return mac.reference
        case .reached(let mac):
            try changeDevices { $0.reached.removeAll { $0.id == mac.id } }
            return DeviceReference(id: mac.id, name: mac.name, fingerprint: mac.fingerprint)
        // Its subscriptions go with it, and the helper ends its pages' sessions once its state leaves it out.
        case .passkey(let passkey):
            try changeDevices { $0.passkeys.removeAll { $0.id == passkey.id } }
            changed()
            return passkey.reference
        }
    }

    public func openPairingWindow() async throws -> PairingStatus {
        guard try currentSettings().network else {
            throw ServiceError.remoteUnavailable("This Network is off: turn it on before you pair a Mac")
        }
        if pairing?.isOpen(at: now()) != true {
            pairing = PairingWindow(opened: now())
            lastPaired = nil
            followPairingWindow()
            changed()
            pairingChanged()
            if !helperRunning {
                await launcher.wake()
            }
        }
        return pairingStatusNow()
    }

    public func pairingStatus(after sequence: UInt64?, waiting wait: Duration) async throws -> PairingStatus {
        let deadline = ContinuousClock.now + wait
        while let after = sequence, pairingSequence == after, ContinuousClock.now < deadline {
            try await Task.sleep(for: timing.poll)
        }
        return pairingStatusNow()
    }

    public func typePairingCode(_ code: String) async throws -> PairingTyped {
        guard var window = pairing else { return .ended(.closed) }
        let typed = window.type(code, at: now())
        pairing = window
        defer { pairingChanged() }
        switch typed {
        case .paired(let ask):
            let mac = try pair(ask)
            lastPaired = mac
            pairingAsker?.reply.resume(returning: .paired(mac))
            pairingAsker = nil
            settlePairing()
            changed()
            return .paired(mac)
        case .wrong(let left):
            return .wrong(triesLeft: left)
        case .ended(let end):
            settlePairing()
            changed()
            return .ended(end)
        }
    }

    public func closePairingWindow() async throws {
        pairing?.close()
        settlePairing()
        changed()
        pairingChanged()
    }

    // The Mac keeps its id when it pairs again, with the name it gives now.
    private func pair(_ ask: PairingAsk) throws -> PairedMac {
        var paired = PairedMac(name: ask.name, fingerprint: ask.fingerprint, pairedAt: now())
        try changeDevices { book in
            if let index = book.paired.firstIndex(where: { $0.fingerprint == ask.fingerprint }) {
                paired.id = book.paired[index].id
                book.paired[index] = paired
            } else {
                book.paired.append(paired)
            }
        }
        return paired
    }

    func pairingStatusNow() -> PairingStatus {
        guard let window = pairing else {
            return PairingStatus(open: false, paired: lastPaired, sequence: pairingSequence)
        }
        let open = window.isOpen(at: now()) && (try? currentSettings())?.network == true
        return PairingStatus(
            open: open, expires: window.expires, triesLeft: window.triesLeft, askingName: window.asking?.name,
            askingFingerprint: window.asking?.fingerprint, paired: window.ended == .paired ? lastPaired : nil,
            ended: window.ended ?? (open ? nil : .expired), sequence: pairingSequence)
    }

    func pairingChanged() {
        pairingSequence += 1
    }

    // A window that ended answers the Mac that waits on it.
    func settlePairing() {
        guard let window = pairing, !window.isOpen(at: now()) else { return }
        pairingEnding?.cancel()
        pairingEnding = nil
        if let asker = pairingAsker {
            pairingAsker = nil
            asker.reply.resume(returning: .refused(window.ended ?? .expired))
        }
    }

    private func followPairingWindow() {
        pairingEnding?.cancel()
        let wait = max(0, pairing?.expires.timeIntervalSince(now()) ?? 0)
        pairingEnding = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await self?.pairingWindowExpired()
        }
    }

    private func pairingWindowExpired() {
        pairing?.expire(at: now())
        settlePairing()
        changed()
        pairingChanged()
    }

    // MARK: - The device key

    // Reads the key once with the keychain's dialog; answers after it, or once `keyRequest` passes.
    public func allowDeviceKey() async throws -> RemoteStatus {
        _ = await askKey(.allow)
        return try await remoteStatus()
    }

    public func renewDeviceKey() async throws -> DeviceKeyRenewal {
        switch await askKey(.renew) {
        case let done? where done.outcome.isReady:
            return DeviceKeyRenewal(status: try await remoteStatus(), dropped: done.dropped)
        case let done?:
            let problem = if case .refused(let problem) = done.outcome { problem.reason } else { "" }
            throw ServiceError.remoteUnavailable("the login keychain didn't take a new device key: \(problem)")
        case nil:
            throw ServiceError.remoteUnavailable("osmates-remoted didn't make a new device key in time")
        }
    }

    // An ask the helper hasn't answered yet takes the same one, so the person sees one dialog.
    private func askKey(_ action: DeviceKeyRequest.Action) async -> KeyDone? {
        let request: DeviceKeyRequest
        if let pending = keyRequest, pending.action == action {
            request = pending
        } else {
            keyRequests += 1
            request = DeviceKeyRequest(number: keyRequests, action: action)
            keyRequest = request
            changed()
        }
        if !helperRunning {
            Task { await launcher.wake() }
        }
        let timeout = Task { [weak self, limit = timing.keyRequest] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            await self?.keyWaitEnded(request.number)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { keyWaiters[request.number, default: []].append($0) }
    }

    private func keyWaitEnded(_ number: UInt64) {
        for waiter in keyWaiters.removeValue(forKey: number) ?? [] {
            waiter.resume(returning: nil)
        }
    }

    // A new key drops every pairing, on both sides, since each paired Mac pins the old one.
    public func deviceKeyDone(_ request: DeviceKeyRequest, _ outcome: DeviceKeyOutcome) async throws {
        if keyRequest?.number == request.number {
            keyRequest = nil
        }
        let serves = (try? currentSettings())?.network == true
        var dropped: [DeviceReference] = []
        switch outcome {
        case .ready(let fingerprint):
            outgoingKey = nil
            if request.action == .renew {
                let book = try deviceBook()
                dropped =
                    book.paired.map(\.reference)
                    + book.reached.map { DeviceReference(id: $0.id, name: $0.name, fingerprint: $0.fingerprint) }
                try changeDevices { $0 = RemoteDeviceBook(thisMac: fingerprint) }
                for mac in book.paired {
                    await endSessions(of: mac.id)
                }
            } else if try deviceBook().thisMac == nil {
                try changeDevices { $0.thisMac = fingerprint }
            }
            if serves, !network.isListening {
                network = .starting
            }
        case .refused(let problem):
            outgoingKey = problem
            if serves {
                network = .keyRefused(problem)
            }
        }
        changed()
        for waiter in keyWaiters.removeValue(forKey: request.number) ?? [] {
            waiter.resume(returning: KeyDone(outcome: outcome, dropped: dropped))
        }
    }

    // MARK: - The helper's

    public func reportNetwork(_ state: RemoteNetworkState) async throws {
        network = state
        if state.isListening {
            outgoingKey = nil
        }
    }

    public func askPairing(_ ask: PairingAsk) async throws -> PairingAnswer {
        guard try currentSettings().network, var window = pairing, window.isOpen(at: now()) else {
            return .refused(pairing?.ended ?? .closed)
        }
        guard DeviceName.checked(ask.name) != nil, PairingCode.typed(ask.code) == ask.code else {
            return .refused(.closed)
        }
        guard window.ask(ask, at: now()) else { return .refused(.busy) }
        pairing = window
        pairingChanged()
        return await withCheckedContinuation { continuation in
            pairingAsker = (ask.fingerprint, continuation)
        }
    }

    public func pairingAskEnded(_ fingerprint: DeviceFingerprint) async throws {
        pairing?.asked(fingerprint)
        if let asker = pairingAsker, asker.fingerprint == fingerprint {
            pairingAsker = nil
            asker.reply.resume(returning: .refused(.closed))
        }
        pairingChanged()
    }

    public func forgetPairedMac(_ fingerprint: DeviceFingerprint) async throws {
        guard let mac = try deviceBook().paired.first(where: { $0.fingerprint == fingerprint }) else { return }
        try changeDevices { $0.paired.removeAll { $0.id == mac.id } }
        if lastPaired?.id == mac.id {
            lastPaired = nil
            pairingChanged()
        }
        changed()
        await endSessions(of: mac.id)
    }

    public func rememberRemoteMac(_ mac: RemoteMac) async throws -> RemoteMac {
        guard DeviceName.checked(mac.name) != nil, (try? DeviceAddress(mac.address)) != nil else {
            throw ServiceError.invalidInput("The paired Mac's name or address is not one this Mac keeps.")
        }
        var kept = mac
        try changeDevices { book in
            if let index = book.reached.firstIndex(where: { $0.fingerprint == mac.fingerprint }) {
                kept.id = book.reached[index].id
                book.reached[index] = kept
            } else {
                book.reached.append(kept)
            }
        }
        return kept
    }

    // A connection begins only while its Mac is paired; its end is the Mac's as it began, even after an unpairing.
    public func deviceConnection(
        _ device: RemoteDeviceID, route: DeviceProtocol.Route, address: String, opened: Bool
    ) async throws -> DeviceReference {
        guard opened else {
            guard let open = connected[device] else {
                throw ServiceError.deviceNotAllowed("it has no connection to this Mac")
            }
            connected[device] = open.count > 1 ? (open.reference, open.count - 1) : nil
            return open.reference
        }
        guard let mac = try deviceBook().paired.first(where: { $0.id == device }) else {
            throw ServiceError.deviceNotAllowed("it isn't paired with this Mac")
        }
        try? changeDevices { book in
            if let index = book.paired.firstIndex(where: { $0.id == device }) {
                book.paired[index].lastSeenAt = Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))
            }
        }
        connected[device] = (mac.reference, (connected[device]?.count ?? 0) + 1)
        return mac.reference
    }

    // The paired Mac or the passkey a device request comes from, as the trail names it.
    public func pairedReference(_ device: RemoteDeviceID) async throws -> DeviceReference {
        device.isPasskey ? try passkey(device).reference : try pairedMac(device).reference
    }

    // MARK: - Dials

    // `client` is the program above an `osmates mcp --mac`, which osmatesd found (ADR-0151 point 5).
    public func connect(_ request: RemoteMacRequest, client: AgentClient?) async throws -> (
        connection: RemoteMacConnection, socket: FileHandle
    ) {
        let book = try deviceBook()
        let dial: RemoteDial
        var mac: RemoteMac?
        do {
            switch request.route {
            case .pair:
                let address = try DeviceAddress(request.mac)
                dial = RemoteDial(address: address.description, pin: nil, mac: nil, route: .pair)
            case .events:
                let reached = try book.reachedMac(request.mac)
                mac = reached
                dial = RemoteDial(
                    address: reached.address, pin: reached.fingerprint, mac: reached.id, name: reached.name,
                    route: .events)
            case .mcp(let profile, let resuming):
                let reached = try book.reachedMac(request.mac)
                mac = reached
                guard let client else {
                    throw ServiceError.notPermitted(
                        PermissionDenial(operation: "an agent's session on another Mac", reason: .unidentifiedClient))
                }
                dial = RemoteDial(
                    address: reached.address, pin: reached.fingerprint, mac: reached.id, name: reached.name,
                    route: .mcp(DeviceMCPHello(client: client, profile: profile, resuming: resuming)))
            case .view(let machine):
                guard (1...DeviceProtocol.maximumMachineName).contains(machine.utf8.count) else {
                    throw ServiceError.invalidInput("A machine's name or id has 1 to 256 bytes.")
                }
                let reached = try book.reachedMac(request.mac)
                mac = reached
                dial = RemoteDial(
                    address: reached.address, pin: reached.fingerprint, mac: reached.id, name: reached.name,
                    route: .view(machine: machine))
            }
        } catch let error as RemoteDeviceProblem {
            throw ServiceError.invalidInput(error.description)
        }
        let id = dial.id
        let wakes = !helperRunning
        let (outcome, socket) = await withCheckedContinuation { continuation in
            let timeout = Task { [weak self, limit = timing.dial] in
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                await self?.dialTimedOut(id)
            }
            dials[id] = PendingDial(dial: dial, mac: mac, reply: continuation, timeout: timeout)
            changed()
            if wakes {
                Task { await launcher.wake() }
            }
        }
        switch outcome {
        case .connected(let session):
            guard let socket else { throw ServiceError.remoteUnavailable("osmates-remoted handed over no socket") }
            return (RemoteMacConnection(mac: mac, session: session), socket)
        case .failed(let refusal):
            throw ServiceError(refusal)
        case .keyRefused(let problem):
            throw ServiceError.remoteUnavailable("\(problem.reason): see Settings > Remote")
        }
    }

    public func dialed(_ dial: RemoteDialID, _ outcome: RemoteDialOutcome, socket: FileHandle?) async throws {
        switch outcome {
        case .connected: outgoingKey = nil
        case .keyRefused(let problem): outgoingKey = problem
        case .failed: break
        }
        guard let pending = dials.removeValue(forKey: dial) else {
            throw ServiceError.remoteUnavailable("osmatesd no longer waits for this connection")
        }
        pending.timeout.cancel()
        changed()
        if case .connected = outcome, let mac = pending.mac {
            try? changeDevices { book in
                if let index = book.reached.firstIndex(where: { $0.id == mac.id }) {
                    book.reached[index].lastSeenAt = Date(
                        timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))
                }
            }
        }
        pending.reply.resume(returning: (outcome, socket))
    }

    private func dialTimedOut(_ id: RemoteDialID) {
        guard let pending = dials.removeValue(forKey: id) else { return }
        changed()
        let refusal = DeviceRefusal(
            code: ServiceError.EncodedCase.remoteUnavailable.rawValue,
            message: "osmates-remoted didn't reach the other Mac in time")
        pending.reply.resume(returning: (.failed(refusal), nil))
    }
}
