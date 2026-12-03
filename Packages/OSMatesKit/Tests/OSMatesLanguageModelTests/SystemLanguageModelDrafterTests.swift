import Foundation
import FoundationModels
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesLanguageModel

// What the model's guided generation gives, as generated content, becomes the domain's draft; none of it needs the
// model itself (ADR-0201).
struct SystemLanguageModelDrafterTests {
    @Test func generatedContentBecomesADraft() throws {
        let content = try GeneratedContent(
            json: """
                {"system": "linux", "image": " debian-13 ", "engine": "hypervisor", "cpus": 6, "memoryGiB": 8,
                 "diskGiB": 40, "graphics3D": false, "network": "allowlist", "allow": ["packages", "github"],
                 "shares": [{"name": "Builds", "readOnly": true, "purpose": "The installer's builds"}],
                 "note": "A server for your builds."}
                """)
        let draft = try DraftOutput(content).draft
        #expect(
            draft
                == MachineDraft(
                    system: .linux, image: "debian-13", engine: .hypervisor, cpuCount: 6, memorySize: 8 << 30,
                    diskSize: 40 << 30, acceleratedGraphics: nil,
                    egress: EgressPolicy(
                        mode: .allowlist,
                        rules: [
                            try EgressRule(destination: .preset(.packages)),
                            try EgressRule(destination: .preset(.github)),
                        ]),
                    shares: [ShareSuggestion(name: "Builds", readOnly: true, purpose: "The installer's builds")],
                    note: "A server for your builds."))
    }

    @Test func threeDIsAskedOrLeftToTheImage() throws {
        let content = try GeneratedContent(
            json: """
                {"system": "windows", "image": "windows", "cpus": 4, "memoryGiB": 8, "diskGiB": 64,
                 "graphics3D": true, "network": "blocked", "allow": [], "shares": [], "note": ""}
                """)
        let draft = try DraftOutput(content).draft
        #expect(draft.system == .windows && draft.engine == nil && draft.acceleratedGraphics == true)
        #expect(draft.egress == .blocked)
    }

    @Test func availabilityIsTheFrameworksAsTheDomainNamesIt() {
        #expect(SetupAssistantAvailability(.available) == .available)
        #expect(SetupAssistantAvailability(.unavailable(.deviceNotEligible)) == .unavailable(.deviceNotEligible))
        #expect(
            SetupAssistantAvailability(.unavailable(.appleIntelligenceNotEnabled))
                == .unavailable(.appleIntelligenceNotEnabled))
        #expect(SetupAssistantAvailability(.unavailable(.modelNotReady)) == .unavailable(.modelNotReady))
    }

    // Apple's phrase names the locale outside U.S. English; the tools are named in the order the model calls them.
    @Test func instructionsNameTheLocaleAndTheTools() {
        let english = SystemLanguageModelDrafter.instructions(for: Locale(identifier: "en_US"))
        #expect(!english.contains("locale"))
        #expect(english.contains("Call images, then limits for the image you choose, and edition."))
        let french = SystemLanguageModelDrafter.instructions(for: Locale(identifier: "fr_FR"))
        #expect(french.hasPrefix("The person's locale is fr_FR.\n"))
    }

    @Test func toolsAreShortAndNamed() {
        let facts = MachineDraftFacts(templates: MachineTemplate.catalog(), host: .fake, entitlement: nil)
        let tools: [any Tool] = [ImagesTool(facts: facts), LimitsTool(facts: facts), EditionTool(facts: facts)]
        #expect(tools.map { $0.name } == ["images", "limits", "edition"])
        #expect(tools.allSatisfy { $0.description.count <= 80 })
    }

    @Test func anOtherErrorIsAFailureWithItsWords() {
        struct Broken: LocalizedError {
            var errorDescription: String? { "It broke." }
        }
        #expect(SetupAssistantFailure(Broken()) == .failed("It broke."))
    }

    // Before macOS 27 the session throws its own errors, which 27 deprecates and a Mac on 27 can still be given
    // (ADR-0221).
    @Test func theSessionsErrorsOfBeforeMacOS27BecomeTheSameFailures() {
        let context = LanguageModelSession.GenerationError.Context(debugDescription: "test")
        #expect(
            SetupAssistantFailure(LanguageModelSession.GenerationError.exceededContextWindowSize(context)) == .tooLong)
        #expect(SetupAssistantFailure(LanguageModelSession.GenerationError.guardrailViolation(context)) == .declined)
        #expect(
            SetupAssistantFailure(
                LanguageModelSession.GenerationError.refusal(
                    LanguageModelSession.GenerationError.Refusal(transcriptEntries: []), context)) == .declined)
        #expect(
            SetupAssistantFailure(LanguageModelSession.GenerationError.unsupportedLanguageOrLocale(context))
                == .unsupportedLanguage)
        #expect(SetupAssistantFailure(LanguageModelSession.GenerationError.assetsUnavailable(context)) == .unavailable)
        if case .failed = SetupAssistantFailure(LanguageModelSession.GenerationError.decodingFailure(context)) {
        } else {
            Issue.record("a decoding failure is a failure with its words")
        }
    }

    @Test func picksTheCallOfTheMacsMacOS() {
        _ = SystemLanguageModelDrafter(macOS: .floor)
        _ = SystemLanguageModelDrafter(macOS: .everyFeature)
    }
}
