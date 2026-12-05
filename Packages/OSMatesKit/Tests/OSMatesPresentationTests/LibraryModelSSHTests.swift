import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The library's SSH: osmatesd sets ssh up first, then the terminal or VS Code opens (ADR-0056).
extension LibraryModelTests {
    func runSSHMachine(_ name: String = "dev", hostKey seed: UInt8 = 1) async throws -> MachineConfiguration {
        let machine = try await machine(name)
        try await runMachine(machine)
        control.guest[file: "/etc/ssh/ssh_host_ed25519_key.pub"] = Data(FakeSSHKeys.line(seed).utf8)
        return machine
    }

    @Test func aRunningHeadlessMachineOpensATerminal() async throws {
        _ = try await runSSHMachine()
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .running }
        let dev = try #require(item(model, "dev"))
        #expect(dev.isHeadless && dev.canOpenSSH && dev.primaryAction == .openTerminal)

        await model.performPrimaryAction(on: dev)

        #expect(ssh.terminals == ["dev"], "without the include too")
        #expect(service.calls("sshEndpoint") == 1)
        #expect(model.failure == nil && model.pendingSSH == nil)
        running.cancel()
    }

    // VS Code's Remote-SSH reads ~/.ssh/config: it waits for ssh by name, which Settings turns on (ADR-0056).
    @Test func vsCodeWaitsForSSHByName() async throws {
        _ = try await runSSHMachine()
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .running }
        let dev = try #require(item(model, "dev"))

        await model.openSSH(dev, in: .vsCode)
        #expect(ssh.editors.isEmpty && ssh.installs == 0 && service.calls("sshEndpoint") == 0)

        await model.setSSHConfigured(true)
        await model.openSSH(dev, in: .vsCode)

        #expect(ssh.installs == 1 && model.isSSHConfigured)
        #expect(ssh.editors.map(\.host) == ["dev"] && ssh.editors.map(\.home) == ["/home/me"])
        running.cancel()
    }

    @Test func vsCodeOpensOnceTheIncludeIsAddedByHand() async throws {
        _ = try await runSSHMachine()
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .running }
        let dev = try #require(item(model, "dev"))
        await model.openSSH(dev, in: .vsCode)
        #expect(ssh.editors.isEmpty)

        ssh.addByHand()
        await model.openSSH(dev, in: .vsCode)

        #expect(ssh.installs == 0 && ssh.editors.map(\.host) == ["dev"])
        #expect(model.isSSHConfigured && model.sshCommand(of: dev) == "ssh dev")
        running.cancel()
    }

    @Test func anEndpointErrorBecomesAnAlert() async throws {
        _ = try await runSSHMachine()
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .running }
        control.guest.disconnect()

        await model.openSSH(try #require(item(model, "dev")), in: .terminal)

        #expect(model.failure?.action == .ssh && model.failure?.machine == "dev")
        #expect(ssh.terminals.isEmpty)
        running.cancel()
    }

    @Test func aChangedHostKeyIsRenewedOnlyWhenThePersonSaysSo() async throws {
        _ = try await runSSHMachine()
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .running }
        let dev = try #require(item(model, "dev"))
        await model.openSSH(dev, in: .terminal)
        control.guest[file: "/etc/ssh/ssh_host_ed25519_key.pub"] = Data(FakeSSHKeys.line(2).utf8)

        await model.openSSH(dev, in: .terminal)
        let failure = try #require(model.failure)
        #expect(failure.action == .renewHostKey && failure.sshApp == .terminal)
        #expect(ssh.terminals == ["dev"])

        #expect(failure.recoverable(title: "").actions == [.renewHostKey(machine: "dev")])
        _ = await model.perform(.renewHostKey(machine: "dev"), for: failure)
        #expect(ssh.terminals == ["dev", "dev"])
        running.cancel()
    }

    @Test func aStoppedOrPausedMachineAsksNothing() async throws {
        let stopped = try await machine("dev")
        let paused = try await runSSHMachine("web")
        try await supervisor.report(.paused, detail: "the volume is full", for: paused.id)
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "web")?.isPaused == true }

        for name in [stopped.name, paused.name] {
            let entry = try #require(item(model, name))
            #expect(!entry.canOpenSSH)
            await model.openSSH(entry, in: .terminal)
        }
        #expect(item(model, "dev")?.primaryAction == .start)
        #expect(service.calls("sshEndpoint") == 0 && ssh.terminals.isEmpty)
        running.cancel()
    }

    @Test func showsTheAddressSSHDialsAndTheCommand() async throws {
        let dev = try await runSSHMachine()
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .running }
        model.selection = dev.id
        let entry = try #require(item(model, "dev"))

        try await eventually(timeout: .seconds(3)) { model.sshAddress(of: entry) != nil }
        #expect(model.sshAddress(of: entry) == IPv4Address("192.168.64.2"))
        #expect(model.sshCommand(of: entry) == "'/Applications/OSMates.app/Contents/Helpers/osmates' ssh dev")

        await model.setSSHConfigured(true)
        #expect(model.sshCommand(of: entry) == "ssh dev")
        #expect(model.sshQualifiedOnly.isEmpty)
        person.patterns = ["dev*"]
        await model.refreshSSH()
        let refreshed = try #require(item(model, "dev"))
        #expect(model.sshCommand(of: refreshed) == "ssh dev.osmates", "as osmatesd's file serves it")
        #expect(model.sshQualifiedOnly.map(\.name) == ["dev"])
        #expect(model.sshQualifiedOnly.map(\.names) == [SSHNames(hostName: "dev", withheld: .pattern("dev*"))])
        #expect(await store.writtenSSHConfigurations.last?.contains("\nHost dev.osmates\n") == true)
        running.cancel()
    }

    @Test func anIncludeThatCannotBeAddedSaysSoInSettings() async throws {
        _ = try await runSSHMachine()
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .running }
        ssh.setInstallFailure(TestFailure())

        await model.setSSHConfigured(true)

        #expect(model.sshSettingsFailure != nil && model.failure == nil)
        #expect(!model.isSSHConfigured && ssh.installs == 0)
        running.cancel()
    }

    @Test func knowsWhenItMakesTheFile() async throws {
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { model.isLoaded }
        #expect(!model.sshMakesConfigFile)

        ssh.removeFile()
        await model.refreshSSH()

        #expect(model.sshMakesConfigFile)
        running.cancel()
    }
}
