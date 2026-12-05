import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

extension MachineCreatorModelTests {
    @Test func aKeyIsOneRowHoweverOftenItIsAdded() async throws {
        let model = MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: []),
            defaultUser: "me",
            availableKeys: ["ssh-ed25519 AAAA me@mac", "ssh-ed25519 AAAA me@mac", "not a key at all\nreally"])
        try choose("debian-13", in: model)
        #expect(model.keyChoices.map(\.label) == ["me@mac"])
        #expect(model.authorizedKeys == ["ssh-ed25519 AAAA me@mac"])

        let added = try #require(model.addKey("ssh-ed25519 BBBB me@laptop\n"))
        model.addKey("ssh-ed25519 BBBB me@laptop")
        model.addKey("ssh-ed25519 AAAA the same key, another comment")
        #expect(model.keyChoices.map(\.label) == ["me@mac", "me@laptop"])
        #expect(model.authorizedKeys == ["ssh-ed25519 AAAA me@mac", "ssh-ed25519 BBBB me@laptop"])
        #expect(model.addKey("") == nil && model.addKey("ssh-ed25519") == nil)

        model.choose(key: added.id, false)
        #expect(model.request?.authorizedKeys == ["ssh-ed25519 AAAA me@mac"])
        model.addKey("ssh-ed25519 BBBB me@laptop")
        #expect(model.chosenKeys.contains(added.id) && model.keyChoices.count == 2)
        try choose("macos", in: model)
        #expect(model.authorizedKeys.isEmpty && model.request?.authorizedKeys == [])
    }

    // A line reads as sshd reads authorized_keys, so options belong to the key and a tab parts fields.
    @Test func optionsAndTabsReadAsSSHDReadsThem() async throws {
        let model = MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: []),
            defaultUser: "me")
        try choose("debian-13", in: model)
        let one = try #require(FakeSSHKeys.line(1).split(separator: " ").dropFirst().first)
        let two = try #require(FakeSSHKeys.line(2).split(separator: " ").dropFirst().first)

        let lines = [
            "no-port-forwarding ssh-ed25519 \(one) me@mac", "no-port-forwarding ssh-ed25519 \(two) me@laptop",
            "ssh-ed25519 \(one) me@mac", "from=\"10.0.0.0/8\" ssh-ed25519 \(one) me@mac",
            "command=\"echo \\\"a b\\\"\",no-pty\tssh-ed25519 \(two) me@laptop", "ssh-ed25519\t\(two)",
        ]
        for line in lines {
            try #require(model.addKey(line) != nil, "\(line)")
        }
        for duplicate in [
            "ssh-ed25519\t\(one) \t me@mac", "ssh-ed25519 \(one)\tanother comment", "ssh-ed25519 \(two) me@laptop",
            "no-port-forwarding\tssh-ed25519 \(two)",
        ] {
            model.addKey(duplicate)
        }

        #expect(
            model.keyChoices.map(\.label) == [
                "me@mac", "me@laptop", "me@mac", "me@mac", "me@laptop", "ssh-ed25519",
            ])
        #expect(
            model.keyChoices.map(\.options) == [
                "no-port-forwarding", "no-port-forwarding", nil, "from=\"10.0.0.0/8\"",
                "command=\"echo \\\"a b\\\"\",no-pty", nil,
            ])
        #expect(model.request?.authorizedKeys == lines)
        for refused in [
            "command=\"echo ssh-ed25519 \(one)", "no-pty ssh-ed25519", "no-pty", "ssh-ed25519 not-base64 me@mac",
        ] {
            #expect(model.addKey(refused) == nil, "\(refused)")
        }
    }

    // A password typed for one machine is not sent with the next one chosen.
    @Test func anotherImportSourceClearsThePassword() async throws {
        let (model, _) = try await importModel(.sample())
        try choose(MachineTemplate.importID, in: model)
        await model.chooseImport(try source(), at: URL(filePath: "/Users/me/VMs/Windows 11"))
        model.password = "for the first"
        model.passwordConfirmation = "for the first"

        await model.chooseImport(try source(), at: URL(filePath: "/Users/me/VMs/Windows 11 copy"))

        #expect(model.password.isEmpty && model.passwordConfirmation.isEmpty)
        #expect(model.request?.password == nil && model.importSurvey != nil)
    }

    // While Create waits for osmatesd, nothing on the form changes, so the job that starts is the form shown.
    @Test func theFormStaysWhileCreateWaits() async throws {
        let starts = HeldJobStarts(jobs)
        let model = MachineCreatorModel(
            service: service, jobs: starts, templates: try await supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: []),
            defaultUser: "me", timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(10)))
        try choose("debian-13", in: model)
        try await eventually(timeout: .seconds(3)) { model.canCreate }

        let creating = Task { await model.create() }
        try await eventually(timeout: .seconds(3)) { await starts.waiting == 1 }
        model.back()
        try choose("macos", in: model)
        await model.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "late.iso"))
        await model.chooseImport(try source(), at: nil)
        #expect(model.isCreating && model.step == .configure && model.choice?.id == "debian-13")
        #expect(model.installationFile == nil && model.importSource == nil && !model.canCreate)
        await starts.release(failing: TestFailure())

        #expect(await creating.value == nil)
        #expect(!model.isCreating && model.failure is TestFailure)
        model.back()
        #expect(model.step == .chooseSystem)
    }

    // The library's names come in while the form is open.
    @Test func aNameTakenElsewhereIsRefusedAtOnce() async throws {
        let model = try await makeModel()
        try choose("debian-13", in: model)
        model.name = "web"
        try await eventually(timeout: .seconds(3)) { model.canCreate }

        model.taken = MachineNameIndex(taken: ["web"])

        #expect(model.problems(for: .name) == [MachineRequestProblem(.name, .nameTaken("web"))] && !model.canCreate)
        model.taken = MachineNameIndex(taken: [])
        #expect(model.problems.isEmpty && model.canCreate)
    }

    // An estimate of another disk or file does not enable Create.
    @Test func createWaitsForAnEstimateOfTheFormAsItIs() async throws {
        let model = try await makeModel()
        try choose("debian-13", in: model)
        try await eventually(timeout: .seconds(3)) { model.canCreate }
        #expect(model.isEstimateCurrent)

        model.diskSize = 96 << 30

        #expect(!model.isEstimateCurrent && !model.canCreate && model.estimate?.diskSize == 32 << 30)
        try await eventually(timeout: .seconds(3)) { model.canCreate }
        #expect(model.estimate?.diskSize == 96 << 30)
        model.name = "web"
        #expect(model.isEstimateCurrent && model.canCreate, "a name measures nothing")
    }
}
