import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Pairing on both Macs (ADR-0151 point 4).
@MainActor
@Observable
public final class PairingModel {
    // The host's sheet.
    public enum Host: Hashable, Sendable {
        case opening
        // No Mac has connected yet.
        case waiting(until: Date?)
        // A Mac connected: the person types the code it shows.
        case asking(name: String, fingerprint: DeviceFingerprint, triesLeft: Int, wrong: Bool)
        case paired(PairedMac)
        case ended(PairingEnd)
    }

    // The other Mac's sheet.
    public enum Joining: Hashable, Sendable {
        case connecting
        case code(String, host: String, fingerprint: DeviceFingerprint)
        // The host said it paired with this Mac as `as`; the person confirms it.
        case confirm(host: String, as: String)
        case kept(RemoteMac)
        case failed(String)
    }

    public private(set) var host: Host?
    public private(set) var joining: Joining?
    public private(set) var failure: (any Error)?
    @ObservationIgnored private let service: any RemoteDeviceService
    @ObservationIgnored private let connect: RemoteMacLines
    @ObservationIgnored private var hostFollowing: Task<Void, Never>?
    // A close makes an earlier open's window, statuses and typed codes stale.
    @ObservationIgnored private var hosting = 0
    // osmatesd answers each request on its own task and its window has no attempt of its own, so opens, codes and
    // closes go one at a time: a close sent beside a later open could otherwise end the new window.
    @ObservationIgnored private let hostCalls = SerialQueue()
    @ObservationIgnored private var channel: (any LineChannel)?
    @ObservationIgnored private var joinReading: Task<Void, Never>?
    // A leave or a later join makes an earlier join's connection and lines stale.
    @ObservationIgnored private var attempt = 0

    public init(service: any RemoteDeviceService, connect: @escaping RemoteMacLines) {
        self.service = service
        self.connect = connect
    }

    // MARK: - The host

    public func openWindow() async {
        hosting += 1
        let current = hosting
        hostFollowing?.cancel()
        host = .opening
        failure = nil
        await hostCalls.enter()
        defer { hostCalls.leave() }
        guard current == hosting else { return }
        let status: PairingStatus
        do {
            status = try await service.openPairingWindow()
        } catch {
            guard current == hosting else { return }
            failure = error
            host = nil
            return
        }
        // A close or another open came meanwhile: it runs after this one and settles the window.
        guard current == hosting else { return }
        take(status)
        hostFollowing = Task { [weak self] in await self?.followHost(current) }
    }

    private func followHost(_ current: Int) async {
        var sequence: UInt64?
        while !Task.isCancelled {
            do {
                let status = try await service.pairingStatus(after: sequence, waiting: .seconds(25))
                guard current == hosting else { return }
                sequence = status.sequence
                take(status)
                if case .paired = host { return }
                if case .ended = host { return }
            } catch is CancellationError {
                return
            } catch {
                guard current == hosting else { return }
                failure = error
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func take(_ status: PairingStatus) {
        if let paired = status.paired {
            host = .paired(paired)
        } else if let ended = status.ended, !status.open {
            host = .ended(ended)
        } else if let name = status.askingName, let fingerprint = status.askingFingerprint {
            let wrong = status.triesLeft < PairingWindow.tries
            host = .asking(name: name, fingerprint: fingerprint, triesLeft: status.triesLeft, wrong: wrong)
        } else {
            host = .waiting(until: status.expires)
        }
    }

    // What the person typed; spaces and a hyphen between the digits are fine.
    public func type(_ code: String) async {
        let current = hosting
        await hostCalls.enter()
        defer { hostCalls.leave() }
        guard current == hosting else { return }
        do {
            let typed = try await service.typePairingCode(code)
            guard current == hosting else { return }
            switch typed {
            case .paired(let mac):
                host = .paired(mac)
            case .wrong(let left):
                if case .asking(let name, let fingerprint, _, _) = host {
                    host = .asking(name: name, fingerprint: fingerprint, triesLeft: left, wrong: true)
                }
            case .ended(let end):
                host = .ended(end)
            }
        } catch {
            guard current == hosting else { return }
            failure = error
        }
    }

    public func closeWindow() async {
        hosting += 1
        hostFollowing?.cancel()
        hostFollowing = nil
        let paired = if case .paired = host { true } else { false }
        host = nil
        failure = nil
        guard !paired else { return }
        await hostCalls.enter()
        defer { hostCalls.leave() }
        try? await service.closePairingWindow()
    }

    // MARK: - The other Mac

    // A name or an address on the person's network or VPN, or the instance Bonjour lists.
    public func join(_ address: String) async {
        leave()
        let current = attempt
        joining = .connecting
        let channel: any LineChannel
        do {
            channel = try await connect(RemoteMacRequest(mac: address, route: .pair))
        } catch {
            if current == attempt {
                joining = .failed(Explanation(error).description)
            }
            return
        }
        // Closed, the helper's pairing on it ends.
        guard current == attempt else { return channel.close() }
        self.channel = channel
        joinReading = Task { [weak self] in
            for await line in channel.lines {
                guard let progress = try? DeviceFrames.progress(line) else { break }
                guard self?.attempt == current else { return }
                self?.take(progress)
            }
            guard self?.attempt == current else { return }
            self?.joinEnded()
        }
    }

    private func take(_ progress: PairingProgress) {
        switch progress {
        case .code(let code, let host, let fingerprint): joining = .code(code, host: host, fingerprint: fingerprint)
        case .hostPaired(let host, let name): joining = .confirm(host: host, as: name)
        case .kept(let mac): joining = .kept(mac)
        case .failed(let reason): joining = .failed(reason)
        case .refused(let refusal): joining = .failed(Explanation(ServiceError(refusal)).description)
        case .keep: break
        }
    }

    private func joinEnded() {
        switch joining {
        case .kept?, .failed?, nil: break
        default:
            joining = .failed(String(localized: "The other Mac closed the connection before the pairing was kept."))
        }
        channel = nil
    }

    // The person read on the host that it paired with this Mac.
    public func confirm(_ keep: Bool) async {
        guard case .confirm = joining, let channel else { return }
        let current = attempt
        let sent = await channel.send(DeviceFrames.encode(PairingProgress.keep(keep)))
        guard !sent, current == attempt else { return }
        channel.close()
        joinEnded()
    }

    public func leave() {
        attempt += 1
        joinReading?.cancel()
        joinReading = nil
        channel?.close()
        channel = nil
        joining = nil
    }
}
