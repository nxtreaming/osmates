import Foundation
import Testing

// A machine's screen read through a stop, each frame with its time, kept as attachments only when the stop's check
// fails: what Windows showed is then in the run's evidence beside the worker's lines.
struct StopFrames {
    struct Frame {
        var elapsed: Duration
        var date: Date
        var file: URL?
        var failure: String?
    }

    // Every 2 s through the first 5 minutes, which hold the grace and the update screen's first read, then every 30 s.
    static let often = Duration.seconds(2)
    static let oftenFor = Duration.seconds(300)
    static let later = Duration.seconds(30)

    let machine: String
    let environment: IntegrationEnvironment
    let folder: URL
    let started = ContinuousClock.now
    let since = Date.now
    private(set) var frames: [Frame] = []
    private var next = ContinuousClock.now

    init(of machine: String, in environment: IntegrationEnvironment) throws {
        self.machine = machine
        self.environment = environment
        folder = environment.workDirectory.appending(path: "\(machine)-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    // A call before the next frame is due reads nothing.
    mutating func read() {
        let now = ContinuousClock.now
        guard now >= next else { return }
        let elapsed = now - started
        next = now + (elapsed < Self.oftenFor ? Self.often : Self.later)
        var frame = Frame(elapsed: elapsed, date: .now)
        let file = folder.appending(path: String(format: "%04d.png", frames.count))
        do {
            try environment.run(environment.cli, "vm", "screenshot", machine, "--output", file.path)
            frame.file = file
        } catch {
            frame.failure = "\(error)"
        }
        frames.append(frame)
    }

    // Each frame as `<machine>-stop-<seconds since the stop>s.png`, a list of their times, and the workers' lines.
    func keep() {
        var list: [String] = []
        for frame in frames {
            let seconds = String(format: "%06.1f", frame.elapsed / .seconds(1))
            let name = "\(machine)-stop-\(seconds)s.png"
            if let file = frame.file, let data = try? Data(contentsOf: file) {
                Attachment.record(data, named: name)
                list.append("+\(seconds) s  \(frame.date.ISO8601Format())  \(name)")
            } else {
                list.append("+\(seconds) s  \(frame.date.ISO8601Format())  no frame: \(frame.failure ?? "unreadable")")
            }
        }
        Attachment.record(list.joined(separator: "\n") + "\n", named: "\(machine)-stop-frames.txt")
        let logged =
            (try? environment.run(
                URL(filePath: "/usr/bin/log"), "show", "--start", "@\(Int(since.timeIntervalSince1970.rounded(.down)))",
                "--style", "compact", "--predicate",
                "subsystem == \"com.osmates.OSMates\" AND process == \"OSMatesWorker\"")) ?? "log show failed"
        Attachment.record(logged, named: "\(machine)-stop-worker.txt")
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }
}
