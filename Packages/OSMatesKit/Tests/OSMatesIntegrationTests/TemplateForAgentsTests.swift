import Foundation
import OSMatesDomain
import Testing

// ADR-0162: the template for agents, which the first run that names no machine makes; then one command per run,
// timed from the command to its exit, each clone's identity, the worker's footprint against ADR-0149's budget, and
// three runs at once without the Mac swapping. One guest at a time but the last step, which runs only with
// OSMATES_TWO_GUESTS=1 (ADR-0055 point 11).
extension IntegrationTests {
    @Suite(.serialized) struct TemplateForAgents {
        let environment = IntegrationEnvironment.current

        static let runs = 20
        static let together = 3

        func agentTemplate(in environment: IntegrationEnvironment) throws -> MachineDetails? {
            AgentTemplate.newest(in: try environment.listing().machines.compactMap(\.configuration))
        }

        func run(_ arguments: [String], in environment: IntegrationEnvironment, timeout: Duration = .seconds(600))
            throws -> IntegrationEnvironment.Finished
        {
            try IntegrationEnvironment.finished(environment.cli, ["run", "--"] + arguments, timeout: timeout)
        }

        static func seconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }

        // The nearest rank of the sorted durations.
        static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
            sorted[max(0, Int((fraction * Double(sorted.count)).rounded(.up)) - 1)]
        }

        // `vm_stat`'s pages swapped out since the Mac started.
        static func swapouts() throws -> UInt64 {
            let text = try IntegrationEnvironment.run(URL(filePath: "/usr/bin/vm_stat"), [])
            let line = try #require(text.split(separator: "\n").first { $0.hasPrefix("Swapouts:") })
            return try #require(UInt64(line.filter(\.isNumber)))
        }

        @Test(.timeLimit(.minutes(60)))
        func runsOneCommandPerCloneOfIt() async throws {
            let environment = try #require(environment)
            let running = try environment.virtualMachines().filter { $0.state != .stopped }
            try #require(running.isEmpty, "\(running.map(\.name)) run, and the suite runs one guest at a time")

            // Made by this test unless the library has one, and then deleted at its end.
            var template = try agentTemplate(in: environment)
            let made = template == nil
            if made {
                let first = try run(["true"], in: environment, timeout: .seconds(2700))
                try #require(first.worked, "\(first.errors)")
                template = try agentTemplate(in: environment)
                print("The first run made the template for agents in \(Self.seconds(first.took)) s.")
            }
            let agents = try #require(template)
            defer {
                if made { environment.remove(agents.name) }
            }
            #expect(agents.cpuCount == 2 && agents.memorySize == 1 << 30 && agents.diskSize == 8 << 30)
            #expect(agents.display == nil && agents.isTemplate && agents.source?.image == AgentTemplate.image)
            if made {
                let console = MachineBundle(library: IntegrationTests.CloudImages.library, id: agents.id).serialLog
                let log = (try? String(contentsOf: console, encoding: .utf8)) ?? ""
                #expect(log.contains(TemplateSeal.consolePrefix + "sealed"), "\(console.path) has no seal line")
            }

            var took: [Double] = []
            for _ in 1...Self.runs {
                let ended = try run(["true"], in: environment)
                try #require(ended.worked, "\(ended.errors)")
                took.append(Self.seconds(ended.took))
            }
            let sorted = took.sorted()
            let median = Self.percentile(sorted, 0.5)
            let tail = Self.percentile(sorted, 0.95)
            print(
                "\(Self.runs) runs of osmates run -- true: p50 \(median) s, p95 \(tail) s, all \(took) "
                    + "(target: p50 under 5 s).")

            // Each clone is another machine: its own machine ID, MAC address, host name and SSH host key, and the
            // Mac's time.
            let identity = [
                "sh", "-c",
                "cat /etc/machine-id; cat /sys/class/net/e*/address; hostname; "
                    + "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub; date +%s",
            ]
            var seen: [[String]] = []
            for _ in 1...2 {
                let ended = try run(identity, in: environment)
                try #require(ended.worked, "\(ended.errors)")
                let lines = ended.output.split(separator: "\n").map(String.init)
                try #require(lines.count >= 5, "\(ended.output)")
                #expect(lines[0].count == 32 && lines[0].allSatisfy(\.isHexDigit), "machine-id \(lines[0])")
                let clock = try #require(Double(lines[lines.count - 1]))
                #expect(abs(clock - Date.now.timeIntervalSince1970) < 10, "the guest's clock is \(clock)")
                seen.append(Array(lines.dropLast()))
            }
            for index in 0..<4 {
                #expect(seen[0][index] != seen[1][index], "both clones have \(seen[0][index])")
            }
            print("Two clones: \(seen[0]) and \(seen[1]).")

            // The worker of a clone that runs a while, read through vm info.
            let prefix = "\(agents.name.prefix(40))-run-"
            let waiting = Task.detached {
                try IntegrationEnvironment.finished(
                    environment.cli, ["run", "--", "sleep", "30"], timeout: .seconds(600))
            }
            var footprint: MachineMemory?
            for _ in 0..<40 where footprint == nil {
                try await Task.sleep(for: .seconds(1))
                guard
                    let clone = try environment.virtualMachines().first(where: {
                        $0.name.hasPrefix(prefix) && $0.state == .running
                    })
                else { continue }
                let decoder = PublishedJSON.decoder()
                let info = try? decoder.decode(
                    MachineInfo.self,
                    from: Data(environment.run(environment.cli, "vm", "info", clone.name, "--json").utf8))
                footprint = info?.memory
            }
            let slept = try await waiting.value
            #expect(slept.worked, "\(slept.errors)")
            let memory = try #require(footprint, "no clone told its worker's footprint")
            #expect(memory.peak <= memory.budget.bytes && !memory.isOverBudget, "\(memory)")
            print(
                "A clone's worker took \(memory.footprint) bytes, at most \(memory.peak), of its "
                    + "\(memory.budget.bytes)-byte budget.")

            // Three at once, without a page swapped out.
            guard IntegrationEnvironment.allowsTwoGuests else {
                print("Three clones at once: not run; OSMATES_TWO_GUESTS=1 adds that step.")
                return
            }
            let before = try Self.swapouts()
            let together = (1...Self.together).map { _ in
                Task.detached {
                    try IntegrationEnvironment.finished(
                        environment.cli, ["run", "--", "sh", "-c", "sleep 20; free -m"], timeout: .seconds(600))
                }
            }
            for task in together {
                let ended = try await task.value
                #expect(ended.worked, "\(ended.errors)")
                print("One of three at once took \(Self.seconds(ended.took)) s; its guest: \(ended.output)")
            }
            let after = try Self.swapouts()
            #expect(after == before, "\(after - before) pages swapped out while three clones ran")
            print("Pages swapped out while \(Self.together) clones ran: \(after - before).")
        }
    }
}
