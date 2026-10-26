import Foundation
import OSMatesSBOM
import Observation

// Help > Acknowledgments over the app's own SPDX document (ADR-0087).
@MainActor
@Observable
public final class AcknowledgmentsModel {
    public enum Notices: Equatable, Sendable {
        case none
        case loading
        // With the component they belong to.
        case loaded(Acknowledgments.Component.ID, [Acknowledgments.Notice])
        case failed(AcknowledgmentsError)
    }

    public private(set) var acknowledgments: Acknowledgments?
    public private(set) var problem: AcknowledgmentsError?
    public var query = ""
    public var selection: Acknowledgments.Component.ID? {
        didSet {
            if selection != oldValue {
                notices = .loading
            }
        }
    }
    public private(set) var notices = Notices.none
    @ObservationIgnored private let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    // Once, when the window first shows.
    public func load() {
        guard acknowledgments == nil, problem == nil else { return }
        do {
            acknowledgments = try Acknowledgments(contentsOf: folder)
        } catch let error as AcknowledgmentsError {
            problem = error
        } catch {
            problem = .unreadableDocument(String(describing: error))
        }
    }

    public var groups: [Acknowledgments.Group] {
        acknowledgments?.groups(matching: query) ?? []
    }

    // The selection, while the search shows it.
    public var selected: Acknowledgments.Component? {
        guard let selection else { return nil }
        return groups.lazy.flatMap(\.components).first { $0.id == selection }
    }

    // Off the main actor: Rust's notice alone is 1.4 MB. A selection that changed meanwhile keeps its own.
    public func loadNotices() async {
        guard let acknowledgments, let component = selected else {
            notices = .none
            return
        }
        notices = .loading
        let result = await Task.detached(priority: .userInitiated) {
            Result { try acknowledgments.notices(of: component) }
        }.value
        guard selected?.id == component.id else { return }
        switch result {
        case .success(let read):
            notices = .loaded(component.id, read)
        case .failure(let error as AcknowledgmentsError):
            notices = .failed(error)
        case .failure(let error):
            notices = .failed(.unreadableDocument(String(describing: error)))
        }
    }
}
