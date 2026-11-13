import Foundation
import OSMatesDomain
import OSMatesSBOM

enum AcknowledgmentsWords {
    static var unavailable: String { String(localized: "No Acknowledgments", bundle: .module) }
    static var searchPrompt: String { String(localized: "Search Components", bundle: .module) }
    static var noComponent: String { String(localized: "No Component Selected", bundle: .module) }
    static var noComponentDescription: String {
        String(localized: "Select a component to see its license and notices.", bundle: .module)
    }
    static var versionLabel: String { String(localized: "Version", bundle: .module) }
    static var license: String { String(localized: "License", bundle: .module) }
    static var copyright: String { String(localized: "Copyright", bundle: .module) }
    static var inTheNotice: String { String(localized: "In the notice", bundle: .module) }
    static var usedIn: String { String(localized: "Used In", bundle: .module) }
    static var website: String { String(localized: "Website", bundle: .module) }
    static var source: String { String(localized: "Source", bundle: .module) }
    static var loadingNotice: String { String(localized: "Loading the Notice", bundle: .module) }
    static var noNotice: String { String(localized: "No Notice", bundle: .module) }

    static func title(of section: Acknowledgments.Section) -> String {
        switch section {
        case .osmates: String(localized: "OSMates", bundle: .module)
        case .agents: String(localized: "Guest Agents", bundle: .module)
        case .answerDisc: String(localized: "Windows Answer Disc", bundle: .module)
        case .downloaded: String(localized: "Downloaded on First Use", bundle: .module)
        }
    }

    static func phrase(of usage: Acknowledgments.Usage) -> String {
        switch usage {
        case .linkedIntoOSMates: String(localized: "Built into OSMates", bundle: .module)
        case .loadedByOSMates: String(localized: "Loaded by OSMates as a framework", bundle: .module)
        case .inOSMates: String(localized: "Included in OSMates", bundle: .module)
        case .linkedIntoAgent(.linux): String(localized: "Built into the guest agent for Linux", bundle: .module)
        case .linkedIntoAgent(.macOS): String(localized: "Built into the guest agent for macOS", bundle: .module)
        case .linkedIntoAgent(.windows): String(localized: "Built into the guest agent for Windows", bundle: .module)
        case .linkedIntoAgent(.freeBSD): String(localized: "Built into the guest agent for FreeBSD", bundle: .module)
        case .onAnswerDisc: String(localized: "On the answer disc of new Windows machines", bundle: .module)
        case .downloadedOnFirstUse: String(localized: "Downloaded when a machine first needs it", bundle: .module)
        }
    }

    // A component nobody pins, such as EDK2, is its supplier's current build.
    static func version(of component: Acknowledgments.Component) -> String? {
        if let version = component.version { return version }
        guard component.usages.contains(.downloadedOnFirstUse), let supplier = component.supplier else { return nil }
        return String(localized: "\(supplier)’s current build", bundle: .module)
    }
}
