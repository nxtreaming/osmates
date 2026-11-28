import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// ADR-0164 on a library Linux machine and two clones: OSMates Free runs two machines at once, a third is refused with
// Wait or waits, and starts once one stops. A Debug osmatesd takes a Free entitlement from TestEdition, since a build
// before 1.0.0 without the private package runs everything.
extension IntegrationTests {
    @Suite(.serialized) struct Editions {
        let environment = IntegrationEnvironment.current

        static let free = #"{"edition":"free","basis":"account","features":[]}"#

        func restartDaemon() throws {
            try environment?.run(
                URL(filePath: "/bin/launchctl"), "kickstart", "-k",
                "gui/\(getuid())/\(IntegrationEnvironment.daemonLabel)")
        }

        @Test(
            .timeLimit(.minutes(30)),
            .requiresTwoGuests("Its check is that a third machine waits while two run"))
        func aThirdMachineWaitsAndStartsWhenOneStops() async throws {
            let environment = try #require(environment)
            try FileManager.default.createDirectory(at: environment.workDirectory, withIntermediateDirectories: true)
            let file = environment.workDirectory.appending(path: "edition-\(UUID().uuidString).json")
            try Data(Self.free.utf8).write(to: file)
            try environment.writeDefault(IntegrationEnvironment.daemonLabel, "TestEdition", file.path)
            try restartDaemon()
            defer {
                environment.deleteDefault(IntegrationEnvironment.daemonLabel, "TestEdition")
                // Back to the edition the suites after this one run with.
                _ = try? environment.setRunEdition()
                try? restartDaemon()
                try? FileManager.default.removeItem(at: file)
            }
            let account = try PublishedJSON.decoder().decode(
                AccountOverview.self, from: Data(environment.run(environment.cli, "account", "--json").utf8)
            ).entitlement
            #expect(account.edition == .free && account.machineLimit == 2)

            let suffix = UUID().uuidString.prefix(4).lowercased()
            let names = ["it-ed-\(suffix)", "it-ed-\(suffix)-a", "it-ed-\(suffix)-b"]
            defer { names.reversed().forEach(environment.remove) }
            try environment.run(
                environment.cli, "vm", "create", names[0], "--memory", "2G", "--disk", "8G", "--user", "osmates")
            for clone in names.dropFirst() {
                try environment.run(environment.cli, "vm", "clone", names[0], clone)
            }
            for name in names.prefix(2) {
                try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            }

            let refused = try IntegrationEnvironment.finished(environment.cli, ["vm", "start", names[2]])
            #expect(refused.status == 75, "\(refused.status) \(refused.errors)")
            #expect(refused.errors.contains("OSMates Free runs two machines at once"), "\(refused.errors)")
            #expect(
                refused.errors.contains(
                    "To start \(names[2]) once a machine that runs stops: osmates vm start \(names[2]) --queue"),
                "\(refused.errors)")
            try environment.run(environment.cli, "vm", "start", names[2], "--no-window", "--queue", "--wait", "none")
            let wait = try #require(try environment.info(of: names[2]).status.startWait)
            #expect(wait.limit == .edition && wait.place == 1)
            #expect(Set(wait.running) == Set(names.prefix(2)))

            try environment.run(environment.cli, "vm", "stop", names[1])
            let stoppedAt = ContinuousClock.now
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.info(of: names[2]).status.state == .running
                }, "the third ran \(ContinuousClock.now - stoppedAt) after the stop")
            #expect(try environment.info(of: names[0]).status.state == .running, "nothing that ran stopped")
            let running = try environment.virtualMachines().filter { names.contains($0.name) && !$0.state.isFinal }
            #expect(running.count <= 2)
        }
    }
}
