import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesXPC

// `OSMates --finish-update`, the sheet's finish for a Mac nobody sits at (ADR-0093 point 16).
@MainActor
enum FinishUpdateCommand {
    nonisolated static let argument = "--finish-update"
    nonisolated static let choose = "--choose"
    nonisolated static let waitReport = Duration.seconds(30)

    static func run(_ arguments: [String]) async -> Never {
        let choices: [String: UpdateChoice]
        do {
            choices = try parse(arguments)
        } catch {
            fail("\(error)", status: 64)
        }
        let build = OSMatesApp.installed.own.signature
        let transition = OSMatesApp.transition(
            build: build, service: XPCVirtualMachineService(connection: .app(build: build)))
        switch await transition.check() {
        case .current:
            say("osmatesd runs OSMates \(OSMatesApp.installed.own.build?.description ?? "") from this app.")
            await followBringBack(transition)
        case .pending(let identity, let plan, let offers):
            say("osmatesd \(identity.build) still runs:")
            for (item, offer) in zip(plan.items, offers) where item.holds {
                let chosen = choices[item.id] ?? offer.defaultChoice
                let options = offer.choices.map(\.rawValue).joined(separator: ", ")
                say(
                    "  \(item.id)  \(item.name) (\(item.state)): \(chosen?.rawValue ?? "none") of [\(options)]"
                        + (offer.why.map { ". \($0)" } ?? ""))
            }
            let holding = Set(plan.holding.map(\.id))
            let unknown = choices.keys.filter { !holding.contains($0) }.sorted()
            if !unknown.isEmpty {
                fail("Nothing that holds the update has the id \(unknown.joined(separator: ", ")).", status: 64)
            }
            let refusals = plan.refusals(of: choices, engineRevision: OSMatesApp.installed.own.build?.engine)
            if !refusals.isEmpty {
                fail(refusals.joined(separator: " "), status: 64)
            }
            await finish(transition, choices: choices)
        case let situation:
            fail(describe(situation), status: EXIT_FAILURE)
        }
    }

    private static func finish(_ transition: UpdateTransition, choices: [String: UpdateChoice]) async -> Never {
        let printer = StepPrinter()
        do {
            let result = try await transition.finish(choices: choices, unattended: true) { situation in
                await printer.show(situation)
            }
            guard case .current = result else { fail(describe(result), status: EXIT_FAILURE) }
            say("The update is finished.")
            exit(EXIT_SUCCESS)
        } catch UpdateTransitionError.notOffered(let reason) {
            fail(reason, status: 64)
        } catch {
            fail((error as? UpdateTransitionError)?.description ?? "\(error)", status: EXIT_FAILURE)
        }
    }

    private static func followBringBack(_ transition: UpdateTransition) async -> Never {
        let printer = StepPrinter()
        do {
            let result = try await transition.followBringBack { situation in
                await printer.show(situation)
            }
            guard case .current = result else { fail(describe(result), status: EXIT_FAILURE) }
            exit(EXIT_SUCCESS)
        } catch {
            fail("\(error)", status: EXIT_FAILURE)
        }
    }

    nonisolated static func parse(_ arguments: [String]) throws -> [String: UpdateChoice] {
        var choices: [String: UpdateChoice] = [:]
        for (index, argument) in arguments.enumerated() where argument == choose {
            guard index + 1 < arguments.count else { throw Usage("--choose needs <id>=<choice>.") }
            let pair = arguments[index + 1].split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2, let choice = UpdateChoice(rawValue: pair[1]) else {
                throw Usage("--choose takes <id>=<choice>, with suspend, shutDown, wait or cancel.")
            }
            choices[pair[0]] = choice
        }
        return choices
    }

    struct Usage: Error, CustomStringConvertible {
        var description: String

        init(_ description: String) {
            self.description = description
        }
    }

    nonisolated static func describe(_ situation: UpdateSituation) -> String {
        switch situation {
        case .replaced: "This copy of OSMates was replaced while it ran; run the new one."
        case .readOnly: "OSMates runs from a read-only volume; move it to the Applications folder first."
        case .otherCopy(let identity):
            "OSMates \(identity.build.version) at \(identity.application) runs the service; finish with that copy."
        case .needsApproval: "Allow OSMates in System Settings > General > Login Items & Extensions."
        case .failed(let reason), .unavailable(let reason): reason
        case .bringingBack(let machines):
            "Not every machine came back: "
                + machines.filter { !$0.isDone }.map(\.name).joined(separator: ", ") + "."
        case .notBack(let machines):
            "The update is finished, but not every machine came back. "
                + machines.map { "\($0.name): \($0.step.rawValue)" + ($0.detail.map { ", \($0)" } ?? "") }
                .joined(separator: "; ")
        case .current, .pending, .finishing: "The update is not finished."
        }
    }

    nonisolated static func say(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    nonisolated static func fail(_ reason: String, status: Int32) -> Never {
        FileHandle.standardError.write(Data(("OSMates: " + reason + "\n").utf8))
        exit(status)
    }

    // Each step once, and what still waits every 30 seconds.
    private actor StepPrinter {
        private var steps: [String: UpdateStep] = [:]
        private var backSteps: [String: BringBack.Step] = [:]
        private var reported = ContinuousClock.now

        func show(_ situation: UpdateSituation) {
            switch situation {
            case .finishing(let plan):
                for item in plan.items where steps[item.id] != item.step {
                    steps[item.id] = item.step
                    if item.step != .holds {
                        FinishUpdateCommand.say(
                            "\(item.name): \(item.step.rawValue)" + (item.reason.map { ", \($0)" } ?? ""))
                    }
                }
                if ContinuousClock.now - reported >= FinishUpdateCommand.waitReport {
                    reported = .now
                    let waiting = plan.holding.filter { $0.step == .holds }.map(\.name)
                    if !waiting.isEmpty {
                        FinishUpdateCommand.say("Waiting for \(waiting.joined(separator: ", ")).")
                    }
                }
            case .bringingBack(let machines):
                for machine in machines where machine.step != .waiting && backSteps[machine.name] != machine.step {
                    backSteps[machine.name] = machine.step
                    FinishUpdateCommand.say(
                        "\(machine.name): \(machine.step.rawValue)" + (machine.detail.map { ", \($0)" } ?? ""))
                }
            case .needsApproval:
                FinishUpdateCommand.say(FinishUpdateCommand.describe(situation))
            default:
                break
            }
        }
    }
}
