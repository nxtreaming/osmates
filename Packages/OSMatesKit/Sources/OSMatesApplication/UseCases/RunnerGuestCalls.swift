import Foundation
import OSMatesDomain

// The worker's side of programs' requests in the guest (ADR-0131): on each connection it tells the agent the machine's
// notice, then holds one host/next at a time, relays each call to osmatesd within the rate and answers the agent.
struct RunnerGuestCalls {
    var loop: Task<Void, Never>?
    var rate: GuestCallRate?
}

extension VirtualMachineRunner {
    static let guestCallWait = Duration.seconds(10)

    // Before the agent counts as ready, so that the notice reaches it before any call is taken. A machine with none
    // sends sequence 0, so that the agent in a memory snapshot of it holds a notice the revert's is newer than.
    func startGuestCalls(with agent: any GuestAgent) async {
        guestCalls.loop?.cancel()
        do {
            try await agent.sendNotice(assignment?.guestNotice ?? GuestNotice())
        } catch {
            log("The guest agent did not take the machine's notice: \(error)")
        }
        guestCalls.loop = Task { [weak self] in
            await self?.relayGuestCalls(from: agent)
        }
    }

    func stopGuestCalls() {
        guestCalls.loop?.cancel()
        guestCalls.loop = nil
    }

    // Ends with the connection.
    private func relayGuestCalls(from agent: any GuestAgent) async {
        while !Task.isCancelled, agent.isConnected {
            let call: GuestHostCall?
            do {
                call = try await agent.nextHostCall(waiting: Self.guestCallWait)
            } catch {
                return
            }
            await recordLimited()
            guard let call else { continue }
            let answer = await relay(call)
            guard let answer else { continue }
            do {
                _ = try await agent.answerHostCall(call.id, answer)
            } catch {
                log("The guest agent did not take OSMates' answer to a program: \(error)")
            }
        }
    }

    // Nil once osmatesd answered through the worker itself, as for a revert.
    func relay(_ call: GuestHostCall) async -> GuestHostAnswer? {
        var rate = guestCalls.rate ?? GuestCallRate(at: .now)
        let refusal = Self.refusal(otherBuild: servesOtherBuild, rate: &rate, at: .now)
        guestCalls.rate = rate
        if let refusal {
            await recordLimited()
            return refusal
        }
        do {
            return try await coordinator.guestAsks(call, worker: worker, for: id)
        } catch ServiceError.invalidInput(let words) {
            return .refused(words)
        } catch {
            return .refused(GuestHostWords.notAnswering)
        }
    }

    // The worker's own refusals, before anything reaches osmatesd: an osmatesd of another build takes none, and past
    // the rate none goes (ADR-0093 point 14).
    static func refusal(otherBuild: String?, rate: inout GuestCallRate, at now: ContinuousClock.Instant)
        -> GuestHostAnswer?
    {
        if otherBuild != nil {
            return .refused(GuestHostWords.updating)
        }
        return rate.take(at: now).map { .refused(GuestHostWords.limited(retryAfter: $0)) }
    }

    private func recordLimited() async {
        guard var rate = guestCalls.rate, let count = rate.summary(at: .now) else { return }
        guestCalls.rate = rate
        await record(.guestRequestsLimited(count: count))
    }

    // MARK: - MachineControl

    public func answerGuest(_ id: GuestHostCallID, _ answer: GuestHostAnswer) async throws -> Bool {
        guard let agent = readyAgent() else { return false }
        return try await agent.answerHostCall(id, answer)
    }
}
