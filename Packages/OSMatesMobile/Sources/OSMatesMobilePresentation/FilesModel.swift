import OSMatesMobileApplication
import OSMatesMobileDomain
import Observation

// One folder of a machine.
@Observable
public final class FilesModel {
    public enum Page: Hashable, Sendable {
        case loading
        case shown([MachineFile])
        case failed(MacFailure)
    }

    public let reference: MachineReference
    public let place: MachinePlace
    public private(set) var page = Page.loading
    private var next: String?
    private let library: LibraryModel

    public init(_ reference: MachineReference, in place: MachinePlace, library: LibraryModel) {
        self.reference = reference
        self.place = place
        self.library = library
    }

    public var files: [MachineFile]? { if case .shown(let files) = page { files } else { nil } }
    public var hasMore: Bool { next != nil }

    public func read() async {
        do throws(MacFailure) {
            let first = try await readPage(after: nil)
            guard !Task.isCancelled else { return }
            page = .shown(first.files)
            next = first.next
        } catch {
            // What was read stays while the Mac is away, and goes once the Mac says it can't be read.
            guard !Task.isCancelled else { return }
            if case .refused = error { page = .failed(error) } else if files == nil { page = .failed(error) }
        }
    }

    public func readMore() async {
        guard let cursor = next, let files else { return }
        do throws(MacFailure) {
            let page = try await readPage(after: cursor)
            // It was read again from its start meanwhile.
            guard next == cursor, !Task.isCancelled else { return }
            let known = Set(files.map(\.name))
            self.page = .shown(files + page.files.filter { !known.contains($0.name) })
            next = page.next
        } catch {
            if case .refused = error { await read() }
        }
    }

    private func readPage(after cursor: String?) async throws(MacFailure) -> MachineFilePage {
        try await library.library.readGuest(reference) {
            [id = reference.machineID, place] link throws(MacFailure) in
            try await link.files(in: place, of: id, after: cursor)
        }
    }
}
