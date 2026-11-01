import Foundation
import MetricKit
import OSMatesDomain
import Testing

@testable import OSMatesReports

// MetricKit's hangs as the probe metrickit-hangs records them, decoded as MetricKit's own DiagnosticReport
// (ADR-0126 point 5). Its files come from the probe's group run; none exists yet.
@Suite(.timeLimit(.minutes(1))) struct MetricKitHangsTests {
    static let fixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/MetricKit")

    @Test(.disabled("Waits for the probe metrickit-hangs: no hang recorded by MetricKit on macOS 27 exists yet"))
    func mapsRecordedReports() throws {
        let files = try FileManager.default.contentsOfDirectory(at: Self.fixtures, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        #expect(!files.isEmpty)
        for file in files {
            let report = try JSONDecoder().decode(MetricKit.DiagnosticReport.self, from: Data(contentsOf: file))
            let reading = try #require(MetricKitHangs.reading(report, loaded: MetricKitHangs.loadedImages()))
            #expect(reading.seconds > 0 && !reading.threads.isEmpty && !reading.binaries.isEmpty)
            #expect(ReportProcess(bundleIdentifier: reading.bundleIdentifier) != nil)
        }
    }

    @Test func findsTheImagesThisProcessLoads() {
        let images = MetricKitHangs.loadedImages()
        #expect(images.values.contains { $0.hasPrefix("/usr/lib/") })
        #expect(images.values.contains { $0.hasPrefix("/System/Library/Frameworks/") })
    }
}
