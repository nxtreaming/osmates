import Foundation
import FoundationModels
import OSMatesApplication
import OSMatesDomain

// Apple's on-device model, `SystemLanguageModel.default`, which works offline; never Private Cloud Compute, which
// would send the person's words off the Mac (ADR-0201).
public struct SystemLanguageModelDrafter: MachineDrafter {
    private let macOS: HostMacOS

    // `macOS` picks the session's call: macOS 27's with its context options, or the one before (ADR-0221).
    public init(macOS: HostMacOS = HostMacOS(ProcessInfo.processInfo.operatingSystemVersion)) {
        self.macOS = macOS
    }

    public var availability: SetupAssistantAvailability {
        SetupAssistantAvailability(SystemLanguageModel.default.availability)
    }

    // A session a draft: nothing of one person's words reaches the next draft.
    public func draft(from words: String, facts: MachineDraftFacts) async throws(SetupAssistantFailure)
        -> MachineDraft
    {
        let model = SystemLanguageModel.default
        guard model.isAvailable else { throw .unavailable }
        let session = LanguageModelSession(
            model: model,
            tools: [ImagesTool(facts: facts), LimitsTool(facts: facts), EditionTool(facts: facts)],
            instructions: Self.instructions(for: .current))
        let words = String(words.prefix(MachineDraft.maximumWordsLength))
        let options = GenerationOptions(samplingMode: .greedy)
        do {
            let response: LanguageModelSession.Response<DraftOutput>
            if macOS.has(.languageModelContextOptions), #available(macOS 27.0, *) {
                response = try await session.respond(
                    generating: DraftOutput.self, options: options,
                    contextOptions: ContextOptions(includeSchemaInPrompt: true)
                ) {
                    "The person's request:"
                    words
                }
            } else {
                response = try await session.respond(
                    generating: DraftOutput.self, includeSchemaInPrompt: true, options: options
                ) {
                    "The person's request:"
                    words
                }
            }
            return response.content.draft
        } catch {
            throw SetupAssistantFailure(error)
        }
    }

    // Apple asks for this exact phrase before other instructions, outside U.S. English.
    static func instructions(for locale: Locale) -> String {
        var lines: [String] = []
        if !Locale.Language(identifier: "en_US").isEquivalent(to: locale.language) {
            lines.append("The person's locale is \(locale.identifier).")
        }
        lines += [
            "You draft one new virtual machine on this Mac for the person's request. You create nothing.",
            "Call images, then limits for the image you choose, and edition.",
            "Choose only an image id that images lists. A Windows machine needs the windows image.",
            "Keep CPUs, memory and disk within the limits, and leave this Mac its memory.",
            "3D needs a Linux desktop image. Turn it on only when the person needs 3D graphics.",
            "Leave the engine empty unless the person asks for one: a desktop takes its own, which has 3D.",
            "Network is open unless the person asks to limit it. Allowlist allows only the presets you name.",
            "Suggest a shared folder only when the person mentions their files, by a short name, never a path.",
        ]
        return lines.joined(separator: "\n")
    }
}

extension SetupAssistantAvailability {
    init(_ availability: SystemLanguageModel.Availability) {
        switch availability {
        case .available:
            self = .available
        case .unavailable(.deviceNotEligible):
            self = .unavailable(.deviceNotEligible)
        case .unavailable(.appleIntelligenceNotEnabled):
            self = .unavailable(.appleIntelligenceNotEnabled)
        case .unavailable(.modelNotReady):
            self = .unavailable(.modelNotReady)
        case .unavailable:
            self = .unavailable(.other)
        }
    }
}

extension SetupAssistantFailure {
    // macOS 27's errors, or the session's of before, which 27 deprecates (ADR-0221).
    init(_ error: any Error) {
        if #available(macOS 27.0, *), let failure = Self(macOS27: error) {
            self = failure
            return
        }
        switch error {
        case let error as LanguageModelSession.GenerationError:
            switch error {
            case .exceededContextWindowSize: self = .tooLong
            case .guardrailViolation, .refusal: self = .declined
            case .unsupportedLanguageOrLocale: self = .unsupportedLanguage
            // The model's assets went away, as when Apple Intelligence was turned off while it answered.
            case .assetsUnavailable: self = .unavailable
            default: self = .failed(error.localizedDescription)
            }
        default:
            self = .failed(error.localizedDescription)
        }
    }

    @available(macOS 27.0, *)
    private init?(macOS27 error: any Error) {
        switch error {
        case let error as LanguageModelError:
            switch error {
            case .contextSizeExceeded: self = .tooLong
            case .guardrailViolation, .refusal: self = .declined
            case .unsupportedLanguageOrLocale: self = .unsupportedLanguage
            default: self = .failed(error.localizedDescription)
            }
        // The model's assets went away, as when Apple Intelligence was turned off while it answered.
        case is SystemLanguageModel.Error:
            self = .unavailable
        default:
            return nil
        }
    }
}
