import Foundation
import OSMatesDomain

// A Linux guest's DNS through its agent (ADR-0015, amended): each query a program in the guest sends goes to the
// filter, which answers it by the run's policy through the Mac's resolver, so that the Mac's VPN and its split DNS
// apply; the Mac's search domains go to the guest's resolver at the start and after each change.
extension VirtualMachineRunner {
    // A network that reaches past the Mac: NAT or a shared network. A host-only one has nothing the Mac's resolver
    // would name.
    static func resolvesThroughAgent(_ spec: VirtualMachineSpec) -> Bool {
        guard spec.guestSystem == .linux else { return false }
        switch spec.network {
        case .nat?: return true
        case .vmnet(let network, _, _)?: return network.mode == .shared
        case nil: return false
        }
    }

    // A new connection a moment after one ends or no agent answers, a longer moment after the agent refused or lacked
    // the method, which is logged once; none on an engine without one.
    func carryGuestDNS(on machine: any RunningMachine) async {
        guard let egress else { return }
        var told: GuestDNSOpenFailure?
        var opened = false
        while !Task.isCancelled {
            let channel: any GuestDNSChannel
            do {
                channel = try await machine.openGuestDNS()
            } catch GuestDNSOpenFailure.unavailable {
                return
            } catch let failure as GuestDNSOpenFailure {
                if failure != told {
                    told = failure
                    log(failure.description)
                }
                try? await sleep(for: timing.guestDNSRefusedRetry)
                continue
            } catch {
                try? await sleep(for: timing.guestDNSRetry)
                continue
            }
            if told != nil || !opened {
                log("The guest agent forwards the guest's DNS to the Mac.")
            }
            told = nil
            opened = true
            let ended = await Self.serveGuestDNS(
                channel, egress: egress, hostNetwork: hostNetwork, settle: timing.uplinkSettle,
                poll: timing.uplinkPoll, clock: timing.clock)
            if let ended {
                log("The guest agent's DNS connection ended: \(ended)")
            }
            try? await sleep(for: timing.guestDNSRetry)
        }
    }

    // Until the connection ends; nil when it closed, else what broke it. Each query is answered as its answer comes;
    // one still on its way when the connection ends is dropped.
    nonisolated static func serveGuestDNS(
        _ channel: any GuestDNSChannel, egress: any EgressControl, hostNetwork: any HostNetwork, settle: Duration,
        poll: Duration, clock: any Clock<Duration>
    ) async -> String? {
        let domains = Task {
            await followSearchDomains(on: channel, hostNetwork: hostNetwork, settle: settle, poll: poll, clock: clock)
        }
        defer {
            domains.cancel()
            channel.close()
        }
        do {
            for try await query in channel.queries {
                Task {
                    let answer = await egress.answerGuestDNS(query.message, overTCP: query.overTCP)
                    try? channel.answer(query, with: answer)
                }
            }
            return nil
        } catch {
            return String(describing: error)
        }
    }

    // Read at once, a moment after each change of the Mac's paths, as a VPN adds its domains after its interface, and
    // every `poll` besides; sent when they changed.
    nonisolated static func followSearchDomains(
        on channel: any GuestDNSChannel, hostNetwork: any HostNetwork, settle: Duration, poll: Duration,
        clock: any Clock<Duration>
    ) async {
        let (reads, reader) = AsyncStream.makeStream(of: Duration.self, bufferingPolicy: .bufferingNewest(1))
        let changes = hostNetwork.pathChanges()
        let forwarding = Task {
            for await _ in changes { reader.yield(settle) }
        }
        let ticking = Task {
            reader.yield(.zero)
            while !Task.isCancelled {
                try? await clock.sleep(for: poll)
                reader.yield(.zero)
            }
        }
        defer {
            forwarding.cancel()
            ticking.cancel()
            reader.finish()
        }
        var sent: [String]?
        for await wait in reads {
            if wait > .zero {
                try? await clock.sleep(for: wait)
            }
            guard !Task.isCancelled else { return }
            let domains = hostNetwork.searchDomains()
            guard domains != sent else { continue }
            do {
                try channel.setSearchDomains(domains)
            } catch {
                return
            }
            sent = domains
        }
    }
}
