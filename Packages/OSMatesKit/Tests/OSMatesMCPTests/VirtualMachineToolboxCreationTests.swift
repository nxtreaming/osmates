import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_create takes the templates' defaults, hands files over and resumes; creations show in vm_list and go with
// vm_delete (ADR-0047).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxCreationTests {
    let store = FakeMachineStore()
    let harness: Harness

    init() {
        harness = Harness(store: store)
    }

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    // The request's code and kind, before the job as in it (ADR-0130 point 7).
    func expectRefused(_ result: JSONValue, sourceLocation: SourceLocation = #_sourceLocation) {
        let error = result["structuredContent"]?["error"]
        #expect(error?["code"] == "machineRequestRefused", "\(text(result))", sourceLocation: sourceLocation)
        #expect(error?["kind"] == "wrongInput", "\(text(result))", sourceLocation: sourceLocation)
    }

    func interrupted(_ name: String = "dev") async -> MachineCreation {
        let creation = MachineCreation(
            request: MachineRequest(template: MachineTemplate.named("debian-13")!, name: name))
        await store.record(creation)
        return creation
    }

    @Test func vmCreateUsesTheTemplatesDefaults() async throws {
        let result = try await harness.callTool("vm_create", ["name": "dev", "wait_seconds": 10])

        let machine = try #require(await store.configurations.values.first)
        #expect(machine.cpuCount == 4 && machine.memorySize == 4 << 30 && machine.diskSize == 32 << 30)
        #expect(machine.display == nil && machine.clipboard == .off)
        #expect(result["isError"] != true, "\(text(result))")
    }

    // macOS 27 opens no web page with fewer than 4 CPUs: the template's 4 without cpus, and the agent's fewer as given.
    @Test func vmCreateGivesMacOSFourCPUsUnlessItNamesThem() async throws {
        for (name, cpus, expected) in [("mac", nil, 4), ("small", 2, 2)] as [(String, Int?, Int)] {
            var arguments: [String: JSONValue] = ["name": .string(name), "image": "macos", "password": "secret"]
            arguments["wait_seconds"] = 0
            arguments["cpus"] = cpus.map { .number(Double($0)) }
            let result = try await harness.callTool("vm_create", .object(arguments))
            #expect(result["isError"] != true, "\(text(result))")
            try await eventually(every: .milliseconds(10)) {
                await store.records.values.contains { $0.request.name == name }
            }
            let creation = try #require(await store.records.values.first { $0.request.name == name })
            #expect(creation.request.cpuCount == expected, "\(name)")
        }
    }

    @Test func vmCreateRefusesTheRequestBeforeTheJob() async throws {
        let image = FileManager.default.temporaryDirectory.appending(path: "osmates-\(UUID().uuidString).qcow2")
        try Data("qcow2".utf8).write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }
        let least = ResourceLimits(of: .linuxImage, host: .fake)
        let refusals: [(JSONValue, MachineRequestProblem)] = [
            (
                ["name": "box", "image": .string(image.path), "cpus": 0],
                .init(.cpuCount, .tooFewCPUs(minimum: least.cpuCounts.lowerBound))
            ),
            (["name": "Box/1"], .init(.name, .name(.separator))),
            (
                ["name": "box", "image": .string(image.path), "memory_gib": -1],
                .init(.memorySize, .tooLittleMemory(minimum: least.memorySizes.lowerBound))
            ),
            (
                ["name": "box", "display": ["width": 1920, "height": 1080, "scale": 3]],
                .init(.display, .display(.unsupportedScale(3)))
            ),
        ]

        for (arguments, problem) in refusals {
            let result = try await harness.callTool("vm_create", arguments)
            #expect(result["isError"] == true)
            #expect(text(result) == problem.description)
            expectRefused(result)
        }
        #expect(try await harness.jobs.jobs().isEmpty)
        #expect(await store.records.isEmpty)
    }

    @Test func vmCreateHandsTheInstallationMedia() async throws {
        let media = FileManager.default.temporaryDirectory.appending(path: "osmates-\(UUID().uuidString).iso")
        try Data("ISO".utf8).write(to: media)
        defer { try? FileManager.default.removeItem(at: media) }

        _ = try await harness.callTool(
            "vm_create",
            [
                "name": "win", "image": "windows", "password": "secret", "installation_media": .string(media.path),
                "wait_seconds": 0,
            ])

        try await eventually(every: .milliseconds(10)) { await !store.received.isEmpty }
        #expect(await store.received.values.first == Data("ISO".utf8))
        let creation = try #require(await store.records.values.first)
        #expect(creation.installationFile?.name == media.lastPathComponent)
        #expect(creation.request.memorySize == 8 << 30 && creation.request.diskSize == 64 << 30)
        try await harness.supervisor.deleteMachine(named: "win")
    }

    // The ISO's editions and the Mac's region, keyboards and zone, chosen otherwise; an agent's machine types on US
    // unless it names keyboards (ADR-0115).
    @Test func vmCreateTakesWindowsChoices() async throws {
        let media = FileManager.default.temporaryDirectory.appending(path: "osmates-\(UUID().uuidString).iso")
        try Data("ISO".utf8).write(to: media)
        defer { try? FileManager.default.removeItem(at: media) }

        _ = try await harness.callTool(
            "vm_create",
            [
                "name": "win", "image": "windows", "password": "secret", "installation_media": .string(media.path),
                "edition": "education", "region": "en-DE", "keyboard": "0000040C,00000409",
                "time_zone": "Europe/Berlin", "wait_seconds": 0,
            ])

        try await eventually(every: .milliseconds(10)) { await !store.records.isEmpty }
        let setup = try #require(await store.records.values.first?.windowsSetup)
        #expect(setup.edition == "Education" && setup.upgradeKey == "NW6C2-QMPVW-D7KKK-3GKT6-VCFB2")
        #expect(setup.region == "en-DE" && setup.keyboards == ["0409:0000040C", "0409:00000409"])
        #expect(setup.timeZone == "W. Europe Standard Time")
        try await harness.supervisor.deleteMachine(named: "win")
    }

    // A macOS machine's set-up takes the values given and the Mac's for the others (ADR-0125), and so does a Linux
    // machine's cloud-init; Omarchy's installer takes none (ADR-0165).
    @Test func vmCreateTakesTheLocale() async throws {
        _ = try await harness.callTool(
            "vm_create",
            [
                "name": "mac", "image": "macos", "password": "secret", "language": "en-US,en-GB", "region": "GB",
                "keyboard": "Dvorak", "wait_seconds": 0,
            ])
        try await eventually(every: .milliseconds(10)) { await !store.records.isEmpty }
        let creation = try #require(await store.records.values.first)
        #expect(
            creation.request.locale
                == LocaleChoices(languages: ["en-US", "en-GB"], region: "GB", keyboards: ["Dvorak"]))
        #expect(creation.macOSLocale?.locale == "en_GB" && creation.macOSLocale?.timeZone == "Asia/Ho_Chi_Minh")
        #expect(creation.macOSLocale?.keyboardLayouts == ["com.apple.keylayout.Dvorak"])
        try await harness.supervisor.deleteMachine(named: "mac")

        let created = try await harness.callTool(
            "vm_create",
            [
                "name": "dev", "image": "debian-13", "language": "de", "keyboard": "de,us(dvorak)",
                "time_zone": "Europe/Berlin", "wait_seconds": 10,
            ])
        #expect(created["isError"] != true, "\(text(created))")
        let linux = try #require(await store.configurations.values.first { $0.name == "dev" })
        #expect(
            linux.source?.linuxLocale
                == LinuxLocale(locale: "de_DE.UTF-8", timeZone: "Europe/Berlin", keyboards: ["de", "us(dvorak)"]))
        let omarchy = try await harness.callTool(
            "vm_create",
            [
                "name": "arch", "image": "omarchy", "password": "arch-secret", "time_zone": "Europe/Berlin",
                "wait_seconds": 10,
            ])
        #expect(omarchy["isError"] == true)
        #expect(text(omarchy).contains("that OSMates sets up from an image"), "\(text(omarchy))")
        expectRefused(omarchy)
        let colemak = try await harness.callTool(
            "vm_create", ["name": "dev2", "image": "debian-13", "keyboard": "us(colemak)", "wait_seconds": 10])
        #expect(colemak["isError"] == true && text(colemak).contains("us(colemak)"), "\(text(colemak))")
        expectRefused(colemak)
        let unknown = try await harness.callTool(
            "vm_create", ["name": "mac2", "image": "macos", "password": "secret", "time_zone": "Mars/Base"])
        #expect(unknown["isError"] == true && text(unknown).contains("Mars/Base"), "\(text(unknown))")
        expectRefused(unknown)
    }

    // A key for an edition reached by an upgrade goes in Settings once Windows runs; nothing is recorded.
    // A Linux desktop needs a password, which goes to the guest as a hash and to the Keychain never (ADR-0215).
    @Test func vmCreateTakesALinuxPassword() async throws {
        let refused = try await harness.callTool(
            "vm_create", ["name": "desk", "image": "debian-13-desktop", "wait_seconds": 10])
        #expect(refused["isError"] == true)
        #expect(text(refused) == MachineRequestProblem(.password, .passwordRequired).description, "\(text(refused))")
        expectRefused(refused)

        _ = try await harness.callTool("vm_create", ["name": "srv", "password": "s3cret", "wait_seconds": 10])
        let machine = try #require(await store.configurations.values.first { $0.name == "srv" })
        #expect(machine.account.hasPassword == true && machine.seedHoldsPassword == true)
        #expect(await store.seeds[machine.id]?.password?.cryptHash?.hasPrefix("$6$rounds=500000$") == true)
        #expect(await store.passwordHashes[machine.id] == nil)
    }

    @Test func vmCreateRefusesAProductKeyForAnUpgrade() async throws {
        let media = FileManager.default.temporaryDirectory.appending(path: "osmates-\(UUID().uuidString).iso")
        try Data("ISO".utf8).write(to: media)
        defer { try? FileManager.default.removeItem(at: media) }

        let result = try await harness.callTool(
            "vm_create",
            [
                "name": "win", "image": "windows", "password": "secret", "installation_media": .string(media.path),
                "edition": "enterprise", "product_key": "ABCDE-FGHIJ-KLMNO-PQRST-UVWXY", "wait_seconds": 10,
            ])

        #expect(result["isError"] == true)
        #expect(text(result).contains("Settings > System > Activation"), "\(text(result))")
        #expect(await store.records.isEmpty)
    }

    @Test func vmCreateResumesACreation() async throws {
        let creation = await interrupted()

        let result = try await harness.callTool("vm_create", ["name": "dev", "resume": true, "wait_seconds": 10])

        #expect(result["isError"] != true, "\(text(result))")
        #expect(await store.configurations[creation.id]?.name == "dev")
        #expect(try await harness.supervisor.creations().isEmpty)
    }

    // ADR-0233: osmatesd starts the machine once it is made, and the result says so instead of asking for vm_start.
    @Test func vmCreateStartsTheMachineOnceMade() async throws {
        let result = try await harness.callTool("vm_create", ["name": "dev", "start": true, "wait_seconds": 10])

        #expect(result["isError"] != true, "\(text(result))")
        let record = try #require(await store.configurations.values.first)
        let status = try #require(try await harness.supervisor.virtualMachines().first { $0.id == record.id })
        #expect(status.state == .starting)
        #expect(text(result).hasSuffix("It is starting; vm_info shows when it runs."), "\(text(result))")
        #expect(!text(result).contains("vm_start"))
    }

    @Test func vmCreateTakesTheStartOnlyForANewCreation() async throws {
        _ = await interrupted()

        let resume = try await harness.callTool("vm_create", ["name": "dev", "resume": true, "start": true])

        #expect(resume["isError"] == true && text(resume).contains("leave start out"), "\(text(resume))")
    }

    @Test func vmDeleteDeletesACreation() async throws {
        _ = await interrupted()

        let result = try await harness.callTool("vm_delete", ["vm": "dev"])

        #expect(text(result) == "Stopped creating dev and deleted what it had made.")
        #expect(try await harness.supervisor.creations().isEmpty)
    }

    // A delete that waits for a stop runs as a job, so the call answers within its wait (ADR-0031, ADR-0060).
    @Test func vmDeleteWaitsForAStopUnderWayAsAJob() async throws {
        let supervisor = harness.supervisor
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 99, control: FakeMachineControl())
        try await supervisor.report(.running, detail: nil, for: machine.id)
        try await supervisor.stop(machine.id, force: false)

        let pending = try await harness.callTool("vm_delete", ["vm": "dev", "wait_seconds": 0])
        let job = try #require(pending["structuredContent"]?["job"]?.stringValue)

        #expect(text(pending).contains("(Delete dev) is still running"), "\(text(pending))")
        #expect(await store.configurations[machine.id] != nil)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        let finished = try await harness.callTool("job_status", ["job": .string(job), "wait_seconds": 30])
        #expect(text(finished) == "Deleted dev and its disk and snapshots.", "\(text(finished))")
        #expect(await store.configurations[machine.id] == nil)
    }

    @Test func vmListListsCreations() async throws {
        let creation = await interrupted()

        let result = try await harness.callTool("vm_list", [:])

        #expect(result["structuredContent"]?["creations"]?.arrayValue?.count == 1)
        #expect(text(result).contains("dev (\(creation.id)): interrupted"))
        #expect(text(result).contains("resume"))
    }
}
