import Foundation

// What the creator's setup assistant proposes from the person's own words. The creator's form takes it for the person
// to change, and only Create makes the machine (ADR-0201).
public struct MachineDraft: Codable, Hashable, Sendable {
    public var system: GuestOperatingSystem
    // A catalog template's id, such as debian-13 or windows.
    public var image: String
    // Nil keeps the image's own.
    public var engine: VirtualMachineEngineKind?
    public var cpuCount: Int
    public var memorySize: UInt64
    public var diskSize: UInt64
    // Nil keeps the image's own.
    public var acceleratedGraphics: Bool?
    public var egress: EgressPolicy
    public var shares: [ShareSuggestion]
    // The assistant's words to the person.
    public var note: String

    // The person's words: a few sentences, well within the on-device model's context.
    public static let maximumWordsLength = 500
    public static let maximumNoteLength = 400
    public static let maximumShares = 4

    public init(
        system: GuestOperatingSystem, image: String, engine: VirtualMachineEngineKind? = nil, cpuCount: Int,
        memorySize: UInt64, diskSize: UInt64, acceleratedGraphics: Bool? = nil, egress: EgressPolicy = .open,
        shares: [ShareSuggestion] = [], note: String = ""
    ) {
        self.system = system
        self.image = image
        self.engine = engine
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskSize = diskSize
        self.acceleratedGraphics = acceleratedGraphics
        self.egress = egress
        self.shares = shares
        self.note = note
    }

    // The creator's own templates: not another app's machine, a template's set-up or Xcode's.
    public static func offers(_ template: MachineTemplate) -> Bool {
        template.source != .otherApp && !template.becomesTemplate && !template.setsUpXcode
    }

    public enum Refusal: Error, Hashable, Sendable {
        // No template the creator offers has this id.
        case unknownImage(String)
        case systemMismatch(image: String, system: GuestOperatingSystem)
    }

    // What fitting changed, which the form tells the person beside the draft.
    public enum Adjustment: Hashable, Sendable {
        // The image does not run on it, so it keeps its own.
        case engine(VirtualMachineEngineKind)
        case cpuCount(asked: Int, given: Int)
        case memorySize(asked: UInt64, given: UInt64)
        case diskSize(asked: UInt64, given: UInt64)
        // The image has no 3D on its engine.
        case noAcceleratedGraphics
        // A share whose name a machine cannot take, one named twice, or one past `maximumShares`.
        case share(String)
    }

    // The draft within the catalog and this Mac: an image the creator offers, of the system it names, and resources
    // within the rule osmatesd checks a request with (ADR-0079), with the Mac's memory kept where the image allows.
    public func fitted(to templates: [MachineTemplate], host: HostCapacity) throws(Refusal) -> FittedDraft {
        guard let template = templates.first(where: { $0.id == image && Self.offers($0) }) else {
            throw .unknownImage(image)
        }
        guard template.system == system else { throw .systemMismatch(image: image, system: system) }
        var draft = self
        var adjustments: [Adjustment] = []

        if let engine {
            if !template.engines.contains(engine) {
                adjustments.append(.engine(engine))
                draft.engine = nil
            } else if engine == template.engine {
                draft.engine = nil
            }
        }
        let onEngine = draft.engine.flatMap(template.on) ?? template
        let limits = ResourceLimits(of: onEngine, host: host)

        let cpuCounts = Self.cpuCounts(of: onEngine, within: limits)
        let cpus = min(max(cpuCount, cpuCounts.lowerBound), cpuCounts.upperBound)
        if cpus != cpuCount {
            adjustments.append(.cpuCount(asked: cpuCount, given: cpus))
        }
        draft.cpuCount = cpus

        let mebibyte = ResourceLimits.mebibyte
        var memory = min(
            max(memorySize / mebibyte * mebibyte, limits.memorySizes.lowerBound), limits.memorySizes.upperBound)
        let roomy =
            host.memorySize > HostCapacity.memoryKeptForTheMac
            ? (host.memorySize - HostCapacity.memoryKeptForTheMac) / (1 << 30) * (1 << 30) : 0
        if memory > roomy, roomy >= limits.memorySizes.lowerBound {
            memory = roomy
        }
        if memory != memorySize {
            adjustments.append(.memorySize(asked: memorySize, given: memory))
        }
        draft.memorySize = memory

        let blocks = (diskSize + 511) / 512 * 512
        let disk = min(max(blocks, template.minimums.diskSize), MachineConfiguration.maximumDiskSize)
        if disk != diskSize {
            adjustments.append(.diskSize(asked: diskSize, given: disk))
        }
        draft.diskSize = disk

        let takesGraphics =
            onEngine.system == .linux && onEngine.display != nil
            && host.offers(.acceleratedGraphics, engine: onEngine.engine, system: .linux)
        if acceleratedGraphics == true, !takesGraphics {
            adjustments.append(.noAcceleratedGraphics)
        }
        draft.acceleratedGraphics = takesGraphics ? acceleratedGraphics : nil

        // Rules mean something only to an allowlist; the assistant's are presets alone.
        let presets = egress.rules.filter { if case .preset = $0.destination { true } else { false } }
        draft.egress = EgressPolicy(mode: egress.mode, rules: egress.mode == .allowlist ? presets : [])

        var kept: [ShareSuggestion] = []
        for suggestion in shares {
            let share = suggestion.trimmed
            let valid = (try? SharedFolder.validate(name: share.name)) != nil
            guard valid, !kept.contains(where: { $0.id == share.id }), kept.count < Self.maximumShares else {
                adjustments.append(.share(share.name))
                continue
            }
            kept.append(share)
        }
        draft.shares = kept
        draft.note = Self.shown(note, limit: Self.maximumNoteLength)
        return FittedDraft(draft: draft, template: template, adjustments: adjustments)
    }

