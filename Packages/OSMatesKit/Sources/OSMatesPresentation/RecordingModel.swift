import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// What a step of a recording has to show, in the step pane's order: every step has its details.
public enum RecordingMedia: String, CaseIterable, Hashable, Sendable {
    case screen
    // The display's video at the step's time (ADR-0101 point 13).
    case video
    case output
    // The accessibility tree the agent read.
    case tree
    // The time, the call's ID, its outcome, the pointer's moves and each request osmatesd ran for it.
    case details
}

// Steps from the same trajectory as `osmates recordings show`; media read on demand (ADR-0107 points 10 to 12).
@MainActor
@Observable
public final class RecordingModel {
    public struct Step: Identifiable, Hashable, Sendable {
        public var id: Int
        public var time: Date?
        public var isSystem: Bool
        // The tool, or for a system step the event, such as controlStarted.
        public var name: String
        public var callID: String?
        public var message: String
        // The first request's, and its words as the trajectory has them.
        public var result: AuditOutcome.Result?
        public var outcome: String?
        public var screens: [String]
        public var unchanged: Bool
        public var casts: [String]
        public var trees: [String]
        public var pointer: [RecordedPointer]
        public var requests: [TrajectoryRequest]
        public var media: [RecordingMedia]
    }

    public enum ScreenState: Sendable {
        // Its SHA-256 matched; the window decodes it as PNG of this size.
        case verified(Data, width: Int, height: Int)
        case unavailable(any Error)
    }

    public enum OutputState: Sendable {
        case text(AsciicastText)
        case unavailable(any Error)
    }

    // An element of the tree's outline, in preorder.
    public struct TreeNode: Identifiable, Sendable {
        public let id: Int
        public let element: AccessibilityElement
        public var children: [TreeNode]?
    }

    public enum TreeState: Sendable {
        // Every string escaped.
        case tree([TreeNode])
        case unavailable(any Error)
    }

    public enum VideoState: Sendable {
        // The file once its SHA-256 matched, and the step's second in it.
        case ready(URL, at: TimeInterval)
        case unavailable(any Error)
    }

    public let id: RecordingID
    public private(set) var export: RecordingExport?
    public private(set) var steps: [Step] = []
    public private(set) var isLoading = false
    public private(set) var problem: (any Error)?
    @ObservationIgnored private let recordings: any RecordingService
    @ObservationIgnored private let audit: any AuditService
    @ObservationIgnored private let reader: RecordingFileReader
    @ObservationIgnored private let files: any HostFileSystem
    @ObservationIgnored private let quickLookFolder: URL
    @ObservationIgnored private var copies: [String] = []
    // A video's path once its SHA-256 matched, by its file and that SHA-256.
    @ObservationIgnored private var videos: [String: String] = [:]

    // `quickLookFolder` is the app's temporary folder for Quick Look's copies, which it empties at launch.
    public init(
        id: RecordingID, recordings: any RecordingService, audit: any AuditService, reader: RecordingFileReader,
        files: any HostFileSystem, quickLookFolder: URL
    ) {
        self.id = id
        self.recordings = recordings
        self.audit = audit
        self.reader = reader
        self.files = files
        self.quickLookFolder = quickLookFolder
    }

    // Once, and again by Reload for a recording still open.
    public func load() async {
        isLoading = true
        do {
            let export = try await RecordingTrajectory(recordings: recordings, audit: audit).build(id, paths: .absolute)
            self.export = export
            steps = export.document.steps.map { step(of: $0, in: export) }
            problem = nil
        } catch {
            problem = error
        }
        isLoading = false
    }

    public var machine: RecordedMachine? {
        export?.machine
    }

    public var isOpen: Bool {
        export?.isOpen ?? false
    }

    public var opened: Date? {
        export?.index.first { $0.type == .open }?.date
    }

    public var closed: (date: Date?, reason: RecordingCloseReason?)? {
        guard let close = export?.index.last(where: { $0.type == .close }) else { return nil }
        return (close.date, close.closeReason)
    }

