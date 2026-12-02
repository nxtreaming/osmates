import Foundation
import OSMatesDomain
import OSMatesPresentation

// The setup assistant's words: why it made no draft, and what fitting changed in one (ADR-0201).
enum SetupAssistantWords {
    static func failure(_ failure: SetupAssistantFailure) -> String {
        switch failure {
        case .unavailable:
            String(
                localized:
                    "Apple Intelligence stopped before the draft was done. Choose a system below, or try again later.",
                bundle: .module)
        case .declined:
            String(
                localized: "Apple Intelligence didn’t draft this. Describe the machine in other words.",
                bundle: .module)
        case .tooLong:
            String(localized: "This is too long to draft. Shorten it and try again.", bundle: .module)
        case .unsupportedLanguage:
            String(
                localized: "Apple Intelligence doesn’t take this language here. Describe the machine in another one.",
                bundle: .module)
        case .refused(.unknownImage(let image)):
            String(
                localized:
                    "The draft named “\(image)”, which OSMates can’t make. Try other words, or choose a system below.",
                bundle: .module)
        case .refused(.systemMismatch):
            String(
                localized: "The draft mixed up the system and its image. Try other words, or choose a system below.",
                bundle: .module)
        case .failed(let reason):
            String(localized: "The draft failed: \(reason)", bundle: .module)
        }
    }

    static func adjustment(_ adjustment: MachineDraft.Adjustment) -> String {
        switch adjustment {
        case .engine(.virtualization):
            String(
                localized: "This image doesn’t run on Apple Virtualization, so it stays on the OSMates engine.",
                bundle: .module)
        case .engine(.hypervisor):
            String(
                localized: "This image doesn’t run on the OSMates engine, so it stays on Apple Virtualization.",
                bundle: .module)
        case .cpuCount(let asked, let given):
            String(localized: "CPUs changed from \(asked) to \(given) to fit this Mac and the system.", bundle: .module)
        case .memorySize(let asked, let given):
            String(
                localized:
                    "Memory changed from \(Formats.size(asked)) to \(Formats.size(given)) to fit this Mac and the system.",
                bundle: .module)
        case .diskSize(let asked, let given):
            String(
                localized: "Disk changed from \(Formats.size(asked)) to \(Formats.size(given)) to fit the system.",
                bundle: .module)
        case .noAcceleratedGraphics:
            String(localized: "3D acceleration is off: this image has no display that draws in 3D.", bundle: .module)
        case .share(let name):
            String(localized: "The share “\(name)” is left out: a machine can’t take it.", bundle: .module)
        }
    }
}
