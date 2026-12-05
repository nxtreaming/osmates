import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// The template for agents: the catalog's agent-linux, the newest template made from it, and the seal its set-up boot
// runs (ADR-0162).
@Suite struct AgentTemplateTests {
    static let since = Date(timeIntervalSince1970: 1_800_000_000)

    static func machine(_ name: String, image: String? = AgentTemplate.image, templateSince: Date? = nil)
        -> MachineConfiguration
    {
        MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 1 << 30, diskSize: 8 << 30, network: nil,
            source: image.map { ImageSource(image: $0) }, account: GuestAccount(user: "me"),
            templateSince: templateSince)
    }

    @Test func theCatalogsAgentLinuxIsASmallDebianThatBecomesATemplate() throws {
        let template = try #require(MachineTemplate.named(AgentTemplate.image))
        #expect(template.image == GuestImage.defaultID, "the library's own Debian, from the same cache entry")
        #expect(template.system == .linux && template.engine == .virtualization && template.source == .cloudImage)
        #expect(template.defaults == MachineResources(cpuCount: 2, memorySize: 1 << 30, diskSize: 8 << 30))
        #expect(template.display == nil && template.desktop == nil && template.installer == nil)
        #expect(template.becomesTemplate && !template.takesUserData)
        #expect(
            MachineTemplate.catalog().filter(\.becomesTemplate).map(\.id)
                == [AgentTemplate.image, MachineTemplate.macOSXcodeID])
        #expect(MachineTemplate.named(GuestImage.defaultID)?.becomesTemplate == false)
    }

    @Test func aRequestForItTakesNoUserData() throws {
        let template = try #require(MachineTemplate.named(AgentTemplate.image))
        let host = HostCapacity(
            processorCount: 10, memorySize: 32 << 30,
            virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))
        var request = MachineRequest(template: template, name: "agent-linux")
        #expect(request.problems(template: template, host: host).isEmpty)
        request.userData = try GuestUserData(Data("#cloud-config\n".utf8))
        #expect(request.problems(template: template, host: host).map(\.reason) == [.userDataNotForSystem])
    }

    @Test func takesTheNewestTemplateMadeFromAgentLinux() {
        let older = Self.machine("agent-linux", templateSince: Self.since)
        let newer = Self.machine("my-agents", templateSince: Self.since + 60)
        let machine = Self.machine("agent-linux-run-1")
        let otherTemplate = Self.machine("base", image: GuestImage.defaultID, templateSince: Self.since + 120)
        let imported = Self.machine("imported", image: nil, templateSince: Self.since + 180)

        #expect(AgentTemplate.newest(in: [older, newer, machine, otherTemplate, imported])?.name == "my-agents")
        #expect(AgentTemplate.newest(in: [older, machine])?.name == "agent-linux")
        #expect(AgentTemplate.newest(in: [machine, otherTemplate, imported]) == nil)
        #expect(AgentTemplate.newest(in: [MachineConfiguration]()) == nil)
    }

    @Test func aTemplateMadeFromAMachineOfItIsNotIt() {
        let template = Self.machine("agent-linux", templateSince: Self.since)
        var code = Self.machine("code-osmates", templateSince: Self.since + 60)
        code.origin = MachineOrigin(machine: template.id, name: template.name, templateSince: Self.since)

        #expect(AgentTemplate.newest(in: [template, code])?.name == "agent-linux")
        #expect(AgentTemplate.newest(in: [code]) == nil, "a coding machine's secrets never reach a sandbox")
    }

    @Test func aNewOneIsNamedPastTheNamesInUse() {
        #expect(AgentTemplate.name(avoiding: MachineNameIndex()) == "agent-linux")
        #expect(AgentTemplate.name(avoiding: MachineNameIndex(taken: ["agent-linux"])) == "agent-linux-2")
        #expect(
            AgentTemplate.name(avoiding: MachineNameIndex(taken: ["agent-linux", "agent-linux-2"])) == "agent-linux-3")
        let renamed = MachineNameIndex([.init(.machine(VirtualMachineID()), name: "Agents", hostName: "agent-linux")])
        #expect(AgentTemplate.name(avoiding: renamed) == "agent-linux-2", "a renamed machine keeps its host name")
    }

    @Test func knowsItsCreation() {
        let template = MachineTemplate.named(AgentTemplate.image)
        let ours = MachineCreation(request: MachineRequest(template: template!, name: "agent-linux"))
        let other = MachineCreation(
            request: MachineRequest(
                name: "agent-linux", image: GuestImage.defaultID, cpuCount: 2, memorySize: 1 << 30,
                diskSize: 8 << 30))
        #expect(AgentTemplate.isMaking(ours) && !AgentTemplate.isMaking(other))
    }

    // MARK: - The seal

    @Test func theSealChecksTheAgentThenEmptiesWhatEachMachineTakesOfItsOwn() {
        let script = TemplateSeal.script(user: "me")
        let steps = [
            "systemctl is-enabled osmates-agent.service > /dev/null 2>&1 || fail agent $?",
            "[ -x /usr/local/bin/osmates-agent ] || fail agent 1",
            "id -u 'me' > /dev/null 2>&1 || fail account $?",
            "truncate -s 0 /etc/machine-id || fail machine-id $?",
            "rm -f /var/lib/systemd/random-seed /var/lib/systemd/credential.secret || fail random-seed $?",
            "rm -f \"$0\"",
            "say sealed",
        ]
        var rest = Substring(script)
        for step in steps {
            let found = rest.range(of: step)
            #expect(found != nil, "\(step) is missing or out of order")
            if let found { rest = rest[found.upperBound...] }
        }
        #expect(script.hasPrefix("#!/bin/sh\n"))
        #expect(!script.contains("ssh_host"), "each clone's new instance replaces the host keys")
        #expect(!script.contains("uninitialized"), "an empty machine ID is no first boot")
        #expect(script.contains("printf '\\nOSMATES-TEMPLATE %s\\n' \"$*\" > \"$console\""))
    }

    @Test func quotesTheAccountForTheShell() {
        #expect(TemplateSeal.script(user: "o'brien").contains("id -u 'o'\\''brien'"))
    }

    @Test func readsTheSealFromTheConsole() {
        #expect(TemplateSealReport.read("") == TemplateSealReport())
        #expect(
            TemplateSealReport.read("Debian GNU/Linux 13 agent-linux hvc0\r\n\nOSMATES-TEMPLATE sealed\r\n")
                == TemplateSealReport(sealed: true))
        #expect(
            TemplateSealReport.read("OSMATES-TEMPLATE failed machine-id: exit 1\n").failure == "machine-id: exit 1")
        #expect(TemplateSealReport.read("OSMATES-TEMPLATE failed\n").failure == "")
        // Only whole lines that begin with the prefix count, and a failure's words stay printable ASCII and bounded.
        #expect(TemplateSealReport.read("echo OSMATES-TEMPLATE sealed\n") == TemplateSealReport())
        #expect(TemplateSealReport.read("OSMATES-TEMPLATE sealed now\n") == TemplateSealReport())
        #expect(TemplateSealReport.read("OSMATES-TEMPLATE failed \u{1b}[31mred\n").failure == nil)
        let long = String(repeating: "x", count: 500)
        #expect(
            TemplateSealReport.read("OSMATES-TEMPLATE failed \(long)\n").failure?.count
                == DesktopSetUpReport.failureLimit)
    }

    @Test func aFailureAfterTheSealIsStillAFailure() {
        let report = TemplateSealReport.read("OSMATES-TEMPLATE sealed\nOSMATES-TEMPLATE failed agent: exit 3\n")
        #expect(report.sealed && report.failure == "agent: exit 3")
    }
}

extension CloudInitSeedTests {
    @Test func sealsOnlyATemplatesSetUp() throws {
        var sealing = seed
        sealing.sealsTemplate = true

        let files = Self.writtenFiles(sealing.userData)
        #expect(files.last?.path == "/usr/local/lib/osmates/template-seal" && files.last?.permissions == "0755")
        // Each clone's link comes up without duplicate address detection, so networkd configures it at the DHCP answer.
        let sysctl = try #require(files.dropLast().last)
        #expect(sysctl.path == "/etc/sysctl.d/60-osmates-template.conf" && sysctl.permissions == "0644")
        #expect(sealing.userData.contains("    content: \"net.ipv6.conf.en*.accept_dad = 0\\n\"\n"))
        #expect(!seed.userData.contains("accept_dad"), "only the template and its clones")
        #expect(
            sealing.userData.hasSuffix(
                """
                runcmd:
                  - ["/usr/local/lib/osmates/template-seal"]
                power_state:
                  mode: "poweroff"
                  condition: true

                """))
        #expect(!seed.userData.contains("runcmd") && !seed.userData.contains("power_state"))
        #expect(!seed.userData.contains("template-seal"))
    }
}
