import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// Another app's Windows machine read in osmatesd's fourth child, `osmatesd --import-machine`, which holds only the
// handed descriptors, from 3 on, and reads a manifest of their entries on standard input. It prints one line that
// the parent decodes with the same bounds, keeping a name only when it is one of the entries it sent (ADR-0117).
public struct MachineImportReader: MachineImporter {
    public static let argument = "--import-machine"
    static let diskName = "disk.img"
    // Above what HandedSource.checked lets through: 4,096 entries and 1,024 files of 1,024 bytes and a folder's path,
    // each escaped to at most six times its size.
    static let largestManifest = 32 << 20
    static let progressEvery = Duration.milliseconds(500)

    let executable: URL
    // What osmatesd allows before it runs its executable: none once an update replaced it (ADR-0093 point 5).
    private let allow: @Sendable () async throws -> Void

    public init(executable: URL, allow: @escaping @Sendable () async throws -> Void = {}) {
        self.executable = executable
        self.allow = allow
    }

    struct Manifest: Codable, Equatable {
        var folder: String?
        var chosen: String?
        var entries: [String]
        // The handed files' entries, in their descriptors' order from 3.
        var files: [String]
    }

    enum Outcome: Codable, Equatable {
        case surveyed(ImportSurvey)
        case converted(ImportSurvey, written: UInt64)
        case refused(ImportProblem)
        case roomExceeded(needed: UInt64, available: UInt64)
        // The parent names the volume of the folder it chose.
        case volumeFilled
        case failed
    }

    // MARK: - The parent

    public func survey(_ source: HandedSource) async throws -> ImportSurvey {
        let source = try source.checked()
        let before = try Self.stamps(source)
        let outcome = try await run(source, arguments: ["--survey"], output: nil, progress: nil)
        try Self.unchanged(source, since: before)
        guard case .surveyed(let survey) = outcome else { throw ImageError.importFailed("printed no survey") }
        return survey
    }

    public func convert(
        _ source: HandedSource, into folder: URL, limit: UInt64, progress: @escaping @Sendable (UInt64) -> Void
    ) async throws -> ImportSurvey {
        let source = try source.checked()
        let before = try Self.stamps(source)
        let disk = folder.appending(path: Self.diskName)
        do {
            let outcome = try await run(
                source, arguments: ["--output", folder.path, "--limit", String(limit)], output: folder,
                progress: progress)
            if outcome == .volumeFilled { throw OutOfSpace.filled(writing: disk) }
            try Self.unchanged(source, since: before)
            guard case .converted(let survey, _) = outcome else { throw ImageError.importFailed("wrote no disk") }
            return survey
        } catch {
            try? FileManager.default.removeItem(at: disk)
            throw error
        }
    }

