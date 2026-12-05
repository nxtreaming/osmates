import Foundation
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// The library's button for each action it performs, in the shared words (ADR-0104, ADR-0047 point 2).
enum RecoveryText {
    static func title(of action: RecoveryAction, needsFile: Bool = false) -> String {
        action.title(needsFile: needsFile)
    }

    static func identifier(of action: RecoveryAction) -> String {
        switch action {
        case .start(_, true, _): "library.startWithoutNetwork"
        case .start(_, _, true): "library.waitToStart"
        default: "library.action.\(action.kind.rawValue)"
        }
    }
}

// A failure's action from the library's alert or a detail: a destructive one asks first, a page opens in the browser,
// Account Settings… opens Settings > Account (ADR-0164 point 18), and Insert Disc… the Open panel of the Discs section
// (ADR-0204).
@MainActor
enum LibraryActions {
    static func perform(
        _ action: RecoveryAction, for failure: LibraryModel.Failure? = nil, in model: LibraryModel,
        openURL: OpenURLAction, settings: SettingsNavigation, openWindow: OpenWindowAction
    ) {
        switch action {
        case .accountSettings:
            settings.show(.account, with: openWindow)
        case .delete(let name):
            guard let item = model.items.first(where: { $0.name == name }) else { return }
            Task { await Confirmation.delete(item, in: model) }
        case .startFromDisk(let name, let inRecovery):
            Task { await Confirmation.startFromDisk(name, inRecovery: inRecovery, in: model) }
        case .insertDisc(let name):
            guard let item = model.items.first(where: { $0.name == name }) else { return }
            DiscPanel.choose(for: item.name, changing: item.disc != nil) { file in
                Task { await model.insertDisc(file, into: item) }
            }
        default:
            Task {
                if let url = await model.perform(action, for: failure) {
                    openURL(url)
                }
            }
        }
    }
}
