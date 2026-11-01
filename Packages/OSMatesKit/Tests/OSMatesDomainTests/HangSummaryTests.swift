import Foundation
import Testing

@testable import OSMatesDomain

// A MetricKit hang as a report keeps it: its process, its length and its stacks of UUIDs, offsets and sample counts
// (ADR-0126 point 5).
@Suite struct HangSummaryTests {
    static let since = Date(timeIntervalSince1970: 1_793_500_000)
    static let own = UUID(uuidString: "0A1B2C3D-4E5F-4607-8819-2A3B4C5D6E7F") ?? UUID()
    static let appKit = UUID(uuidString: "6D2F1A44-3B0C-3E5D-9F8A-1B2C3D4E5F60") ?? UUID()
    static let kernel = UUID(uuidString: "F63BF418-8F75-34A4-AAF1-8CAF2B9B6A05") ?? UUID()
    static let other = UUID(uuidString: "9F8E7D6C-5B4A-4392-8170-6F5E4D3C2B1A") ?? UUID()

    static let binaries = [
        HangReading.Binary(uuid: own, name: "OSMates", path: nil),
        HangReading.Binary(
            uuid: appKit, name: "AppKit", path: "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"),
        HangReading.Binary(
            uuid: kernel, name: "libsystem_kernel.dylib", path: "/usr/lib/system/libsystem_kernel.dylib"),
        HangReading.Binary(uuid: other, name: "Acme Build Box", path: "/Users/janeappleseed/Library/Acme.dylib"),
    ]

    static func reading(
        bundle: String = "com.osmates.OSMates", version: String = "0.1.0", start: Date = since.addingTimeInterval(60),
        threads: [HangReading.Thread]? = nil
    ) -> HangReading {
        HangReading(
            bundleIdentifier: bundle, applicationVersion: version, start: start, seconds: 4.2,
            threads: threads ?? [
                HangReading.Thread(
                    attributed: true,
                    roots: [
                        HangReading.Node(
                            binary: own, offset: 81920, samples: 42,
                            children: [
                                HangReading.Node(
                                    binary: appKit, offset: 3_211_264, samples: 42,
                                    children: [HangReading.Node(binary: kernel, offset: 10996, samples: 40)]),
                                HangReading.Node(binary: other, offset: 4096, samples: 2),
                            ])
                    ]),
                HangReading.Thread(
                    attributed: false, roots: [HangReading.Node(binary: kernel, offset: 34224, samples: 42)]),
            ], binaries: binaries)
    }

    static func make(_ reading: HangReading) throws -> HangSummary {
        try #require(HangSummary.make(reading, appVersion: "0.1.0", since: since))
    }

    static func count(_ frames: [HangSummary.Frame]) -> Int {
        frames.reduce(0) { $0 + 1 + count($1.children) }
    }

    static func depth(_ frames: [HangSummary.Frame]) -> Int {
        frames.map { 1 + depth($0.children) }.max() ?? 0
    }

