#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain

    // osmates.com in a folder, for Debug builds only: each post's body becomes `<id>.json`, and the discovery names the
    // kinds given or answers 404 for none. The UI and integration tests read what was "sent" there (ADR-0126).
    public struct FolderReportTransport: ReportTransport {
        private let folder: URL
        private let accepts: Set<ReportKind>?

        public init(folder: URL, accepts: Set<ReportKind>?) {
            self.folder = folder
            self.accepts = accepts
        }

        public func endpoint() async -> ReportDiscovery {
            accepts.map { .accepts($0, maxBytes: ReportLimits.maximumBytes) } ?? .missing
        }

        public func send(_ data: Data) async -> ReportSendOutcome {
            guard let envelope = try? ReportEnvelope.decode(data) else { return .refused(400) }
            guard accepts?.contains(envelope.kind) == true else { return .unavailable("it takes no \(envelope.kind)") }
            let file = folder.appending(path: "\(envelope.id.uuidString).json")
            guard !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return .duplicate }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: file, options: .withoutOverwriting)
                return .stored
            } catch {
                return .unavailable(error.localizedDescription)
            }
        }
    }
#endif