    private func run(
        _ source: HandedSource, arguments: [String], output: URL?, progress: (@Sendable (UInt64) -> Void)?
    ) async throws -> Outcome {
        let manifest = Manifest(
            folder: source.folder, chosen: source.chosen, entries: source.entries, files: source.files.map(\.name))
        let encoded = try JSONEncoder().encode(manifest)
        guard encoded.count <= Self.largestManifest else { throw ImportProblem.malformed(.survey) }
        try await allow()
        let watcher = output.map { folder in
            Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.progressEvery)
                    if let written = Self.taken(folder.appending(path: Self.diskName)) { progress?(written) }
                }
            }
        }
        defer { watcher?.cancel() }
        let ran = try await ImageChild.run(
            executable, arguments: [Self.argument] + arguments, stdin: encoded,
            descriptors: source.files.map(\.handle.fileDescriptor), name: "the machine's reader")
        guard let line = ran.line, let decoded = try? JSONDecoder().decode(Outcome.self, from: line) else {
            // What the child said stays out of the error: its words never reach a surface (ADR-0117).
            throw ImageError.importFailed(ran.ending)
        }
        return try Self.checked(decoded, sent: manifest).result()
    }

    // What the disk takes so far, as `du` counts it.
    private static func taken(_ file: URL) -> UInt64? {
        var status = stat()
        guard stat(file.path, &status) == 0 else { return nil }
        return UInt64(max(status.st_blocks, 0)) * 512
    }

    // Each handed file's size and modification time, which the read must find unchanged at its end.
    static func stamps(_ source: HandedSource) throws -> [String: (Int64, timespec)] {
        var stamps: [String: (Int64, timespec)] = [:]
        for file in source.files {
            var status = stat()
            guard fstat(file.handle.fileDescriptor, &status) == 0 else {
                throw ImportProblem.changedWhileRead(file: file.name)
            }
            stamps[file.name] = (Int64(status.st_size), status.st_mtimespec)
        }
        return stamps
    }

    static func unchanged(_ source: HandedSource, since before: [String: (Int64, timespec)]) throws {
        let after = try stamps(source)
        for (name, stamp) in before {
            guard let now = after[name], now.0 == stamp.0, now.1.tv_sec == stamp.1.tv_sec,
                now.1.tv_nsec == stamp.1.tv_nsec
            else { throw ImportProblem.changedWhileRead(file: name) }
        }
    }

    // The child's line under the decoder's bounds: a name it gives is one of the entries sent, or "a file".
    static func checked(_ outcome: Outcome, sent manifest: Manifest) throws -> Outcome {
        let names = Set(manifest.entries)
        let lasts = Set(manifest.entries.map { ($0 as NSString).lastPathComponent })
        func known(_ name: String) -> String { names.contains(name) || lasts.contains(name) ? name : "a file" }
        func survey(_ survey: ImportSurvey) throws -> ImportSurvey {
            var survey = try survey.checked()
            let expected = manifest.chosen ?? manifest.folder.map { ($0 as NSString).lastPathComponent }
            guard names.contains(survey.disk.file), expected.map({ $0 == survey.sourceName }) ?? true else {
                throw ImportProblem.malformed(.survey)
            }
            survey.leftBehind = try survey.leftBehind.map { item in
                guard case .otherDisks(let disks) = item else { return item }
                guard disks.allSatisfy(names.contains) else { throw ImportProblem.malformed(.survey) }
                return item
            }
            return survey
        }
        switch outcome {
        case .surveyed(let found):
            return .surveyed(try survey(found))
        case .converted(let found, let written):
            return .converted(try survey(found), written: written)
        case .refused(let problem):
            switch problem {
            case .stillOpen(let file): return .refused(.stillOpen(file: known(file)))
            case .outsideFolder(let file): return .refused(.outsideFolder(file: known(file)))
            case .missingFile(let name): return .refused(.missingFile(known(name)))
            case .notWindows(let hint, let file): return .refused(.notWindows(hint, file: file.map(known)))
            case .changedWhileRead(let file): return .refused(.changedWhileRead(file: known(file)))
            case .identityInUse, .librarySource, .otherMachine: return .refused(.malformed(.survey))
            case .tooManyFiles(let count) where count > ImportProblem.maximumFiles: return outcome
            case .tooManyFiles: return .refused(.malformed(.survey))
            default: return outcome
            }
        case .roomExceeded, .volumeFilled, .failed:
            return outcome
        }
    }

    // MARK: - The child

    // `arguments` follow `--import-machine`. Returns the exit status.
    public static func answer(_ arguments: [String]) -> Int32 {
        let stop = StopSignal()
        signal(SIGTERM, SIG_IGN)
        let terminated = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        terminated.setEventHandler {
            stop.raise()
            _exit(EXIT_FAILURE)
        }
        terminated.resume()
        let input = FileHandle.standardInput
        let data = (try? input.read(upToCount: largestManifest + 1)) ?? Data()
        let outcome: Outcome
        if data.count > largestManifest {
            outcome = .refused(.malformed(.survey))
        } else if let manifest = try? JSONDecoder().decode(Manifest.self, from: data) {
            let descriptors = manifest.files.indices.map { Int32(3 + $0) }
            outcome = Self.outcome(manifest, descriptors: descriptors, arguments: arguments, stop: stop)
        } else {
            outcome = .refused(.malformed(.survey))
        }
        if let line = try? JSONEncoder().encode(outcome) {
            FileHandle.standardOutput.write(line + Data("\n".utf8))
        }
        switch outcome {
        case .surveyed, .converted:
            return EXIT_SUCCESS
        default:
            return EXIT_FAILURE
        }
    }

    static func outcome(_ manifest: Manifest, descriptors: [Int32], arguments: [String], stop: StopSignal) -> Outcome {
        var inputs: [String: ImageInput] = [:]
        for (name, descriptor) in zip(manifest.files, descriptors) {
            guard let input = try? ImageInput(FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)) else {
                return .refused(.malformed(.survey))
            }
            inputs[name] = input
        }
        let files = NamedFiles(
            folder: manifest.folder,
            sourceName: manifest.chosen ?? manifest.folder.map { ($0 as NSString).lastPathComponent } ?? "",
            chosen: manifest.chosen, entries: manifest.entries, inputs: inputs)
        do {
            let found = try MachineImportSurveyor.survey(files)
            guard let output = value(of: "--output", in: arguments) else { return .surveyed(found.survey) }
            guard let limit = value(of: "--limit", in: arguments).flatMap(UInt64.init) else { return .failed }
            if found.survey.disk.sparseOnly, found.survey.disk.estimate > limit {
                return .roomExceeded(needed: found.survey.disk.estimate, available: limit)
            }
            let folder = URL(filePath: output, directoryHint: .isDirectory)
            let writer = try SparseFileWriter(
                creating: folder.appending(path: diskName), stop: stop, limit: limit)
            try found.disk.copy(
                into: writer, size: max(found.survey.disk.virtualSize, MachineConfiguration.minimumDiskSize))
            return .converted(found.survey, written: writer.written)
        } catch let problem as ImportProblem {
            return .refused(problem)
        } catch ImageError.roomExceeded(let needed, let available) {
            return .roomExceeded(needed: needed, available: available)
        } catch is VolumeFilled {
            return .volumeFilled
        } catch ImageError.unsupportedImage(.tooLarge(let size)) {
            return .refused(.tooLarge(size))
        } catch {
            FileHandle.standardError.write(Data(String(describing: error).utf8))
            return .failed
        }
    }

    private static func value(of option: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: option), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}

extension MachineImportReader.Outcome {
    func result() throws -> MachineImportReader.Outcome {
        switch self {
        case .surveyed, .converted, .volumeFilled: return self
        case .refused(let problem): throw problem
        case .roomExceeded(let needed, let available): throw ImportRoomExceeded(needed: needed, available: available)
        case .failed: throw ImageError.importFailed("could not read the files")
        }
    }
}
