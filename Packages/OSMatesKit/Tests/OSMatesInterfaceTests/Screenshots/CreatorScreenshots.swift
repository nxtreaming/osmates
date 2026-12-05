import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

// Each state at the sheet's ideal and smallest sizes; a form taller than the ideal also whole, as `<state>-full`.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct CreatorScreenshots {
    let screenshots = Screenshots()
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    static let ideal = MachineCreatorView.idealSize
    static let smallest = MachineCreatorView.minimumSize

    func model(
        importing survey: ImportSurvey = .sample(), refusing: ImportProblem? = nil, taken: Set<String> = [],
        templateMachines: [TemplateMachine] = [], organizationImages: FakeOrganizationImages? = nil,
        host: HostCapacity = .fake
    ) async throws -> MachineCreatorModel {
        let importer = FakeMachineImporter(survey)
        if let refusing { importer.refuse(refusing) }
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: store, images: images, host: host, importer: importer),
            hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        let model = MachineCreatorModel(
            service: supervisor, jobs: jobs, templates: try await supervisor.templates(), host: host,
            taken: MachineNameIndex(taken: taken), defaultUser: "alex",
            availableKeys: [FakeSSHKeys.line(1, comment: "alex@studio"), FakeSSHKeys.line(2, comment: "alex@laptop")],
            timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(1)), hostLocaleSource: FakeHostLocale(),
            templateMachines: templateMachines, organizationImages: organizationImages)
        await model.load()
        return model
    }

    func choose(_ id: String, in model: MachineCreatorModel) throws {
        model.choose(try #require(model.choices.first { $0.id == id }))
    }

    func opened(_ name: String, _ kind: InstallationFileKind) throws -> OpenedFile {
        OpenedFile(
            name: name, content: .installationFile(try FakeHandedFiles.make(Data(count: 4096), named: name), kind))
    }

    static func host() -> CreatorHost {
        CreatorHost(
            opened: { url, _ in OpenedFile(name: url.lastPathComponent, content: .otherKind) },
            chooseMachine: { _ in }, publicKey: { _ in nil }, savePreparationDisc: {})
    }

    func shoot(
        _ model: MachineCreatorModel, _ surface: String, _ state: String, full height: CGFloat? = nil,
        waitingFile: String? = nil, assistant: SetupAssistantModel? = nil
    ) async throws {
        let view = MachineCreatorView(
            creator: model, host: Self.host(), waitingFile: waitingFile, assistant: assistant, created: { _ in },
            cancel: {})
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: Self.ideal))
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: Self.smallest, small: true))
        if let height {
            try expectDrawn(
                await screenshots.shoot(
                    view, surface: surface, state: "\(state)-full",
                    size: CGSize(width: Self.ideal.width, height: height)))
        }
    }

    @Test func chooseASystem() async throws {
        let model = try await model()
        try await shoot(model, "creator-systems", "default", full: 820)

        // Neither Windows nor an arm64 loader, so it opens no form (ADR-0204).
        let pcISO = "ubuntu-24.04.3-live-server-amd64.iso"
        await images.setWindowsReading(.unsuitable(.noWindowsImage))
        await images.setInstallerDiscReading(.failure(.unsupportedImage(.x86Only)), for: pcISO)
        await model.open(try opened(pcISO, .iso))
        try #require(model.openedFile != nil)
        try await shoot(model, "creator-systems", "iso-without-windows", full: 820)
        await model.open(OpenedFile(name: "notes.txt", content: .otherKind))
        try await shoot(model, "creator-systems", "another-kind", full: 820)
    }

    // The library's templates come first; a template's form asks for a name alone (ADR-0161).
    @Test func fromATemplate() async throws {
        let template = TemplateMachine(
            id: VirtualMachineID(), name: "build-base", operatingSystem: .linux, engine: .virtualization,
            since: Date(timeIntervalSince1970: 1_800_000_000), diskSize: 32 << 30,
            machines: [TemplateMachine.Made(id: VirtualMachineID(), name: "build-1", current: true)])
        let model = try await model(taken: ["build-base", "build-1"], templateMachines: [template])
        try await shoot(model, "creator-systems", "templates", full: 900)
        model.choose(template)
        try await shoot(model, "creator-template", "default")
    }

    // The organization's images after the templates, with their publisher, digest and signature; one not signed is
    // dimmed, and the chosen one's form says it is checked before the machine appears (ADR-0197).
    @Test func fromAnOrganizationImage() async throws {
        let digest = "sha256:" + String(repeating: "3f", count: 32)
        let signed = OrganizationImage(
            repository: "ghcr.io/acme/templates", tag: "2026.11", digest: digest, operatingSystem: .linux,
            size: 2_400_000_000, created: Date(timeIntervalSince1970: 1_794_528_000), publisher: "Platform team",
            signature: ImageSignatureStatus(state: .verified, key: String(repeating: "a", count: 64)))
        var unsigned = signed
        unsigned.tag = "nightly"
        unsigned.digest = "sha256:" + String(repeating: "9c", count: 32)
        unsigned.signature = .unsigned
        let images = FakeOrganizationImages(
            list: ImageRepositoryList(
                repositories: ["ghcr.io/acme/templates", "ghcr.io/acme/windows"], managed: true,
                signingKeys: [String(repeating: "a", count: 64)]),
            images: [signed, unsigned],
            problems: [
                ImageRepositoryProblem(
                    repository: "ghcr.io/acme/windows",
                    problem:
                        "ghcr.io asks for a user name and password, and Docker's credential helpers have none for it.")
            ])
        let model = try await model(organizationImages: images)
        try await shoot(model, "creator-systems", "organization-images", full: 1000)
        model.choose(signed)
        try await shoot(model, "creator-image", "default")
    }

    // A macOS template's form asks whether the machine keeps the template's identifier (ADR-0176).
    @Test func fromAMacOSTemplate() async throws {
        let template = TemplateMachine(
            id: VirtualMachineID(), name: "xcode", operatingSystem: .macOS, engine: .virtualization,
            since: Date(timeIntervalSince1970: 1_800_000_000), diskSize: 64 << 30)
        let model = try await model(taken: ["xcode"], templateMachines: [template])
        model.choose(template)
        try await shoot(model, "creator-template", "macos-new-identity")
        model.templateIdentity = .keep
        try await shoot(model, "creator-template", "macos-keeps-identifier")
    }

    @Test func linux() async throws {
        let model = try await model()
        try choose("debian-13", in: model)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        try await shoot(model, "creator-linux", "default", full: 1000)

        // OSMates' own engine: its footer, and no Secure Boot section (ADR-0187).
        model.engine = .hypervisor
        try await shoot(model, "creator-linux", "engine", full: 1400)
        model.engine = nil

        try choose("debian-13-desktop", in: model)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        try await shoot(model, "creator-linux-desktop", "default", full: 1000)

        // GNOME on Ubuntu, with its own resources and packages (ADR-0234).
        try choose(MachineTemplate.ubuntuDesktopID, in: model)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        try await shoot(model, "creator-linux-desktop", "ubuntu", full: 1000)

        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 3 << 30, free: 3 << 30))
        try choose("debian-13", in: model)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        try await shoot(model, "creator-linux", "no-space", full: 1000)
    }

    // ADR-0221: on a Mac before macOS 27, Apple Virtualization's 3D and Secure Boot stay off with the reason, macOS asks
    // for no account, and below 26.6 Apple's newest image of macOS 27 is refused.
    @Test func beforeMacOS27() async throws {
        let model = try await model(host: .fakeOnTheFloor)
        try await eventually(timeout: .seconds(5)) { model.latestRestoreImage != nil }
        #expect(model.latestRestoreImageNeedsMacOS != nil)
        try await shoot(model, "creator-systems", "before-macos-27", full: 820)
        // A desktop runs on the OSMates engine with 3D; chosen on Apple Virtualization, 3D is off with where it is
        // (ADR-0223).
        try choose("debian-13-desktop", in: model)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        #expect(!model.acceleratedGraphicsNeedsMacOS && model.hasAcceleratedGraphics)
        try await shoot(model, "creator-linux-desktop", "before-macos-27", full: 1200)
        model.engine = .virtualization
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        #expect(model.acceleratedGraphicsNeedsMacOS)
        try await shoot(model, "creator-linux-desktop", "before-macos-27-apple-virtualization", full: 1200)
        try choose("debian-13", in: model)
        model.display = DisplaySpec(width: 1280, height: 800)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        #expect(model.acceleratedGraphicsNeedsMacOS && model.secureBootNeedsMacOS)
        try await shoot(model, "creator-linux", "before-macos-27", full: 1400)
        try choose("macos", in: model)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        #expect(!model.takesPassword)
        try await shoot(model, "creator-macos", "before-macos-27", full: 1300)
    }

    // Any arm64 ISO, installed by hand in the window; an ISO without Windows that has one opens it (ADR-0204).
    @Test func linuxFromAnISO() async throws {
        let model = try await model()
        try choose(MachineTemplate.linuxISOID, in: model)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        try await shoot(model, "creator-linux-iso", "no-iso", full: 1000)

        model.back()
        await images.setWindowsReading(.unsuitable(.noWindowsImage))
        await model.open(try opened("debian-13.2.0-arm64-netinst.iso", .iso))
        try #require(model.choice?.id == MachineTemplate.linuxISOID)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil && !model.isInspecting }
        try await shoot(model, "creator-linux-iso", "opened-iso", full: 1000)
    }

    // The setup assistant above the systems, its failure, and the form it filled (ADR-0201).
    // Each state has its own assistant: a view that goes away stops the draft of the assistant it showed.
    @Test func setupAssistant() async throws {
        let first = try await model()
        let shown = SetupAssistantModel(drafter: FakeMachineDrafter()) { .free(.account) }
        try await shoot(first, "creator-assistant", "default", full: 900, assistant: shown)

        let declined = SetupAssistantModel(drafter: FakeMachineDrafter(answer: .failure(.declined))) { .free(.account) }
        declined.words = "Something the model declines"
        await declined.start(into: first)?.value
        try #require(declined.failure == .declined)
        try await shoot(first, "creator-assistant", "declined", full: 900, assistant: declined)

        let drafted = try await model()
        let draft = MachineDraft(
            system: .linux, image: "debian-13", cpuCount: 6, memorySize: 64 << 30, diskSize: 40 << 30,
            egress: EgressPolicy(mode: .allowlist, rules: [try EgressRule(destination: .preset(.packages))]),
            shares: [ShareSuggestion(name: "Builds", readOnly: true, purpose: "The installer’s builds")],
            note: "A Debian server for your builds, with only package registries on its network.")
        let drafting = SetupAssistantModel(drafter: FakeMachineDrafter(answer: .draft(draft))) { .free(.account) }
        drafting.words = "A Linux server that reads my builds folder, only package registries"
        await drafting.start(into: drafted)?.value
        try #require(drafted.draft != nil)
        try await eventually(timeout: .seconds(5)) { drafted.estimate != nil }
        try await shoot(drafted, "creator-assistant", "drafted", full: 2000, assistant: drafting)
    }

    @Test func linuxFromADiskImage() async throws {
        let model = try await model()
        try choose("linux", in: model)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        try await shoot(model, "creator-disk-image", "no-file", full: 1100)

        await model.chooseFile(try FakeHandedFiles.make(Data(count: 4096), named: "noble-server-cloudimg-arm64.img"))
        try await eventually(timeout: .seconds(5)) { model.estimate != nil && !model.isInspecting }
        try await shoot(model, "creator-disk-image", "read", full: 1100)

        // The URL with its checksum, and the user-data the Advanced section took.
        let url = URL(string: "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img")!
        await images.offer(url.deletingLastPathComponent().appending(path: "SHA256SUMS"), for: url)
        model.imageInput = .url
        model.imageURL = url.absoluteString
        try await eventually(timeout: .seconds(5)) { model.checksumOffer != nil }
        try await shoot(model, "creator-disk-image", "url-without-checksum", full: 1300)
        model.useOfferedChecksum()
        model.chooseUserData(Data("#cloud-config\nhostname: web\n".utf8), named: "web.yaml")
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        try await shoot(model, "creator-disk-image", "url-and-user-data", full: 1300)
        model.chooseUserData(Data("hello".utf8), named: "notes.txt")
        try await shoot(model, "creator-disk-image", "user-data-refused", full: 1300)
    }

    @Test func macOS() async throws {
        let model = try await model(taken: ["macos"])
        try choose("macos", in: model)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        try await shoot(model, "creator-macos", "default", full: 1300)

        model.name = "My Mac"
        model.password = "secret"
        model.passwordConfirmation = "secrets"
        model.memorySize = 30 << 30
        try await shoot(model, "creator-macos", "errors", full: 1450)

        model.back()
        await model.open(try opened("UniversalMac_27.1_26B70_Restore.ipsw", .ipsw))
        try #require(model.choice?.id == "macos-file")
        try await eventually(timeout: .seconds(5)) { model.estimate != nil && !model.isInspecting }
        try await shoot(model, "creator-macos-file", "opened-ipsw", full: 1300)
    }

    @Test func windows() async throws {
        let model = try await model()
        try choose("windows", in: model)
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        try await shoot(model, "creator-windows", "no-iso", full: 1100)

        model.back()
        await model.open(try opened("Win11_25H2_English_Arm64.iso", .iso))
        try #require(model.windowsMedia != nil)
        model.password = "Osmates-UI-1"
        model.passwordConfirmation = "Osmates-UI-1"
        try await eventually(timeout: .seconds(5)) { model.estimate != nil }
        try await shoot(
            model, "creator-windows", "opened-iso", full: 1500, waitingFile: "UniversalMac.ipsw")

        await images.setWindowsReading(.unsuitable(.architecture(9, evaluation: false)))
        await model.chooseFile(try FakeHandedFiles.make(Data(count: 4096), named: "Win11_x64.iso"))
        try await shoot(model, "creator-windows", "wrong-iso", full: 1100)
    }

    @Test func fromAnotherApp() async throws {
        let empty = try await model()
        try choose(MachineTemplate.importID, in: empty)
        try await shoot(empty, "creator-import", "no-machine")

        for (state, survey) in [
            ("windows", ImportSurvey.sample()), ("linux", .linuxSample()), ("macos", .macOSSample()),
        ] {
            let model = try await model(importing: survey)
            try choose(MachineTemplate.importID, in: model)
            await model.chooseImport(try Self.source(), at: URL(filePath: "/Users/alex/Virtual Machines/Windows 11"))
            try #require(model.importSurvey != nil)
            try await shoot(model, "creator-import", state, full: 1700)
        }

        let refused = try await model(refusing: .encrypted)
        try choose(MachineTemplate.importID, in: refused)
        await refused.chooseImport(try Self.source(), at: URL(filePath: "/Users/alex/Virtual Machines/Windows 11"))
        try #require(refused.importRefusal != nil)
        try await shoot(refused, "creator-import", "refused")
    }

    static func source() throws -> HandedSource {
        HandedSource(
            folder: "/Users/alex/Virtual Machines/Windows 11", chosen: nil, entries: ["Windows 11.vmx"],
            files: [try FakeHandedFiles.make(Data("displayName = \"Windows 11\"\n".utf8), named: "Windows 11.vmx")])
    }

    private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }
}
