import Foundation
import OSMatesDomain

// Help > Acknowledgments from a bundle's SPDX document, read through standard relationships only (ADR-0087).
public struct Acknowledgments: Sendable {
    public static let documentName = "OSMates.spdx.json"

    public enum Usage: Hashable, Comparable, Sendable {
        case linkedIntoOSMates
        case loadedByOSMates
        case inOSMates
        case linkedIntoAgent(GuestOperatingSystem)
        case onAnswerDisc
        case downloadedOnFirstUse

        private var order: Int {
            switch self {
            case .linkedIntoOSMates: 0
            case .loadedByOSMates: 1
            case .inOSMates: 2
            case .linkedIntoAgent(.linux): 3
            case .linkedIntoAgent(.macOS): 4
            case .linkedIntoAgent(.windows): 5
            case .onAnswerDisc: 6
            case .downloadedOnFirstUse: 7
            }
        }

        public static func < (lhs: Usage, rhs: Usage) -> Bool {
            lhs.order < rhs.order
        }
    }

    // In the order the sidebar shows them.
    public enum Section: Int, CaseIterable, Comparable, Hashable, Sendable {
        case osmates
        case agents
        case answerDisc
        case downloaded

        // The first that applies of the answer disc, the agents, OSMates and what is downloaded.
        init(_ usages: [Usage]) {
            if usages.contains(.onAnswerDisc) {
                self = .answerDisc
            } else if usages.contains(where: { if case .linkedIntoAgent = $0 { true } else { false } }) {
                self = .agents
            } else if usages.contains(where: { [.linkedIntoOSMates, .loadedByOSMates, .inOSMates].contains($0) }) {
                self = .osmates
            } else {
                self = .downloaded
            }
        }

        public static func < (lhs: Section, rhs: Section) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public struct Component: Identifiable, Hashable, Sendable {
        public var id: String
        public var name: String
        public var version: String?
        // Without SPDX's "Organization: " or "Person: ".
        public var supplier: String?
        public var license: String
        public var copyright: String?
        public var homepage: URL?
        public var source: URL?
        public var usages: [Usage]
        // Relative to the acknowledgments' folder, as the document names them.
        public var notices: [String]

        public var section: Section {
            Section(usages)
        }

        func matches(_ query: String) -> Bool {
            [name, version ?? "", license, copyright ?? ""].contains {
                $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }

        static func byName(_ lhs: Component, _ rhs: Component) -> Bool {
            switch lhs.name.localizedStandardCompare(rhs.name) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: (lhs.version ?? "").localizedStandardCompare(rhs.version ?? "") == .orderedAscending
            }
        }
    }

    public struct Group: Identifiable, Hashable, Sendable {
        public var section: Section
        public var components: [Component]

        public var id: Section {
            section
        }
    }

    public struct Notice: Hashable, Sendable {
        public var name: String
        public var text: String

        public init(name: String, text: String) {
            self.name = name
            self.text = text
        }

        // A notice that is not UTF-8 is read as Latin-1, which every byte sequence is.
        public static func text(_ data: Data) -> String {
            String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        }
    }

    public let folder: URL
    public let components: [Component]

    public init(contentsOf folder: URL) throws {
        let url = folder.appending(path: Self.documentName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AcknowledgmentsError.missingDocument(url.path)
        }
        let document: SPDXDocument
        do {
            document = try SPDXDocument.decoded(from: Data(contentsOf: url))
        } catch let error as AcknowledgmentsError {
            throw error
        } catch {
            throw AcknowledgmentsError.unreadableDocument(String(describing: error))
        }
        self.init(document: document, folder: folder)
    }

    public init(document: SPDXDocument, folder: URL) {
        self.folder = folder
        var usages: [String: Set<Usage>] = [:]
        var inApp = Set<String>()
        var notices: [String: [String]] = [:]
        let files = Dictionary(document.files.map { ($0.spdxID, $0) }, uniquingKeysWith: { first, _ in first })
        for relationship in document.relationships {
            let element = relationship.spdxElementId
            let related = relationship.relatedSpdxElement
            switch relationship.relationshipType {
            case .staticLink where element == OSMatesElement.app:
                usages[related, default: []].insert(.linkedIntoOSMates)
            case .staticLink:
                if let system = OSMatesElement.agentSystem(element) {
                    usages[related, default: []].insert(.linkedIntoAgent(system))
                }
            case .dynamicLink where element == OSMatesElement.app:
                usages[related, default: []].insert(.loadedByOSMates)
            case .contains where element == OSMatesElement.app:
                inApp.insert(related)
            case .contains where element == OSMatesElement.answerDisc:
                usages[related, default: []].insert(.onAnswerDisc)
            case .runtimeDependencyOf where related == OSMatesElement.app:
                usages[element, default: []].insert(.downloadedOnFirstUse)
            case .documentationOf:
                if let file = files[element] {
                    notices[related, default: []].append(file.fileName)
                }
            default:
                break
            }
        }
        for identifier in inApp where usages[identifier]?.contains(.onAnswerDisc) != true {
            usages[identifier, default: []].insert(.inOSMates)
        }
        let order = Dictionary(
            document.files.enumerated().map { ($0.element.fileName, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        let own = [OSMatesElement.app, OSMatesElement.answerDisc, OSMatesElement.diskImage]
        components = document.packages.compactMap { package in
            guard !own.contains(package.spdxID), OSMatesElement.agentSystem(package.spdxID) == nil,
                let used = usages[package.spdxID], !used.isEmpty
            else { return nil }
            return Component(
                id: package.spdxID, name: package.name, version: package.versionInfo,
                supplier: package.supplier.flatMap(Self.actor),
                license: package.licenseDeclared ?? SPDXDocument.noAssertion,
                copyright: package.copyrightText.flatMap { ["NOASSERTION", "NONE"].contains($0) ? nil : $0 },
                homepage: package.homepage.flatMap(Self.webURL), source: Self.webURL(package.downloadLocation),
                usages: used.sorted(),
                notices: (notices[package.spdxID] ?? []).sorted { order[$0, default: 0] < order[$1, default: 0] })
        }
    }

    // Name, version, license and copyright are searched; an empty query finds everything.
    public func groups(matching query: String = "") -> [Group] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let found = query.isEmpty ? components : components.filter { $0.matches(query) }
        return Section.allCases.compactMap { section in
            let members = found.filter { $0.section == section }.sorted(by: Component.byName)
            return members.isEmpty ? nil : Group(section: section, components: members)
        }
    }

    // In the document's order.
    public func notices(of component: Component) throws -> [Notice] {
        try component.notices.map { path in
            let url = try file(path)
            guard let data = try? Data(contentsOf: url) else { throw AcknowledgmentsError.missingNotice(path) }
            return Notice(name: url.lastPathComponent, text: Notice.text(data))
        }
    }

    private func file(_ path: String) throws -> URL {
        let relative = path.hasPrefix("./") ? path.dropFirst(2) : ""
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw AcknowledgmentsError.invalidNoticePath(path)
        }
        return folder.appending(path: String(relative))
    }

    private static func actor(_ text: String) -> String? {
        for prefix in ["Organization: ", "Person: ", "Tool: "] where text.hasPrefix(prefix) {
            return String(text.dropFirst(prefix.count))
        }
        return nil
    }

    private static func webURL(_ text: String) -> URL? {
        guard let url = URL(string: text), url.scheme == "https" || url.scheme == "http" else { return nil }
        return url
    }
}
