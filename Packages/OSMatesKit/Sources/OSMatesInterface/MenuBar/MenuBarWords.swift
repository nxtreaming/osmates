import Foundation
import OSMatesDomain
import OSMatesPresentation

public enum MenuBarWords {
    // One question names its agent, and its Mac when a paired Mac asks; more say how many (design 7.2).
    public static func questions(_ questions: MenuBarContent.Questions) -> String {
        guard questions.count == 1 else {
            return String(localized: "\(questions.count) questions are waiting…", bundle: .module)
        }
        let agent = AgentWords.name(questions.first.question.client)
        guard let mac = questions.first.macName else {
            return String(localized: "\(agent) asks for permission…", bundle: .module)
        }
        return String(localized: "\(agent) asks for permission on “\(mac)”…", bundle: .module)
    }

    // A paused machine's line says what holds it.
    public static func status(of status: MachineStatus, system: GuestOperatingSystem?) -> String {
        if case .paused(let reason) = status.phase {
            return MachineStatus.pausedTitle(reason)
        }
        return status.phase.title(system: system)
    }

    static var finishUpdating: String { String(localized: "Finish Updating OSMates…", bundle: .module) }
    static var waitingForService: String {
        String(localized: "Waiting for the background service…", bundle: .module)
    }
    static var serviceUnavailable: String {
        String(localized: "OSMates can’t reach its background service", bundle: .module)
    }
    static var noneRunning: String { String(localized: "No Machines Running", bundle: .module) }
    static var showLibrary: String { String(localized: "Show Library", bundle: .module) }
}
