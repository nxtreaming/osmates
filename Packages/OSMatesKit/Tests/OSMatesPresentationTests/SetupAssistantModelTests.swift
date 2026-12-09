import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The setup assistant drafts with a fake model session behind its port; it fills the creator's form and creates
// nothing (ADR-0201).
extension MachineCreatorModelTests {
    func assistant(_ drafter: FakeMachineDrafter) -> SetupAssistantModel {
        SetupAssistantModel(drafter: drafter)
    }

    @Test func theAssistantHidesWhileTheModelIsUnavailable() async throws {
        let model = try await makeModel()
        let reasons: [SetupAssistantAvailability.Reason] = [
            .deviceNotEligible, .appleIntelligenceNotEnabled, .modelNotReady, .other,
        ]
        for reason in reasons {
            let drafter = FakeMachineDrafter(availability: .unavailable(reason))
            let assistant = assistant(drafter)
            assistant.words = "A Linux server"
            #expect(!assistant.isShown && !assistant.canDraft)
            #expect(assistant.start(into: model) == nil)
            #expect(drafter.drafts.isEmpty && model.step == .chooseSystem)

            drafter.set(availability: .available)
            assistant.refresh()
            #expect(assistant.isShown && assistant.canDraft)
        }
    }

    @Test func aDraftFillsTheFormAndCreatesNothing() async throws {
        let model = try await makeModel()
        let drafter = FakeMachineDrafter(
            answer: .draft(
                MachineDraft(
                    system: .linux, image: "debian-13", engine: .hypervisor, cpuCount: 6, memorySize: 64 << 30,
                    diskSize: 40 << 30,
                    egress: EgressPolicy(mode: .allowlist, rules: [try EgressRule(destination: .preset(.packages))]),
                    shares: [ShareSuggestion(name: "Builds", readOnly: true, purpose: "The installer's builds")],
                    note: "A server for your builds.")),
            toolCalls: [.images(.linux), .limits(image: "debian-13", engine: .hypervisor)])
        let assistant = assistant(drafter)
        assistant.words = "  A Linux server that reads my builds folder, with only package registries  "
        await assistant.start(into: model)?.value

        #expect(assistant.phase == .idle)
        #expect(model.step == .configure && model.template?.id == "debian-13")
        #expect(model.engine == .hypervisor && model.cpuCount == 6 && model.diskSize == 40 << 30)
        // The engine's limit is the Mac's 32 GiB, less the 4 GiB the Mac keeps.
        #expect(model.memorySize == 28 << 30)
        #expect(model.draft?.adjustments == [.memorySize(asked: 64 << 30, given: 28 << 30)])
        #expect(model.draft?.draft.note == "A server for your builds.")
        #expect(model.egressMode == .allowlist && model.usesPreset(.packages) && !model.usesPreset(.github))
        #expect(model.shares.map(\.name) == ["Builds"] && model.shares.first?.folder == nil)
        #expect(model.problems(for: .shares).map(\.reason) == [.shareNeedsFolder("Builds")])
        #expect(!model.canCreate)

        let draft = try #require(drafter.drafts.first)
        #expect(draft.words == "A Linux server that reads my builds folder, with only package registries")
        #expect(draft.toolAnswers.count == 2)
        #expect(draft.toolAnswers[0].contains("debian-13: Debian 13"))
        #expect(draft.toolAnswers[1].hasPrefix("debian-13 on hypervisor: CPUs 1 to 10."))

        model.chooseFolder(URL(filePath: "/Users/me/Builds"), for: "builds")
        #expect(model.problems(for: .shares).isEmpty)
        let request = try #require(model.request)
        #expect(request.engine == .hypervisor && request.cpuCount == 6)
        #expect(
            request.shares == [SharedFolder(name: "Builds", folder: URL(filePath: "/Users/me/Builds"), readOnly: true)]
        )
        #expect(request.egress == model.egress)
        try await eventually(timeout: .seconds(3)) { model.canCreate }
        #expect(try await jobs.jobs().isEmpty)
        let listing = try await supervisor.library(includingSpace: false)
        #expect(listing.machines.isEmpty && listing.creations.isEmpty)
    }

    // The model's fewer CPUs for macOS become the template's 4, which the person can still lower in the form.
    @Test func aMacOSDraftBelowFourCPUsFillsFour() async throws {
        let model = try await makeModel()
        await model.load()
        let drafter = FakeMachineDrafter(
            answer: .draft(
                MachineDraft(
                    system: .macOS, image: "macos", cpuCount: 2, memorySize: 8 << 30, diskSize: 64 << 30,
                    note: "A light macOS machine for Safari.")))
        let assistant = assistant(drafter)
        assistant.words = "A light macOS machine to test my site in Safari"
        await assistant.start(into: model)?.value

        #expect(model.template?.id == "macos" && model.cpuCount == 4 && model.request?.cpuCount == 4)
        #expect(model.draft?.adjustments == [.cpuCount(asked: 2, given: 4)])
        model.cpuCount = 2
        #expect(model.request?.cpuCount == 2 && model.problems(for: .cpuCount).isEmpty)
    }

    // A Windows draft opens Windows' form, which still asks for Microsoft's ISO and a password.
    @Test func aWindowsDraftStillAsksForTheISO() async throws {
        let model = try await makeModel()
        let drafter = FakeMachineDrafter(
            answer: .draft(
                MachineDraft(
                    system: .windows, image: "windows", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
                    note: "Windows 11 to test your installer.")))
        let assistant = assistant(drafter)
        assistant.words = "A Windows machine to test my installer"
        await assistant.start(into: model)?.value

        #expect(model.template?.system == .windows && model.formFileKind == .iso)
        #expect(model.problems(for: .installationFile).map(\.reason) == [.installationFileRequired])
        #expect(!model.canCreate)
    }

    @Test func threeDFollowsTheDraftAndTheToggle() async throws {
        let model = try await makeModel()
        let drafter = FakeMachineDrafter(
            answer: .draft(
                MachineDraft(
                    system: .linux, image: "debian-13-desktop", cpuCount: 4, memorySize: 8 << 30,
                    diskSize: 64 << 30, acceleratedGraphics: true)))
        let assistant = assistant(drafter)
        assistant.words = "A Linux box with 3D for a game engine"
        await assistant.start(into: model)?.value

        #expect(model.takesAcceleratedGraphics && model.hasAcceleratedGraphics)
        #expect(model.request?.acceleratedGraphics == true)
        model.hasAcceleratedGraphics = false
        #expect(model.request?.acceleratedGraphics == false)

        try choose("debian-13", in: model)
        #expect(!model.takesAcceleratedGraphics && model.request?.acceleratedGraphics == nil)
        #expect(model.draft == nil && model.shares.isEmpty && model.egress == .open)
    }

    @Test func aDraftOfWhatTheCreatorCannotMakeLeavesTheFirstStep() async throws {
        let model = try await makeModel()
        let drafter = FakeMachineDrafter(
            answer: .draft(
                MachineDraft(system: .linux, image: "kali", cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30)))
        let assistant = assistant(drafter)
        assistant.words = "Kali Linux"
        await assistant.start(into: model)?.value
        #expect(assistant.phase == .failed(.refused(.unknownImage("kali"))))
        #expect(model.step == .chooseSystem && model.choice == nil)

        drafter.answer(.failure(.declined))
        await assistant.start(into: model)?.value
        #expect(assistant.failure == .declined && model.step == .chooseSystem)
    }

    @Test func stopFillsNothing() async throws {
        let model = try await makeModel()
        let drafter = FakeMachineDrafter(
            answer: .draft(
                MachineDraft(system: .linux, image: "debian-13", cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30)))
        drafter.hold()
        let assistant = assistant(drafter)
        assistant.words = "A Linux server"
        let task = try #require(assistant.start(into: model))
        #expect(assistant.isDrafting && !assistant.canDraft)
        try await eventually(timeout: .seconds(3)) { !drafter.drafts.isEmpty }
        assistant.stop()
        #expect(assistant.phase == .idle)
        await task.value
        #expect(model.step == .chooseSystem && assistant.phase == .idle)
    }

    @Test func wordsAreNeededAndBounded() async throws {
        let model = try await makeModel()
        let assistant = assistant(FakeMachineDrafter())
        assistant.words = "   \n "
        #expect(!assistant.canDraft && assistant.start(into: model) == nil)
        assistant.words = String(repeating: "a", count: MachineDraft.maximumWordsLength + 1)
        #expect(assistant.isTooLong && !assistant.canDraft)
        assistant.words = String(repeating: "a", count: MachineDraft.maximumWordsLength)
        #expect(!assistant.isTooLong && assistant.canDraft)
    }
}
