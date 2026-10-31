import Foundation
import OSMatesDomain

// The guest's side of Rosetta in this run (ADR-0134).
struct RunnerRosetta {
    // The next registration follows a restore, whose guest still has the saved run's entry and mount.
    var again = false
    // The answer the events last carried, which a rejoin records again.
    var recorded: RosettaGuest?
}

extension VirtualMachineRunner {
    // Before the agent is handed out, so that a command right after the start finds the entry. A guest slower than
    // `rosettaWait` gets its agent handed out all the same, and the call's answer is recorded when it comes.
    func registerRosetta(with agent: any GuestAgent) async {
        guard assignment?.spec.rosetta == true else { return }
        let again = rosetta.again
        // A task's value does not end on cancellation; the stream's iteration does, when the wait is over.
        let (answered, done) = AsyncStream<Never>.makeStream()
        Task {
            await askRosetta(agent, again: again)
            done.finish()
        }
        do {
            try await Self.withTimeout(timing.rosettaWait) { for await _ in answered {} }
        } catch {
            log(
                "The guest has not answered rosetta/register within \(timing.rosettaWait.spoken); its agent is handed "
                    + "out.")
        }
    }

    private func askRosetta(_ agent: any GuestAgent, again: Bool) async {
        let answer: RosettaGuest
        do {
            answer = .registered(byGuest: try await agent.registerRosetta(again: again))
        } catch ServiceError.guestRequestFailed(let reason), ServiceError.guestFeatureUnavailable(let reason) {
            answer = .failed(reason: reason)
        } catch {
            return log("The guest agent did not answer rosetta/register: \(error)")
        }
        if again {
            rosetta.again = false
        }
        switch answer {
        case .registered(let byGuest):
            log("The guest registered Rosetta\(again ? " again" : "")" + (byGuest ? ", through its own entry." : "."))
        case .failed(let reason):
            log("The guest did not register Rosetta: \(reason)")
        }
        guard answer != rosetta.recorded else { return }
        rosetta.recorded = answer
        await recordRosetta(answer)
    }

    // A restarted osmatesd hears the guest's last answer again.
    func recordLastRosettaAnswer() async {
        guard let answer = rosetta.recorded else { return }
        await recordRosetta(answer)
    }

    private func recordRosetta(_ answer: RosettaGuest) async {
        switch answer {
        case .registered(let byGuest): await record(.rosettaRegistered(byGuest: byGuest))
        case .failed(let reason): await record(.rosettaNotRegistered(reason: reason))
        }
    }
}
