import Foundation
import OSMatesDomain
import Testing

/// Spike S2: one worker app instance per machine. Report: docs/spikes/2026-10-06-s2-multi-instance-worker.md.
/// Decision: ADR-0009.
extension IntegrationTests {
    @Suite struct MultiInstanceWorker {
        let environment = IntegrationEnvironment.current

        func startMachines(_ names: [String], in environment: IntegrationEnvironment) throws -> [VirtualMachineSpec] {
            try names.map { name in
                let machine = try environment.makeMachine(
                    named: name,
                    network: .vmnet(
                        network: NetworkSpec(name: "integration-\(name)"),
                        ownership: .worker,
                        macAddress: .randomLocallyAdministered()
                    )
                )
                try environment.start(machine)
                return machine.spec
            }
        }

        /// The name of the Virtualization service that runs `spec`, as LaunchServices lists it.
        func serviceName(of spec: VirtualMachineSpec, in environment: IntegrationEnvironment) throws -> String? {
            let listing = try environment.run(URL(filePath: "/usr/bin/lsappinfo"), "list")
            return listing.split(separator: "\n")
                .first { $0.contains("Virtual Machine Service for") && $0.contains("(\(spec.name))") }
                .map(String.init)
        }

        func displayName(ofProcess processIdentifier: Int32, in environment: IntegrationEnvironment) throws -> String {
            let info = try environment.run(
                URL(filePath: "/usr/bin/lsappinfo"), "info", "-only", "name", "\(processIdentifier)")
            // The first line reads `"<name>" ASN:...`.
            return info.split(separator: "\"", omittingEmptySubsequences: false).dropFirst().first.map(String.init)
                ?? ""
        }

        @Test(.timeLimit(.minutes(2))) func eachMachineRunsInItsOwnLabelledWorker() async throws {
            let environment = try #require(environment)
            let specs = try startMachines(["s2-alpha", "s2-beta", "s2-gamma"], in: environment)
            defer { specs.forEach(environment.stop) }

            let workers = try specs.compactMap { try environment.status(of: $0)?.workerProcessIdentifier }
            #expect(Set(workers).count == specs.count)
            // `vm start` of a spec returns once the worker is launched, before the worker starts the machine's service.
            for spec in specs {
                #expect(
                    try await environment.eventually(timeout: .seconds(30)) {
                        try serviceName(of: spec, in: environment) != nil
                    }, "No Virtualization service for \(spec.name)")
            }

            // Canary for ADR-0009: the Dock shows one name for every instance of the worker app.
            let names = try Set(workers.map { try displayName(ofProcess: $0, in: environment) })
            withKnownIssue("Every worker instance appears in the Dock under the same name") {
                #expect(names.count == specs.count, "Dock names: \(names.sorted())")
            }
        }

        @Test func killingOneWorkerLeavesTheOtherMachinesRunning() async throws {
            let environment = try #require(environment)
            let specs = try startMachines(["s2-keep-one", "s2-victim", "s2-keep-two"], in: environment)
            defer { specs.forEach(environment.stop) }
            var addresses: [VirtualMachineID: String] = [:]
            for spec in specs {
                addresses[spec.id] = try await environment.guestAddress(of: spec)
            }

            let victim = specs[1]
            let worker = try #require(try environment.status(of: victim)?.workerProcessIdentifier)
            kill(worker, SIGKILL)
            try await Task.sleep(for: .seconds(3))

            #expect(try serviceName(of: victim, in: environment) == nil)
            for spec in [specs[0], specs[2]] {
                let address = try #require(addresses[spec.id])
                #expect(await environment.httpReply(from: address) == "osmates-test-guest \(address)")
            }
            #expect(try environment.status(of: victim)?.state == .failed)
        }
    }
}
