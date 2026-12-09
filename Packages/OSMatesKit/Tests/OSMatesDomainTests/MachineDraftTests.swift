import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A draft is checked against the catalog the creator offers and this Mac's limits before the form takes it (ADR-0201).
struct MachineDraftTests {
    let catalog = MachineTemplate.catalog()
    // 10 processors and 32 GiB, Virtualization.framework up to 28 GiB.
    let host = HostCapacity.fake

    func draft(
        _ system: GuestOperatingSystem = .linux, _ image: String = "debian-13", cpus: Int = 4, memory: UInt64 = 4 << 30,
        disk: UInt64 = 32 << 30
    ) -> MachineDraft {
        MachineDraft(system: system, image: image, cpuCount: cpus, memorySize: memory, diskSize: disk)
    }

    @Test func aDraftWithinTheLimitsIsTakenAsItIs() throws {
        let fitted = try draft().fitted(to: catalog, host: host)
        #expect(fitted.template.id == "debian-13")
        #expect(fitted.adjustments.isEmpty)
        #expect(fitted.draft == draft())
    }

    @Test func onlyTheCreatorsOwnImagesAreTaken() {
        for image in ["kali", MachineTemplate.agentLinuxID, MachineTemplate.macOSXcodeID, "windows-import", ""] {
            #expect(throws: MachineDraft.Refusal.unknownImage(image)) {
                try draft(.linux, image).fitted(to: catalog, host: host)
            }
        }
        #expect(throws: MachineDraft.Refusal.systemMismatch(image: "windows", system: .linux)) {
            try draft(.linux, "windows").fitted(to: catalog, host: host)
        }
        #expect(MachineDraft.offers(MachineTemplate.windows) && !MachineDraft.offers(MachineTemplate.macOSXcode))
    }

    @Test func resourcesFitTheMacAndTheSystem() throws {
        let fitted = try draft(cpus: 64, memory: 64 << 30, disk: 10 << 40).fitted(to: catalog, host: host)
        #expect(fitted.draft.cpuCount == 10)
        // The framework's 28 GiB, which also leaves the Mac its 4 GiB.
        #expect(fitted.draft.memorySize == 28 << 30)
        #expect(fitted.draft.diskSize == MachineConfiguration.maximumDiskSize)
        #expect(
            fitted.adjustments == [
                .cpuCount(asked: 64, given: 10), .memorySize(asked: 64 << 30, given: 28 << 30),
                .diskSize(asked: 10 << 40, given: MachineConfiguration.maximumDiskSize),
            ])

        let small = try draft(.linux, "fedora-44", cpus: 0, disk: 2 << 30).fitted(to: catalog, host: host)
        #expect(small.draft.cpuCount == 1 && small.draft.diskSize == 5 << 30)

        let windows = try draft(.windows, "windows", cpus: 2, memory: 2 << 30, disk: 64 << 30).fitted(
            to: catalog, host: host)
        #expect(windows.draft.cpuCount == WindowsInstallation.minimumCPUCount)
        #expect(windows.draft.memorySize == WindowsInstallation.minimumMemorySize)
    }

    // macOS 27 opens no web page with fewer than 4; the form still takes fewer from the person.
    @Test func aMacOSDraftGetsAtLeastItsTemplatesFourCPUs() throws {
        let small = try draft(.macOS, "macos", cpus: 2, memory: 8 << 30, disk: 64 << 30).fitted(to: catalog, host: host)
        #expect(small.draft.cpuCount == 4 && small.adjustments == [.cpuCount(asked: 2, given: 4)])
        let three = try draft(.macOS, "macos", cpus: 3, memory: 8 << 30, disk: 64 << 30).fitted(to: catalog, host: host)
        #expect(three.draft.cpuCount == 4)
        let six = try draft(.macOS, "macos", cpus: 6, memory: 8 << 30, disk: 64 << 30).fitted(to: catalog, host: host)
        #expect(six.draft.cpuCount == 6 && six.adjustments.isEmpty)
        #expect(MachineDraft.cpuCounts(of: .macOS, within: ResourceLimits(of: .macOS, host: host)) == 4...10)

        let linux = try draft(cpus: 2).fitted(to: catalog, host: host)
        #expect(linux.draft.cpuCount == 2 && linux.adjustments.isEmpty)
    }

    // The engine's limit is the Mac's 32 GiB; the draft still leaves the Mac its 4 GiB.
    @Test func memoryLeavesTheMacItsOwn() throws {
        var hypervisor = draft(memory: 31 << 30)
        hypervisor.engine = .hypervisor
        let fitted = try hypervisor.fitted(to: catalog, host: host)
        #expect(fitted.draft.engine == .hypervisor)
        #expect(fitted.draft.memorySize == 28 << 30)

        let tight = HostCapacity(
            processorCount: 4, memorySize: 8 << 30,
            virtualization: EngineLimits(cpuCounts: 1...4, memorySizes: (128 << 20)...(8 << 30)))
        let windows = try draft(.windows, "windows", memory: 8 << 30, disk: 64 << 30).fitted(to: catalog, host: tight)
        // Windows needs 4 GiB, which is all the room the Mac keeps for a machine.
        #expect(windows.draft.memorySize == 4 << 30)
    }

    @Test func anEngineTheImageLacksKeepsItsOwn() throws {
        var server = draft(.linux, MachineTemplate.ubuntuServerISOID)
        server.engine = .hypervisor
        let fitted = try server.fitted(to: catalog, host: host)
        #expect(fitted.draft.engine == nil && fitted.adjustments == [.engine(.hypervisor)])

        var desktop = draft(.linux, "debian-13-desktop")
        desktop.engine = .hypervisor
        #expect(try desktop.fitted(to: catalog, host: host).draft.engine == nil, "a desktop's own engine")
        desktop.engine = .virtualization
        #expect(try desktop.fitted(to: catalog, host: host).draft.engine == .virtualization)

        var windows = draft(.windows, "windows", memory: 8 << 30, disk: 64 << 30)
        windows.engine = .hypervisor
        let own = try windows.fitted(to: catalog, host: host)
        #expect(own.draft.engine == nil && own.adjustments.isEmpty)
    }

    @Test func threeDIsKeptOnlyWhereTheImageDrawsIt() throws {
        var server = draft()
        server.acceleratedGraphics = true
        let fitted = try server.fitted(to: catalog, host: host)
        #expect(fitted.draft.acceleratedGraphics == nil && fitted.adjustments == [.noAcceleratedGraphics])

        var desktop = draft(.linux, "debian-13-desktop")
        desktop.acceleratedGraphics = true
        #expect(try desktop.fitted(to: catalog, host: host).draft.acceleratedGraphics == true)

        var windows = draft(.windows, "windows", memory: 8 << 30, disk: 64 << 30)
        windows.acceleratedGraphics = true
        #expect(try windows.fitted(to: catalog, host: host).adjustments == [.noAcceleratedGraphics])
    }

    // "A Linux desktop with 3D" on macOS 26.4 drafts the desktop on its engine, which has 3D there (ADR-0223).
    @Test func aDesktopWithThreeDOnTheFloor() throws {
        var floor = host
        floor.macOS = .floor
        var desktop = draft(.linux, "debian-13-desktop")
        desktop.acceleratedGraphics = true
        let fitted = try desktop.fitted(to: catalog, host: floor)
        #expect(fitted.draft.engine == nil && fitted.draft.acceleratedGraphics == true && fitted.adjustments.isEmpty)
        desktop.engine = .virtualization
        let framework = try desktop.fitted(to: catalog, host: floor)
        #expect(framework.draft.acceleratedGraphics == nil && framework.adjustments == [.noAcceleratedGraphics])
    }

    @Test func presetsGoWithAnAllowlistOnly() throws {
        let packages = try EgressRule(destination: .preset(.packages))
        let github = try EgressRule(destination: .preset(.github))
        var open = draft()
        open.egress = EgressPolicy(mode: .open, rules: [packages])
        #expect(try open.fitted(to: catalog, host: host).draft.egress == .open)

        var allowlist = draft()
        allowlist.egress = EgressPolicy(mode: .allowlist, rules: [packages, try EgressRule("example.com"), github])
        #expect(
            try allowlist.fitted(to: catalog, host: host).draft.egress
                == EgressPolicy(mode: .allowlist, rules: [packages, github]))
    }

    @Test func sharesAreNamesAMachineTakes() throws {
        var shared = draft()
        shared.shares = [
            ShareSuggestion(name: " Builds ", purpose: "Installer\nbuilds"), ShareSuggestion(name: "builds"),
            ShareSuggestion(name: "CON"), ShareSuggestion(name: "Logs", readOnly: true), ShareSuggestion(name: "A"),
            ShareSuggestion(name: "B"), ShareSuggestion(name: "C"),
        ]
        let fitted = try shared.fitted(to: catalog, host: host)
        #expect(fitted.draft.shares.map(\.name) == ["Builds", "Logs", "A", "B"])
        #expect(fitted.draft.shares.first?.purpose == "Installer builds")
        #expect(fitted.draft.shares[1].readOnly)
        #expect(fitted.adjustments == [.share("builds"), .share("CON"), .share("C")])
    }

    @Test func theNoteIsOneShortLineOfVisibleText() throws {
        var noted = draft()
        noted.note = "A server\u{202E} for\n\ttests.\u{0007}"
        #expect(try noted.fitted(to: catalog, host: host).draft.note == "A server for tests.")

        noted.note = String(repeating: "word ", count: 200)
        let note = try noted.fitted(to: catalog, host: host).draft.note
        #expect(note.count == MachineDraft.maximumNoteLength && note.hasSuffix("…"))
    }

    // Shares at creation follow the rule a machine's shares follow (ADR-0043).
    @Test func aRequestsSharesAreChecked() throws {
        let debian = try #require(MachineTemplate.named("debian-13"))
        var request = MachineRequest(template: debian, name: "builds")
        request.shares = [
            SharedFolder(name: "Code", folder: URL(filePath: "/Users/me/Code")),
            SharedFolder(name: "Project", folder: URL(filePath: "/Users/me/Code/project")),
        ]
        let problems = request.problems(template: debian, host: host)
        #expect(problems.map(\.field) == [.shares])
        #expect(problems.first?.description.contains("overlap") == true)

        request.shares = [SharedFolder(name: "Code", folder: URL(filePath: "/Users/me/Code"))]
        #expect(request.problems(template: debian, host: host).isEmpty)
    }
}
