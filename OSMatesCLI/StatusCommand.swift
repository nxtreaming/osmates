import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesXPC

struct StatusCommand: AsyncParsableCommand, JSONCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show whether osmatesd is running, the build it runs, the shared networks it owns, whether Time "
            + "Machine backs up machines, where the image cache is, whether a newer OSMates is out, and what an update "
            + "of OSMates waits for."
    )

    @OptionGroup var output: OutputOptions<Report>

    // What the command prints with --json; `status` only from an osmatesd of this command's build.
    struct Report: Codable {
        var installed: AppBuild?
        var service: ServiceIdentity
        var status: ServiceStatus?
        var plan: UpdatePlan
    }

    // A normal request first, so that an earlier osmatesd that holds nothing restarts; the bootstrap reads any build
    // (ADR-0093 point 15).
    func run() async throws {
        let update = XPCUpdateService(connection: .commandLine(build: CommandBuild.signature))
        var status: ServiceStatus?
        do {
            status = try await makeService().status()
        } catch ServiceError.otherBuild {
            status = nil
        }
        let identity = try await update.identity()
        let plan = try await update.plan()
        if output.json {
            try output.printJSON(
                Report(installed: CommandBuild.own.build, service: identity, status: status, plan: plan))
            return
        }
        if let status {
            let networks =
                status.runningNetworks.isEmpty
                ? "none" : status.runningNetworks.map(\.listed).joined(separator: ", ")
            print("osmatesd \(identity.build), pid \(status.processIdentifier), since \(status.startedAt.formatted())")
            print("Running networks: \(networks)")
            print(
                status.backsUpMachines
                    ? "Time Machine: machines are backed up." : "Time Machine: machines are left out.")
            if let cache = status.imageCache {
                print("Image cache: \(cache.summary)")
            }
            if let offer = status.update?.available {
                print("Update: OSMates \(offer.shown) is available. Install it in OSMates.")
            }
        } else {
            print(
                "osmatesd \(identity.build) of \(identity.application), pid \(identity.processIdentifier), "
                    + identity.phase.rawValue)
            print("This command is OSMates \(CommandBuild.own.build?.description ?? "unknown").")
        }
        let offers = plan.offers(engineRevision: CommandBuild.own.build?.engine)
        guard !plan.items.isEmpty else { return }
        print("The update waits for:")
        for (item, offer) in zip(plan.items, offers) {
            let choices = offer.choices.isEmpty ? "" : "  [\(offer.choices.map(\.rawValue).joined(separator: ", "))]"
            let step = item.step == .holds ? "" : ", \(item.step.rawValue)"
            let reason = item.reason.map { ": \($0)" } ?? ""
            print("  \(item.id)  \(item.kind.rawValue)  \(item.name) (\(item.state)\(step))\(choices)\(reason)")
        }
        print("Finish it in OSMates, or with OSMates --finish-update [--choose <id>=<choice>].")
    }
}
