import Foundation
import OSMatesDomain
import Testing

// Spike S2: one worker app instance per machine. Report: docs/spikes/2026-10-06-s2-multi-instance-worker.md.
// Decision: ADR-0009.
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

        // `vm start` of a spec returns once the worker is launched; osmatesd knows its process once it checks in.
        func checkedInWorker(of spec: VirtualMachineSpec, in environment: IntegrationEnvironment) async throws -> Int32?
        {
            var worker: Int32?
            _ = try await environment.eventually {
                worker = try environment.status(of: spec)?.workerProcessIdentifier
                return worker != nil
            }
            return worker
        }

        // The name of the Virtualization service that runs `spec`, as LaunchServices lists it.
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

        @Test(.timeLimit(.minutes(2))) func aMachinesNameIsOnItsServiceAndOSMatesOnItsWorker() async throws {
            let environment = try #require(environment)
            let machine = try environment.makeMachine(named: "s2-label")
            defer { environment.stop(machine.spec) }
            try environment.start(machine)

            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try serviceName(of: machine.spec, in: environment) != nil
                }, "No Virtualization service for \(machine.spec.name)")

            // ADR-0009: the Dock and the app switcher show the bundle's name for every worker, not the machine's.
            let worker = try #require(
                try await checkedInWorker(of: machine.spec, in: environment),
                "\(machine.spec.name)'s worker did not check in")
            #expect(try displayName(ofProcess: worker, in: environment) == "OSMates")
        }

        @Test(.timeLimit(.minutes(3))) func killingAWorkerFailsItsMachine() async throws {
            let environment = try #require(environment)
            let machine = try environment.makeMachine(named: "s2-killed")
            defer { environment.stop(machine.spec) }
            try environment.start(machine)
            let worker = try #require(
                try await checkedInWorker(of: machine.spec, in: environment),
                "\(machine.spec.name)'s worker did not check in")
            try #require(
                try await environment.waitForConsole(machine.spec, containing: "OSMATES-TEST-GUEST ready") != nil,
                "\(machine.spec.name)'s guest did not boot")
            try #require(
                try await environment.eventually(timeout: .seconds(30)) {
                    try serviceName(of: machine.spec, in: environment) != nil
                }, "No Virtualization service for \(machine.spec.name)")

            kill(worker, SIGKILL)

            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try serviceName(of: machine.spec, in: environment) == nil
                }, "\(machine.spec.name)'s Virtualization service outlived its worker")
            var status: VirtualMachineStatus?
            let failed = try await environment.eventually(timeout: .seconds(30)) {
                status = try environment.status(of: machine.spec)
                return status?.state == .failed
            }
            #expect(failed, "osmatesd shows \(machine.spec.name) \(status?.state.rawValue ?? "unlisted")")
            #expect(status?.detail == "The worker exited without reporting a final state.")
        }

        @Test(
            .timeLimit(.minutes(2)),
            .requiresTwoGuests("Its check is that machines run side by side, each in a worker of its own"))
        func eachMachineRunsInAWorkerOfItsOwn() async throws {
            let environment = try #require(environment)
            let specs = try startMachines(["s2-alpha", "s2-beta"], in: environment)
            defer { specs.forEach(environment.stop) }

            var workers: [Int32] = []
            for spec in specs {
                workers.append(
                    try #require(
                        try await checkedInWorker(of: spec, in: environment), "\(spec.name)'s worker did not check in"))
            }
            #expect(Set(workers).count == specs.count, "Workers: \(workers)")
        }

        @Test(
            .timeLimit(.minutes(5)),
            .requiresTwoGuests("Its check is that the other machine keeps running when one worker is killed"))
        func killingOneWorkerLeavesTheOtherMachineRunning() async throws {
            let environment = try #require(environment)
            let specs = try startMachines(["s2-keep", "s2-victim"], in: environment)
            defer { specs.forEach(environment.stop) }
            let (kept, victim) = (specs[0], specs[1])
            let address = try #require(try await environment.guestAddress(of: kept))
            // The victim's guest is up before its worker goes.
            _ = try await environment.guestAddress(of: victim)

            let worker = try #require(try environment.status(of: victim)?.workerProcessIdentifier)
            kill(worker, SIGKILL)
            // What osmatesd makes of the victim is `killingAWorkerFailsItsMachine`'s check.
            try #require(
                try await environment.eventually(timeout: .seconds(30)) {
                    try serviceName(of: victim, in: environment) == nil
                }, "\(victim.name)'s Virtualization service outlived its worker")

            #expect(await environment.httpReply(from: address) == "osmates-test-guest \(address)")
            #expect(try environment.status(of: kept)?.state == .running)
        }
    }
}
