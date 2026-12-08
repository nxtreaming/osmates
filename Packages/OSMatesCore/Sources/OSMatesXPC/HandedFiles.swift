import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// A client opens the installation file a person names, and osmatesd reads it through the descriptor alone, so that
// neither osmatesd nor a worker reads the person's folders by path (ADR-0047).
public enum HandedFiles {
    public static func open(_ url: URL) throws -> HandedFile {
        HandedFile(handle: try FileHandle(forReadingFrom: url), name: url.lastPathComponent, url: url)
    }

    // The file a dropped or opened URL names: a Finder alias and a symlink are followed, as the open panel does
    // (ADR-0122).
    public static func resolved(_ url: URL) -> URL {
        let target = (try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting])) ?? url
        return target.resolvingSymlinksInPath()
    }

    // The files an import may read, by name; the chosen file is handed whatever its name (ADR-0117). A VM.bundle's
    // platform files and ASIF disks too (ADR-0147 point 4).
    static let importedSuffixes = [".vmx", ".vmdk", ".qcow2", ".img", ".raw", ".asif"]
    static let importedNames = [
        "config.plist", "DiskDescriptor.xml", "HardwareModel", "MachineIdentifier", "AuxiliaryStorage",
    ]
    static let deepest = 2
    // Apps keep saved states further down; below `deepest` the walk lists only those (ADR-0147 point 6).
    static let savedStateDepth = 4

    public static func isImported(_ name: String) -> Bool {
        importedNames.contains(name) || importedSuffixes.contains { name.lowercased().hasSuffix($0) }
    }

    // Another app's machine as the person chose it: a folder, walked to depth 2 and to depth 4 for saved states, or a
    // file with the regular files of its folder. No link is followed: the walk skips them, and a file opens with
    // O_NOFOLLOW_ANY (ADR-0117).
    public static func openSource(_ url: URL) throws -> HandedSource {
        raiseOpenFileLimit()
        var status = stat()
        guard lstat(url.path, &status) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let isFolder = status.st_mode & S_IFMT == S_IFDIR
        guard isFolder || status.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        let folder = isFolder ? url : url.deletingLastPathComponent()
        let chosen = isFolder ? nil : url.lastPathComponent
        let root = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(root) }
        var walk = Walk()
        try walk.read(
            root, prefix: "", depth: 1, deepest: isFolder ? deepest : 1,
            savedStateDepth: isFolder ? savedStateDepth : 1)
        let holdsDescriptor = Set(
            walk.files.filter { ($0 as NSString).lastPathComponent == "DiskDescriptor.xml" }.map {
                ($0 as NSString).deletingLastPathComponent
            })
        let wanted = walk.files.filter { entry in
            entry == chosen || isImported((entry as NSString).lastPathComponent)
                || holdsDescriptor.contains((entry as NSString).deletingLastPathComponent)
        }
        guard wanted.count <= ImportProblem.maximumFiles else { throw ImportProblem.tooManyFiles(wanted.count) }
        var files: [HandedFile] = []
        do {
            for entry in wanted {
                let descriptor = openat(root, entry, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                files.append(
                    HandedFile(handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), name: entry))
            }
        } catch {
            for file in files { try? file.handle.close() }
            throw error
        }
        return HandedSource(
            folder: folder.path(percentEncoded: false), chosen: chosen, entries: walk.entries, files: files)
    }

    // An entry for each name to `deepest`, files and folders, then saved states alone; ImportProblem.maximumEntries
    // bounds each part.
    private struct Walk {
        var entries: [String] = []
        var files: [String] = []
        var namesBelow = 0

        mutating func read(_ folder: Int32, prefix: String, depth: Int, deepest: Int, savedStateDepth: Int) throws {
            let copy = dup(folder)
            guard copy >= 0, let directory = fdopendir(copy) else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            defer { closedir(directory) }
            var names: [String] = []
            while let item = readdir(directory) {
                let name = withUnsafeBytes(of: item.pointee.d_name) { raw in
                    String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
                }
                guard name != ".", name != "..", !name.hasPrefix("._") else { continue }
                names.append(name)
            }
            let listsAll = depth <= deepest
            for name in names.sorted() {
                let entry = prefix + name
                if listsAll {
                    entries.append(entry)
                    guard entries.count <= ImportProblem.maximumEntries else {
                        throw ImportProblem.tooManyFiles(entries.count)
                    }
                } else {
                    // A folder chosen by mistake, such as the home folder, isn't read whole.
                    namesBelow += 1
                    guard namesBelow <= ImportProblem.maximumEntries else { return }
                    if ImportSurvey.isSavedState(entry), entries.count < ImportProblem.maximumEntries {
                        entries.append(entry)
                    }
                }
                var status = stat()
                guard fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                switch status.st_mode & S_IFMT {
                case S_IFREG where listsAll:
                    files.append(entry)
                case S_IFDIR
                where depth < deepest || depth < savedStateDepth && namesBelow < ImportProblem.maximumEntries:
                    let child = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard child >= 0 else { continue }
                    defer { close(child) }
                    try read(
                        child, prefix: entry + "/", depth: depth + 1, deepest: deepest, savedStateDepth: savedStateDepth
                    )
                default:
                    break
                }
            }
        }
    }

    // The file a disk is exported into, which osmatesd writes through the descriptor alone and empties only once it
    // checked it: never truncated here, made new unless `replacing`, and no link followed (ADR-0147 point 8). `created`
    // says whether this call made it, so that a failed export deletes only a file it made.
    public static func create(_ url: URL, replacing: Bool) throws -> (file: HandedFile, created: Bool) {
        let flags = O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC
        var descriptor = Darwin.open(url.path, flags | O_EXCL, 0o644)
        var created = descriptor >= 0
        if descriptor < 0, errno == EEXIST, replacing {
            descriptor = Darwin.open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            created = false
        }
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return (
            HandedFile(
                handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), name: url.lastPathComponent),
            created
        )
    }

    // A source of up to 1,024 descriptors needs more than macOS's default soft limit of 256; the limit is the
    // process's, which a child osmatesd starts inherits.
    public static func raiseOpenFileLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let wanted = min(limit.rlim_max, 8192)
        guard limit.rlim_cur < wanted else { return }
        limit.rlim_cur = wanted
        setrlimit(RLIMIT_NOFILE, &limit)
    }
}
