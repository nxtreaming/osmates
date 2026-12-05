import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// The words of a name's and a host name's problems, one set for the library, Machine Settings and New Machine
// (ADR-0235).
public enum MachineNameWords {
    public static func problem(_ reason: MachineRequestProblem.Reason) -> String? {
        switch reason {
        case .name(.empty): String(localized: "Enter a name.", bundle: .module)
        case .name(.tooLong):
            String(localized: "A name has at most \(MachineName.maximumLength) characters.", bundle: .module)
        case .name(.hiddenCharacters):
            String(localized: "A name can’t have control or invisible characters.", bundle: .module)
        case .name(.separator): String(localized: "A name can’t have a slash or a colon.", bundle: .module)
        case .name(.identifier): String(localized: "A name can’t be a machine identifier.", bundle: .module)
        case .nameTaken(let name): String(localized: "Another machine is named “\(name)”.", bundle: .module)
        case .nameTakenByCreation(let name):
            String(localized: "A machine being created is named “\(name)”.", bundle: .module)
        case .hostNameNotALabel:
            String(
                localized:
                    "A host name has 1 to 63 lowercase letters, digits and hyphens, and doesn’t start or end with a hyphen.",
                bundle: .module)
        case .windowsHostNameTooLong(let maximum):
            String(localized: "A Windows machine’s host name has at most \(maximum) characters.", bundle: .module)
        case .windowsHostNameAllDigits:
            String(localized: "A Windows machine’s host name needs a letter or a hyphen.", bundle: .module)
        default: nil
        }
    }

    // osmatesd's refusal of a name, in the app's words; nil for any other error.
    public static func problem(of error: any Error) -> String? {
        switch error {
        case ServiceError.invalidMachineName(let refused): Self.problem(refused.reason)
        case ServiceError.machineExists(let name): Self.problem(.nameTaken(name))
        case ServiceError.creationExists(let name, _): Self.problem(.nameTakenByCreation(name))
        default: nil
        }
    }

    // The alert over the sidebar's field: a taken name, or one that can't be a name with its problem.
    public static func refusalTitle(_ refusal: MachineNameRefusal) -> String {
        switch refusal.problem.reason {
        case .nameTaken, .nameTakenByCreation:
            String(localized: "The name “\(refusal.name)” is already taken.", bundle: .module)
        default:
            String(localized: "“\(refusal.name)” can’t be a machine’s name.", bundle: .module)
        }
    }

    public static func refusalMessage(_ refusal: MachineNameRefusal) -> String {
        switch refusal.problem.reason {
        case .nameTaken:
            String(localized: "Another machine has this name. Choose a different name.", bundle: .module)
        case .nameTakenByCreation:
            String(localized: "A machine being created has this name. Choose a different name.", bundle: .module)
        default:
            Self.problem(refusal.problem.reason) ?? refusal.problem.description
        }
    }

    // What the host name is to each system, under the field that shows it.
    public static func hostNameFooter(system: GuestOperatingSystem?) -> String {
        switch system {
        case .linux, nil:
            String(
                localized:
                    "The machine’s name on the network and in ssh. A new host name reaches the guest at its next start.",
                bundle: .module)
        case .windows:
            String(
                localized:
                    "The machine’s name in ssh. Windows keeps its own computer name, which you change in its Settings > System > About.",
                bundle: .module)
        case .macOS:
            String(
                localized:
                    "The machine’s name in ssh. macOS keeps its own computer name, which you change in its System Settings > General > Sharing.",
                bundle: .module)
        case .freeBSD:
            String(localized: "The machine’s name in ssh. FreeBSD keeps its own host name.", bundle: .module)
        }
    }
}