    // A macOS draft gets no fewer than its template's CPUs, as web pages stay blank in macOS 27 with fewer (WebKit bug
    // 323881); the person can still lower them in the form.
    public static func cpuCounts(of template: MachineTemplate, within limits: ResourceLimits) -> ClosedRange<Int> {
        guard template.system == .macOS else { return limits.cpuCounts }
        let least = min(max(limits.cpuCounts.lowerBound, template.defaults.cpuCount), limits.cpuCounts.upperBound)
        return least...limits.cpuCounts.upperBound
    }

    // On one line, without control or hidden characters, within `limit` characters.
    static func shown(_ text: String, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if GuestText.isControl(scalar) || GuestText.isHidden(scalar) || scalar.properties.isWhitespace {
                if let last = scalars.last, last != " " { scalars.append(" ") }
            } else {
                scalars.append(scalar)
            }
        }
        let line = String(scalars).trimmingCharacters(in: .whitespaces)
        guard line.count > limit else { return line }
        return String(line.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

// A folder the assistant suggests sharing, by a name and what it is for; the person chooses the folder.
public struct ShareSuggestion: Codable, Hashable, Sendable, Identifiable {
    public static let maximumPurposeLength = 120

    public var name: String
    public var readOnly: Bool
    public var purpose: String

    public init(name: String, readOnly: Bool = false, purpose: String = "") {
        self.name = name
        self.readOnly = readOnly
        self.purpose = purpose
    }

    // Names are told apart ignoring case, as a machine's shares are.
    public var id: String { name.lowercased() }

    var trimmed: ShareSuggestion {
        ShareSuggestion(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines), readOnly: readOnly,
            purpose: MachineDraft.shown(purpose, limit: Self.maximumPurposeLength))
    }
}

public struct FittedDraft: Hashable, Sendable {
    public var draft: MachineDraft
    // As the catalog has it, on its own engine.
    public var template: MachineTemplate
    public var adjustments: [MachineDraft.Adjustment]

    public init(draft: MachineDraft, template: MachineTemplate, adjustments: [MachineDraft.Adjustment]) {
        self.draft = draft
        self.template = template
        self.adjustments = adjustments
    }
}

// Whether Apple's on-device model can draft now, as the framework says (ADR-0201).
public enum SetupAssistantAvailability: Hashable, Sendable {
    case available
    case unavailable(Reason)

    public enum Reason: Hashable, Sendable {
        case deviceNotEligible
        case appleIntelligenceNotEnabled
        // Downloading, or held back by the system.
        case modelNotReady
        // A reason a later macOS adds.
        case other
    }

    public var isAvailable: Bool { self == .available }
}

// Why the assistant made no draft.
public enum SetupAssistantFailure: Error, Hashable, Sendable {
    // The model went away while it answered, as when Apple Intelligence was turned off.
    case unavailable
    // The model's guardrails or the model itself declined the words.
    case declined
    // The words, the tools' answers and the draft did not fit the model's context.
    case tooLong
    case unsupportedLanguage
    // Its draft named what the creator cannot make.
    case refused(MachineDraft.Refusal)
    case failed(String)
}
