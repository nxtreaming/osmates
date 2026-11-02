import Foundation
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesApplication

// A recording's index as the app, `recordings show` and `export` read it: a line each, which another process of the
// person's user may have written. A line that is kept reads back as itself, and every file the trajectory, the export
// and the videos name is one a recording makes, under the export's folders without `..` (ADR-0101, ADR-0103).
enum RecordingIndexFuzz {
    static let id = RecordingID("rec-0123456789ab") ?? RecordingID()
    static let folders = ["images/", "trees/", "casts/", "video/"]

    static let target = FuzzTarget(
        name: "recording-index", maximumSize: 16384,
        tokens: [
            #""file":""#, "screens/", "trees/", "exec/job-", "video-", ".png", ".json", ".cast", ".mp4", "../", "/",
            #""type":"screen""#, #""type":"tree""#, #""type":"cast""#, #""type":"castEnd""#, #""type":"video""#,
            #""type":"videoEnd""#, #""type":"open""#, #""type":"close""#, #""width":"#, #""height":"#,
            #""sha256":""#, #""job":"job-0123456789ab""#, #""seq":"#,
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let raw = bytes.split(separator: 0x0A).map { Data($0) }
        let (lines, problems) = RecordingTrajectory.lines(of: raw)
        guard lines.count + problems.count == raw.count else {
            fatalError("recording-index: a line neither kept nor named")
        }
        for (_, line) in lines {
            guard let data = try? line.line, (try? RecordingIndexLine.parse(data)) == line else {
                fatalError("recording-index: a line that does not read back as itself")
            }
        }
        let index = lines.map(\.line)
        var named: [String] = []
        _ = TrajectoryBuilder.build(id, records: [], index: index) { file in
            named.append(file)
            return RecordingFiles.exported(file)
        }
        for file in named + RecordingTrajectory.files(of: index).map(\.file)
            + RecordingFiles.videos(in: index).map(\.file)
        {
            check(file)
        }
        for line in index where line.type == .screen {
            _ = RecordingFileReader.screenLimit(width: line.width ?? 0, height: line.height ?? 0)
        }
    }

    static func check(_ file: String) {
        let exported = RecordingFiles.exported(file)
        guard RecordingFiles.isOwn(file), folders.contains(where: exported.hasPrefix),
            !exported.split(separator: "/").contains("..")
        else { fatalError("recording-index: \(file) is no file of a recording") }
    }

    static var seeds: [FuzzSeed] {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let actor = AuditActor(kind: .agent, session: "500@1", client: "claude-code", clientKind: "team")
        let machine = RecordedMachine(
            id: VirtualMachineID(UUID(uuid: (0x6F, 0x1C, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))), name: "dev",
            system: .linux, engine: .virtualization, width: 1280, height: 800, setting: .video)
        let png = Data("png".utf8)
        let sha256 = AuditDigest.sha256Hex(png)
        let screenshot = Screenshot(
            png: png, width: 1280, height: 800, frame: FrameID(epoch: DisplayEpoch(rawValue: 1), number: 1))
        let job = JobID("job-0123456789ab") ?? JobID()
        let open = RecordingIndexLine.open(at: date, seq: 1, by: actor, machine: machine)
        let close = RecordingIndexLine.close(at: date, reason: .sessionEnded, calls: 3, files: 3, bytes: 9)
        let session = [
            open,
            .screen(
                at: date, seq: 2, cause: .agent, screenshot: screenshot, file: RecordingFiles.screen(sha256),
                sha256: sha256),
            .tree(at: date, seq: 3, file: RecordingFiles.tree(3), bytes: 2, sha256: sha256),
            .cast(at: date, seq: 4, job: job, file: RecordingFiles.cast(job)),
            .castEnd(at: date, seq: 4, job: job, seen: 9, kept: 9, removed: 0, sha256: sha256, end: "exit 0"),
            close,
        ]
        let video = [
            open, .video(at: date, file: RecordingFiles.video(1)),
            .videoEnd(at: date, file: RecordingFiles.video(1), end: .closed, summary: nil, bytes: 9, sha256: sha256),
        ]
        let missed = [
            open, .missed(at: date, seq: 5, what: "screen", reason: "the display was off"),
            .capped(at: date, seq: 6, budget: .screens),
        ]
        func index(_ lines: [RecordingIndexLine]) -> [UInt8] {
            lines.reduce(into: []) { $0 += (try? $1.line).map { [UInt8]($0) } ?? [] }
        }
        return [
            FuzzSeed("session", index(session)),
            FuzzSeed("video", index(video)),
            FuzzSeed("missed-and-capped", index(missed)),
            FuzzSeed("close", index([open, close])),
            FuzzSeed("open-only", index([open])),
        ]
    }
}
