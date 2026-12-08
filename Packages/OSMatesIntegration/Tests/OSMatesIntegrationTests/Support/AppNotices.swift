import AppKit
import Foundation
import Testing

// What `IntegrationTests.Notices` reads and sets of OSMates.app and osmatesd: whether the app runs, hidden or in front,
// their defaults, and the lines a Debug app writes for each post, skip and withdrawal (ADR-0110 point 17).
extension IntegrationEnvironment {
    static let appIdentifier = "com.osmates.OSMates"

    struct NoticeLine: Decodable {
        var event: String
        var id: String
        var thread: String?
        var title: String?
        var body: String?
        var level: String?
        var sound: Bool?
        var actions: [Action]?
        var active: Bool
        var hidden: Bool
        var date: Date

        struct Action: Decodable {
            var identifier: String
        }
    }

    static var runningApps: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: appIdentifier)
    }

    // As the person quits it; one that does not end in 10 seconds is ended.
    static func quitTheApp() async throws {
        for app in runningApps {
            app.terminate()
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !runningApps.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        for app in runningApps {
            app.forceTerminate()
        }
    }

    func writeDefault(_ domain: String, _ key: String, _ value: String, integer: Bool = false) throws {
        try run(URL(filePath: "/usr/bin/defaults"), "write", domain, key, integer ? "-int" : "-string", value)
    }

    func deleteDefault(_ domain: String, _ key: String) {
        _ = try? run(URL(filePath: "/usr/bin/defaults"), "delete", domain, key)
    }

    static func noticeLines(_ log: URL) -> [NoticeLine] {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").compactMap { try? decoder.decode(NoticeLine.self, from: Data($0.utf8)) }
    }

    // When each of the machine's events after `sequence` that contains `text` happened, as `vm events` prints it.
    func dates(of text: String, of machine: String, after sequence: UInt64) throws -> [Date] {
        try events(of: machine, after: sequence).filter { $0.contains(text) }.compactMap { line in
            line.components(separatedBy: "  ").dropFirst().first.flatMap { try? Date($0, strategy: .iso8601) }
        }
    }
}
