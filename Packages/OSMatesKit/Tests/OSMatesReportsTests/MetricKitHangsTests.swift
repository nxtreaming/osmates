import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesReports

@Suite(.timeLimit(.minutes(1))) struct MetricKitHangsTests {
    @Test func findsTheImagesThisProcessLoads() {
        let images = LoadedImages.byUUID()
        #expect(images.values.contains { $0.hasPrefix("/usr/lib/") })
        #expect(images.values.contains { $0.hasPrefix("/System/Library/Frameworks/") })
    }

    // MetricManager from macOS 27 on, MXMetricManager's payloads before it (ADR-0221).
    @Test func picksTheReportsOfTheMacsMacOS() {
        #expect(MetricKitReports.hangs(on: .floor) is MetricKitPayloadHangs)
        if #available(macOS 27.0, *) {
            #expect(MetricKitReports.hangs(on: .everyFeature) is MetricKitHangs)
        }
    }
}

// Before macOS 27 a hang's stacks are MXCallStackTree's documented JSON, which becomes the same reading MetricManager's
// report gives (ADR-0126 point 5, ADR-0221).
@Suite struct MetricKitPayloadHangsTests {
    static let app = UUID(uuidString: "70B89F27-1634-3580-A695-57CDB41D7743") ?? UUID()
    static let foundation = UUID(uuidString: "9F7E14A6-2B3D-3C31-9E4F-0A6B4C2D1E10") ?? UUID()

    // Apple's "MXCallStackTree" keys: callStacks, threadAttributed, callStackRootFrames, binaryUUID,
    // offsetIntoBinaryTextSegment, sampleCount, binaryName, address and subFrames.
    static let tree = Data(
        """
        {
          "callStackPerThread" : true,
          "callStacks" : [
            {
              "threadAttributed" : true,
              "callStackRootFrames" : [
                {
                  "binaryUUID" : "70B89F27-1634-3580-A695-57CDB41D7743",
                  "offsetIntoBinaryTextSegment" : 123,
                  "sampleCount" : 20,
                  "binaryName" : "OSMates",
                  "address" : 74565,
                  "subFrames" : [
                    {
                      "binaryUUID" : "9F7E14A6-2B3D-3C31-9E4F-0A6B4C2D1E10",
                      "offsetIntoBinaryTextSegment" : 456,
                      "sampleCount" : 20,
                      "binaryName" : "Foundation",
                      "address" : 1234
                    }
                  ]
                }
              ]
            },
            {
              "threadAttributed" : false,
              "callStackRootFrames" : []
            }
          ]
        }
        """.utf8)

    static func reading(_ json: Data) -> HangReading? {
        MetricKitPayloadHangs.reading(
            json: json, bundleIdentifier: "com.osmates.OSMates", applicationVersion: "0.2.0",
            start: Date(timeIntervalSince1970: 1_800_000_000), seconds: 2.5,
            loaded: [Self.foundation: "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation"])
    }

    @Test func readsThreadsFramesAndBinaries() throws {
        let reading = try #require(Self.reading(Self.tree))
        #expect(reading.bundleIdentifier == "com.osmates.OSMates" && reading.applicationVersion == "0.2.0")
        #expect(reading.seconds == 2.5)
        #expect(reading.threads.map(\.attributed) == [true, false])
        let root = try #require(reading.threads.first?.roots.first)
        #expect(
            root
                == HangReading.Node(
                    binary: Self.app, offset: 123, samples: 20,
                    children: [HangReading.Node(binary: Self.foundation, offset: 456, samples: 20)]))
        #expect(
            Set(reading.binaries) == [
                HangReading.Binary(uuid: Self.app, name: "OSMates", path: nil),
                HangReading.Binary(
                    uuid: Self.foundation, name: "Foundation",
                    path: "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation"),
            ])
    }

    @Test func keepsTheLimitsOfThreadsAndDepth() throws {
        var frame: [String: Any] = ["binaryUUID": Self.app.uuidString, "offsetIntoBinaryTextSegment": 1]
        for _ in 0..<(ReportLimits.depth + 10) {
            frame = ["binaryUUID": Self.app.uuidString, "offsetIntoBinaryTextSegment": 1, "subFrames": [frame]]
        }
        let stacks = Array(
            repeating: ["threadAttributed": false, "callStackRootFrames": [frame]] as [String: Any],
            count: ReportLimits.threads + 5)
        let json = try JSONSerialization.data(withJSONObject: ["callStacks": stacks])
        let reading = try #require(Self.reading(json))
        #expect(reading.threads.count == ReportLimits.threads)
        var depth = 0
        var node = reading.threads.first?.roots.first
        while let current = node {
            depth += 1
            node = current.children.first
        }
        #expect(depth == ReportLimits.depth)
    }

    @Test func refusesWhatIsNoCallStackTree() {
        #expect(Self.reading(Data("not json".utf8)) == nil)
        #expect(Self.reading(Data(#"{"callStackPerThread": true}"#.utf8)) == nil)
    }

    // The switch's readings pass only while it is on, as MetricManager's adapter's do.
    @Test func passesNothingOnceStopped() async throws {
        let hangs = MetricKitPayloadHangs()
        let stream = hangs.start()
        hangs.stop()
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }
}