    @Test func capsAt512FramesKeepingTheRoots() throws {
        // Forty threads of a chain 200 deep: the roots and the levels nearest them stay.
        func chain(_ depth: Int) -> HangReading.Node {
            var node = HangReading.Node(binary: Self.kernel, offset: UInt64(depth), samples: 1)
            for level in (0..<depth).reversed() {
                node = HangReading.Node(binary: Self.appKit, offset: UInt64(level), samples: 1, children: [node])
            }
            return node
        }
        let threads = (0..<40).map { HangReading.Thread(attributed: $0 == 0, roots: [chain(200)]) }
        let summary = try Self.make(Self.reading(threads: threads))
        #expect(summary.threads.count == 32)
        #expect(Self.count(summary.threads.flatMap(\.frames)) == 512)
        #expect(summary.threads.allSatisfy { $0.frames.count == 1 })
        #expect(summary.threads.map { Self.depth($0.frames) } == Array(repeating: 16, count: 32))

        let deep = try Self.make(Self.reading(threads: [HangReading.Thread(attributed: true, roots: [chain(300)])]))
        #expect(Self.depth(deep.threads[0].frames) == 128)
        try ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, hang: summary).check()
    }

    @Test func keepsUUIDOffsetAndSamplesOnly() throws {
        let summary = try Self.make(Self.reading())
        let root = try #require(summary.threads.first?.frames.first)
        #expect(root.offset == 81920 && root.samples == 42)
        let binary = try #require(root.binary)
        #expect(summary.binaries[binary].uuid == Self.own.uuidString.lowercased())
        #expect(summary.milliseconds == 4200 && summary.process == .app && summary.version == "0.1.0")
        #expect(summary.threads.map(\.attributed) == [true, false])
        let text = String(
            decoding: try ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, hang: summary).encoded(),
            as: UTF8.self)
        for absent in ["address", "pid", "regionFormat", "signpost", "states", "/Users", "Acme", "janeappleseed"] {
            #expect(!text.contains(absent), "\(absent)")
        }
    }

    @Test func boundsTheLengthAndDropsAnOffsetPastTheBound() throws {
        var reading = Self.reading()
        reading.seconds = 1e300
        reading.threads = [
            HangReading.Thread(
                attributed: true,
                roots: [HangReading.Node(binary: Self.own, offset: UInt64(ReportLimits.offset) + 1, samples: 1)])
        ]
        let summary = try Self.make(reading)
        #expect(summary.milliseconds == ReportLimits.longestHang)
        #expect(summary.threads.first?.frames.first?.offset == nil)
        try ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, hang: summary).check()
    }

    @Test func mapsTheAppAndTheWorkerByBundle() throws {
        #expect(try Self.make(Self.reading(bundle: "com.osmates.OSMates")).process == .app)
        #expect(try Self.make(Self.reading(bundle: "com.osmates.OSMates.Worker")).process == .worker)
    }

    @Test func dropsOtherBundlesAndVersions() {
        for reading in [
            Self.reading(bundle: "com.osmates.OSMates.Daemon"), Self.reading(bundle: "com.example.Acme"),
            Self.reading(version: "0.0.9"),
        ] {
            #expect(HangSummary.make(reading, appVersion: "0.1.0", since: Self.since) == nil)
        }
    }

    @Test func dropsAHangThatBeganBeforeTheSwitch() {
        let before = Self.reading(start: Self.since.addingTimeInterval(-1))
        #expect(HangSummary.make(before, appVersion: "0.1.0", since: Self.since) == nil)
        #expect(HangSummary.make(Self.reading(start: Self.since), appVersion: "0.1.0", since: Self.since) != nil)
    }

    @Test func namesOnlyAppleAndOwnBinaries() throws {
        let summary = try Self.make(Self.reading())
        let names = Dictionary(summary.binaries.map { ($0.uuid ?? "", $0.name) }) { first, _ in first }
        #expect(names[Self.own.uuidString.lowercased()] == "OSMates")
        #expect(names[Self.appKit.uuidString.lowercased()] == "AppKit")
        #expect(names[Self.kernel.uuidString.lowercased()] == "libsystem_kernel.dylib")
        #expect(names[Self.other.uuidString.lowercased()] == .some(nil))
        let unloaded = HangReading.Binary(uuid: Self.appKit, name: "AppKit", path: nil)
        var reading = Self.reading()
        reading.binaries = [unloaded]
        #expect(try Self.make(reading).binaries.allSatisfy { $0.name == nil })
    }

    @Test func encodesTheContractFixture() throws {
        let summary = try Self.make(Self.reading())
        try ReportFixtures.hold(
            ReportEnvelope(
                id: try #require(UUID(uuidString: "6B1D4E2F-0A3C-4B5D-8E9F-102132435465")), app: ReportFixtures.app,
                mac: ReportFixtures.mac, hang: summary),
            to: "hang.json")
    }
}
