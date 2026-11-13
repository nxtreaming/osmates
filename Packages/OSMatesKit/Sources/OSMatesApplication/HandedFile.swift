import Foundation
import OSMatesDomain

// A file a client opened for osmatesd, which reads it through the descriptor alone, and the name it shows the person
// (ADR-0047). Opening one is the client's adapter's.
public struct HandedFile: Sendable {
    public let handle: FileHandle
    public let name: String
    // Where the client opened it, which only Linux from an ISO sends on, for its DVD drive (ADR-0204).
    public let url: URL?

    public init(handle: FileHandle, name: String, url: URL? = nil) {
        self.handle = handle
        self.name = name
        self.url = url
    }
}

// What a client hands for a creation: one file, or another app's machine folder as its entries, the file the person
// chose in it, and descriptors of the files an import reads, by their entries (ADR-0117). `folder` is the chosen
// folder's path, or the chosen file's folder's, which only resolves absolute parent hints.
public struct HandedSource: Sendable {
    public var folder: String?
    public var chosen: String?
    public var entries: [String]
    public var files: [HandedFile]

    public init(folder: String?, chosen: String?, entries: [String], files: [HandedFile]) {
        self.folder = folder
        self.chosen = chosen
        self.entries = entries
        self.files = files
    }

    // An ISO, an IPSW or a disk image: a source of one file.
    public init(_ file: HandedFile) {
        self.init(folder: nil, chosen: file.name, entries: [file.name], files: [file])
    }

    // The one file of a source of one.
    public var file: HandedFile? {
        files.count == 1 ? files[0] : nil
    }

    // What a creation's messages call it: the chosen file, or the folder.
    public var name: String {
        chosen ?? folder.map { ($0 as NSString).lastPathComponent } ?? files.first?.name ?? "the machine"
    }

    // The bounds both ends check (ADR-0117).
    public func checked() throws(ImportProblem) -> HandedSource {
        guard files.count <= ImportProblem.maximumFiles else { throw .tooManyFiles(files.count) }
        guard entries.count <= ImportProblem.maximumEntries,
            entries.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 && !$0.hasPrefix("/") }),
            (folder?.utf8.count ?? 0) <= Int(MAXPATHLEN)
        else { throw .malformed(.survey) }
        let names = Set(entries)
        guard files.allSatisfy({ names.contains($0.name) }), chosen.map(names.contains) ?? true else {
            throw .malformed(.survey)
        }
        return self
    }

    public func closeAll() {
        for file in files {
            try? file.handle.close()
        }
    }
}
