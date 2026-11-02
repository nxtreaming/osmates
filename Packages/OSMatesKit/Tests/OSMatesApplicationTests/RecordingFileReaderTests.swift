import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// What the app reads of a recording's folder: plain files only, each within its cap before it is read and held to its
// SHA-256 (ADR-0107 point 12).
@Suite(.timeLimit(.minutes(1))) struct RecordingFileReaderTests {
    let files = FakeHostFileSystem()
    let folder = URL(filePath: "/Recordings/machine/rec-0123456789ab", directoryHint: .isDirectory)

    func put(_ data: Data, at file: String) {
        files[file: folder.appending(path: file).path(percentEncoded: false)] = data
    }

    func screen(_ data: Data, width: Int = 4, height: Int = 2) -> RecordingIndexLine {
        let sha256 = AuditDigest.sha256Hex(data)
        let file = RecordingFiles.screen(sha256)
        put(data, at: file)
        return RecordingIndexLine.screen(
            at: .now, seq: 1, cause: .agent,
            screenshot: Screenshot(
                png: data, width: width, height: height, frame: FrameID(epoch: DisplayEpoch(rawValue: 1), number: 1)),
            file: file, sha256: sha256)
    }

    @Test func readsAPlainFile() throws {
        let data = Data("png".utf8)
        #expect(try RecordingFileReader(files: files).screen(screen(data), in: folder) == data)
        let tree = Data(#"{"elements":[]}"#.utf8)
        put(tree, at: "trees/7.json")
        let line = RecordingIndexLine.tree(
            at: .now, seq: 7, file: "trees/7.json", bytes: tree.count, sha256: AuditDigest.sha256Hex(tree))
        #expect(try RecordingFileReader(files: files).tree(line, in: folder) == tree)
    }

    @Test func refusesALink() throws {
        let line = screen(Data("png".utf8))
        files.addLink(folder.appending(path: "screens").path(percentEncoded: false))
        #expect(throws: RecordingFileProblem.notPlain(line.file ?? "")) {
            try RecordingFileReader(files: files).screen(line, in: folder)
        }
        var outside = line
        outside.file = "../other/screens/x.png"
        #expect(throws: RecordingFileProblem.notPlain("../other/screens/x.png")) {
            try RecordingFileReader(files: files).screen(outside, in: folder)
        }
    }

    // An index another process wrote may name any file; only the names osmatesd writes are read (ADR-0101 point 16).
    @Test(arguments: [
        "screens/../../outside.png", "screens/x.png", "screens/\(String(repeating: "A", count: 64)).png",
        "trees/../7.json", "/trees/7.json", "other/7.json",
    ])
    func refusesANameNoRecordingMakes(_ name: String) throws {
        var line = screen(Data("png".utf8))
        line.file = name
        put(Data("png".utf8), at: name)
        #expect(throws: RecordingFileProblem.notPlain(name)) {
            try RecordingFileReader(files: files).screen(line, in: folder)
        }
    }

    @Test func refusesAScreenPastItsSizeBeforeReading() throws {
        let limit = try #require(RecordingFileReader.screenLimit(width: 4, height: 2))
        let line = screen(Data(repeating: 7, count: Int(limit) + 1))
        #expect(throws: RecordingFileProblem.tooLarge(line.file ?? "", limit: limit)) {
            try RecordingFileReader(files: files).screen(line, in: folder)
        }
    }

    // Sides no screen has, as an index another process wrote may give, are refused before any arithmetic overflows.
    @Test func refusesSidesNoScreenHas() throws {
        var line = screen(Data("png".utf8))
        line.width = 1 << 32
        line.height = 1 << 32
        #expect(throws: RecordingFileProblem.notInIndex(line.file)) {
            try RecordingFileReader(files: files).screen(line, in: folder)
        }
        line.width = .max
        #expect(throws: RecordingFileProblem.notInIndex(line.file)) {
            try RecordingFileReader(files: files).screen(line, in: folder)
        }
        line.width = nil
        #expect(throws: RecordingFileProblem.notInIndex(line.file)) {
            try RecordingFileReader(files: files).screen(line, in: folder)
        }
        line.file = nil
        #expect(throws: RecordingFileProblem.notInIndex(nil)) {
            try RecordingFileReader(files: files).screen(line, in: folder)
        }
        #expect(RecordingFileReader.screenLimit(width: 0, height: 800) == nil)
    }

    @Test func namesASHA256ThatDiffers() throws {
        let line = screen(Data("png".utf8))
        put(Data("other".utf8), at: line.file ?? "")
        #expect(throws: RecordingFileProblem.differs(line.file ?? "")) {
            try RecordingFileReader(files: files).screen(line, in: folder)
        }
    }

    @Test func hashesAWholeCastAndKeepsItsFirst8MiB() async throws {
        let cast = Data(repeating: UInt8(ascii: "a"), count: (8 << 20) + 300)
        put(cast, at: "exec/job-0123456789ab.cast")
        let read = try await RecordingFileReader(files: files).cast(
            "exec/job-0123456789ab.cast", sha256: AuditDigest.sha256Hex(cast), in: folder)
        #expect(read.data.count == 8 << 20 && read.isCut)
        await #expect(throws: RecordingFileProblem.differs("exec/job-0123456789ab.cast")) {
            try await RecordingFileReader(files: files).cast("exec/job-0123456789ab.cast", sha256: "00", in: folder)
        }
        let small = try await RecordingFileReader(files: files, castShown: 1 << 30).cast(
            "exec/job-0123456789ab.cast", sha256: nil, in: folder)
        #expect(small.data == cast && !small.isCut)
    }

    @Test func refusesACastPastTheWritersCap() async throws {
        put(
            Data(repeating: 1, count: 1024 + Int(RecordingFileReader.castTrailer) + 1), at: "exec/job-0123456789ab.cast"
        )
        await #expect(
            throws: RecordingFileProblem.tooLarge(
                "exec/job-0123456789ab.cast", limit: 1024 + RecordingFileReader.castTrailer)
        ) {
            try await RecordingFileReader(files: files, castLimit: 1024).cast(
                "exec/job-0123456789ab.cast", sha256: nil, in: folder)
        }
    }

    // The writer's cut marker and its end's events follow the cap.
    @Test func readsACastCutAtItsCapWithItsMarkers() async throws {
        let cast = Data(repeating: UInt8(ascii: "a"), count: 1024 + 90)
        put(cast, at: "exec/job-0123456789ab.cast")
        let read = try await RecordingFileReader(files: files, castLimit: 1024, castShown: 512).cast(
            "exec/job-0123456789ab.cast", sha256: AuditDigest.sha256Hex(cast), in: folder)
        #expect(read.data == cast.prefix(512) && read.isCut)
    }

    // MARK: - Videos

    @Test func readsAVideoOnceItsWholeFileMatches() async throws {
        let video = Data(repeating: 9, count: 3 << 20)
        put(video, at: "video-1.mp4")
        let path = try await RecordingFileReader(files: files).video(
            "video-1.mp4", sha256: AuditDigest.sha256Hex(video), in: folder)
        #expect(path == folder.appending(path: "video-1.mp4").path(percentEncoded: false))
    }

    @Test func refusesAVideoThatDiffers() async throws {
        put(Data(repeating: 9, count: 1024), at: "video-1.mp4")
        await #expect(throws: RecordingFileProblem.differs("video-1.mp4")) {
            try await RecordingFileReader(files: files).video(
                "video-1.mp4", sha256: AuditDigest.sha256Hex(Data("other".utf8)), in: folder)
        }
    }

    @Test func refusesAVideoBehindALink() async throws {
        let video = Data(repeating: 9, count: 1024)
        files.addLink(folder.appending(path: "video-1.mp4").path(percentEncoded: false), to: "/Users/dat/movie.mp4")
        await #expect(throws: RecordingFileProblem.notPlain("video-1.mp4")) {
            try await RecordingFileReader(files: files).video(
                "video-1.mp4", sha256: AuditDigest.sha256Hex(video), in: folder)
        }
    }

    @Test func refusesAVideoPastTheBudget() async throws {
        let video = Data(repeating: 9, count: 2048)
        put(video, at: "video-1.mp4")
        await #expect(throws: RecordingFileProblem.tooLarge("video-1.mp4", limit: 1024)) {
            try await RecordingFileReader(files: files).video(
                "video-1.mp4", sha256: AuditDigest.sha256Hex(video), in: folder, limit: 1024)
        }
        #expect(files.opened.isEmpty, "refused before a read")
    }
}