    private func step(of step: TrajectoryStep, in export: RecordingExport) -> Step {
        let extra = step.extra?.osmates
        let content = step.observation?.results.flatMap(\.content) ?? []
        let screens = content.compactMap(\.source?.path).map { relative($0, in: export.folder) }
        let casts = (extra?.casts ?? []).map { relative($0, in: export.folder) }
        let trees = (extra?.trees ?? []).map { relative($0, in: export.folder) }
        let time = step.timestamp.flatMap { try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0) }
        var media: [RecordingMedia] = []
        if !screens.isEmpty {
            media.append(.screen)
        }
        if time.flatMap({ video(at: $0, in: export) }) != nil {
            media.append(.video)
        }
        if !casts.isEmpty {
            media.append(.output)
        }
        if !trees.isEmpty {
            media.append(.tree)
        }
        media.append(.details)
        let call = step.toolCalls?.first
        return Step(
            id: step.stepID, time: time, isSystem: step.source == .system,
            name: call?.functionName ?? extra?.event ?? "", callID: call?.toolCallID, message: step.message,
            result: extra?.requests?.first?.outcome?.result,
            outcome: content.first { $0.type == .text }?.text, screens: screens, unchanged: extra?.unchanged == true,
            casts: casts, trees: trees, pointer: extra?.pointer ?? [], requests: extra?.requests ?? [], media: media)
    }

    // A path in the recording's folder from the trajectory's absolute one.
    private func relative(_ path: String, in folder: URL) -> String {
        let base = folder.path(percentEncoded: false)
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    // MARK: - A step's media

    // Read and hashed off the main actor.
    public func screen(of step: Step) async -> ScreenState? {
        guard let file = step.screens.first, let export else { return nil }
        guard let line = export.index.first(where: { $0.type == .screen && $0.file == file }),
            let width = line.width, let height = line.height
        else { return .unavailable(RecordingFileProblem.notInIndex(file)) }
        let reader = reader
        let read = await Task.detached { Result { try reader.screen(line, in: export.folder) } }.value
        switch read {
        case .success(let data): return .verified(data, width: width, height: height)
        case .failure(let error): return .unavailable(error)
        }
    }

    public func output(of step: Step) async -> OutputState? {
        guard !step.casts.isEmpty, let export else { return nil }
        let casts = step.casts.map { file in (file, export.files.first { $0.file == file }?.sha256) }
        let reader = reader
        let read = await Task.detached {
            var text = AsciicastText()
            for (file, sha256) in casts {
                let (data, isCut) = try await reader.cast(file, sha256: sha256, in: export.folder)
                let rendered = try AsciicastText.render(data, isCut: isCut)
                text.lines += rendered.lines
                text.isCut = text.isCut || rendered.isCut
                text.unreadable += rendered.unreadable
            }
            return text
        }.result
        switch read {
        case .success(let text): return .text(text)
        case .failure(let error): return .unavailable(error)
        }
    }

    // Held to the shape osmatesd let through when it was captured, as another process may have written the file.
    public func tree(of step: Step) async -> TreeState? {
        guard let file = step.trees.first, let export else { return nil }
        guard let line = export.index.first(where: { $0.type == .tree && $0.file == file }) else {
            return .unavailable(RecordingFileProblem.notInIndex(file))
        }
        let reader = reader
        let read = await Task.detached {
            Result {
                let tree = try JSONDecoder().decode(
                    AccessibilityTree.self, from: try reader.tree(line, in: export.folder))
                try tree.validateOutline()
                return Self.outline(of: tree.escaped())
            }
        }.value
        switch read {
        case .success(let nodes): return .tree(nodes)
        case .failure(let error): return .unavailable(error)
        }
    }

    // The flat preorder array as an outline by each element's depth, built without recursion.
    nonisolated static func outline(of tree: AccessibilityTree) -> [TreeNode] {
        var roots: [TreeNode] = []
        var open: [TreeNode] = []
        func closeLast() {
            var node = open.removeLast()
            if node.children?.isEmpty == true {
                node.children = nil
            }
            if open.isEmpty {
                roots.append(node)
            } else {
                open[open.count - 1].children?.append(node)
            }
        }
        for (index, element) in tree.elements.enumerated() {
            while open.count > max(element.depth, 0) {
                closeLast()
            }
            open.append(TreeNode(id: index, element: element, children: []))
        }
        while !open.isEmpty {
            closeLast()
        }
        return roots
    }

    // The video that covers the time, once it ended with a SHA-256, and the second the time is in it.
    private func video(at time: Date, in export: RecordingExport) -> (file: String, sha256: String, at: TimeInterval)? {
        for line in export.index where line.type == .video {
            guard let file = line.file, let start = line.date,
                let end = export.index.first(where: { $0.type == .videoEnd && $0.file == file }),
                let sha256 = end.sha256, let stop = end.date, start <= time, time <= stop
            else { continue }
            return (file, sha256, time.timeIntervalSince(start))
        }
        return nil
    }

    // The whole file is hashed once; a step after it takes the path its SHA-256 matched.
    public func video(of step: Step) async -> VideoState? {
        guard let export, let time = step.time, let found = video(at: time, in: export) else { return nil }
        let key = found.file + "\n" + found.sha256
        if let path = videos[key] {
            return .ready(URL(filePath: path), at: found.at)
        }
        do {
            let path = try await reader.video(found.file, sha256: found.sha256, in: export.folder)
            videos[key] = path
            return .ready(URL(filePath: path), at: found.at)
        } catch {
            return .unavailable(error)
        }
    }

    // MARK: - Quick Look

    // A copy of the step's verified screen named "<machine> step <n>.png", which Quick Look shows full size; the
    // copies go when the recording closes.
    public func quickLookCopy(of step: Step) async throws -> URL? {
        guard case .verified(let data, _, _)? = await screen(of: step) else { return nil }
        let machine = (machine?.name ?? id.description).map { "/:".contains($0) ? "-" : $0 }
        let copy = quickLookFolder.appending(path: "\(String(machine)) step \(step.id).png")
        let path = copy.path(percentEncoded: false)
        let sink = try files.createFile(path)
        do {
            try await sink.write(data)
            _ = try await sink.finish()
        } catch {
            await sink.cancel()
            throw error
        }
        if !copies.contains(path) {
            copies.append(path)
        }
        return copy
    }

    public func close() {
        for copy in copies {
            try? files.remove(copy)
        }
        copies = []
    }
}
