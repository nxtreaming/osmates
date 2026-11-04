import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The library's button for each action it performs: short, named by its result (ADR-0104).
enum RecoveryText {
    static func title(of action: RecoveryAction, needsFile: Bool = false) -> String {
        switch action {
        case .start(_, true, _): String(localized: "Start Without Network")
        case .start(_, _, true): String(localized: "Wait to Start")
        case .startFromDisk: String(localized: "Start From Disk…")
        case .resumeCreation(_, let file):
            file != nil && needsFile ? String(localized: "Choose the File and Resume…") : String(localized: "Resume")
        case .delete: String(localized: "Delete…")
        case .renewHostKey: String(localized: "Use the New Key")
        case .openPage: String(localized: "Open Download Page")
        case .openLoginItems: String(localized: "Open Login Items Settings")
        case .changeDiscAnyway(_, .eject): String(localized: "Eject Anyway")
        case .changeDiscAnyway(_, .insert): String(localized: "Change Anyway")
        default: String(localized: "Start")
        }
    }

    static func identifier(of action: RecoveryAction) -> String {
        switch action {
        case .start(_, true, _): "library.startWithoutNetwork"
        case .start(_, _, true): "library.waitToStart"
        default: "library.action.\(action.kind.rawValue)"
        }
    }
}

// A failure's action from the library's alert or a detail: a destructive one asks first, and a page opens in the
// browser.
@MainActor
enum LibraryActions {
    static func perform(
        _ action: RecoveryAction, for failure: LibraryModel.Failure? = nil, in model: LibraryModel,
        openURL: OpenURLAction
    ) {
        switch action {
        case .delete(let name):
            guard let item = model.items.first(where: { $0.name == name }) else { return }
            Task { await Confirmation.delete(item, in: model) }
        case .startFromDisk(let name):
            Task { await Confirmation.startFromDisk(name, in: model) }
        default:
            Task {
                if let url = await model.perform(action, for: failure) {
                    openURL(url)
                }
            }
        }
    }
}
