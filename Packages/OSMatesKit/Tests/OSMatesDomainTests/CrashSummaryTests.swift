import Foundation
import Testing

@testable import OSMatesDomain

// A crash report as an allow-list: planted.ips is the worker's report with a home path, user and full name, the Mac's
// name, a machine's name, a guest's host name, a public address and a path under the home in every field a summary
// leaves out (ADR-0126 point 4).
@Suite struct CrashSummaryTests {
    static let plantedTerms = [
        "/Users/janeappleseed", "janeappleseed", "Jane Appleseed", "Jane Appleseed's MacBook Pro", "Acme Build Box",
        "acme-build-box", "203.0.113.77", "/Users/janeappleseed/Projects/acme/secrets.txt", "Acme", "acme", "Jane",
    ]
    static let identifiers = [
        "8D2E6F0A-1B3C-4D5E-8F90-A1B2C3D4E5F6", "11111111-2222-4333-8444-555555555555",
        "66666666-7777-4888-9999-AAAAAAAAAAAA", "c284a291-b68b-3d0d-a1a0-3f866f87efdc",
    ]
    static let leftOut = [
        "asi", "procPath", "parentProc", "byProc", "userID", "crashReporterKey", "bootSessionUUID", "sleepWakeUUID",
        "sharedCache", "threadState", "instructionByteStream", "vmregioninfo", "vmSummary", "queue", "indicator",
        "codes", "base", "path", "symbolLocation", "rawCodes", "name\":\"Acme",
    ]

    static func summary(_ ips: String, appVersion: String = "0.1.0") throws -> (CrashSummary, ReportMac, Date) {
        guard case .summary(let summary, let mac, let date) = CrashSummary.make(ips: ips, appVersion: appVersion)
        else {
            Issue.record("no summary")
            throw CancellationError()
        }
        return (summary, mac, date)
    }

    static func planted() throws -> CrashSummary {
        try summary(ReportFixtures.text("planted.ips")).0
    }

    static func process(_ ips: String) -> ReportProcess? {
        guard case .summary(let summary, _, _) = CrashSummary.make(ips: ips, appVersion: "0.1.0") else { return nil }
        return summary.process
    }

    @Test func keepsOnlyTheAllowedFields() throws {
        let (summary, mac, _) = try Self.summary(ReportFixtures.text("planted.ips"))
        let text = String(
            decoding: try ReportEnvelope(app: ReportFixtures.app, mac: mac, crash: summary).encoded(), as: UTF8.self)
        for planted in Self.plantedTerms + Self.identifiers + Self.leftOut {
            #expect(!text.localizedCaseInsensitiveContains(planted), "\(planted)")
        }
        #expect(summary.incident == "5EED0000-1234-4567-89AB-CDEF01234567")
        #expect(summary.process == .worker && summary.version == "0.1.0" && summary.day == "2026-10-27")
        #expect(mac == ReportMac(model: "Mac16,11", macOS: "27.0.1", macOSBuild: "26A434"))
        #expect(summary.termination == CrashSummary.Termination(namespace: "SIGNAL", code: 11))
        #expect(summary.frames.map(\.offset) == [10996, 4096, 81920, 0xe9f0, 4_050_352, 112_032, 7392])
        #expect(summary.backtrace.count == 3)
    }

    @Test func keepsTheFirstCodeOnly() throws {
        let breakpoint = try ReportFixtures.worker { _, body in
            body["exception"] =
                [
                    "type": "EXC_BREAKPOINT", "signal": "SIGTRAP", "codes": "0x0000000000000001, 0x00000001c1696a5c",
                    "rawCodes": [1, 7_540_064_604],
                ] as [String: Any]
        }
        let first = try Self.summary(breakpoint).0.exception
        #expect(first == CrashSummary.Exception(type: "EXC_BREAKPOINT", signal: "SIGTRAP", code: 1, subtype: nil))
        let planted = try Self.planted().exception
        #expect(
            planted
                == CrashSummary.Exception(
                    type: "EXC_BAD_ACCESS", signal: "SIGSEGV", code: 1, subtype: "KERN_INVALID_ADDRESS"))
        let address = try ReportFixtures.worker { _, body in
            body["exception"] = ["type": "EXC_GUARD", "rawCodes": [18_098_972_191_216]] as [String: Any]
        }
        #expect(try Self.summary(address).0.exception.code == nil)
    }

    @Test func nullsTextWithAnAddress() throws {
        let summary = try Self.planted()
        let own = try #require(summary.images.firstIndex { $0.name == "OSMatesWorker" })
        let symbols = summary.frames.filter { $0.image == own }.map(\.symbol)
        #expect(symbols == ["OSMatesWorker.VirtualMachineRunner.start()", nil])
        #expect(ReportText.safe("KERN_PROTECTION_FAILURE at 0x1c1696a5c") == nil)
        #expect(ReportText.safe("objc_msgSend + 0x10") == "objc_msgSend + 0x10")
    }

    @Test func namesOnlyAppleAndOwnImages() throws {
        let summary = try Self.planted()
        let byUUID = Dictionary(summary.images.map { ($0.uuid ?? "", $0.name) }) { first, _ in first }
        #expect(byUUID["0a1b2c3d-4e5f-4607-8819-2a3b4c5d6e7f"] == "OSMatesWorker")
        #expect(byUUID["9f8e7d6c-5b4a-4392-8170-6f5e4d3c2b1a"] == .some(nil))
        #expect(byUUID["00000000-0000-0000-0000-000000000000"] == nil)
        #expect(byUUID["f63bf418-8f75-34a4-aaf1-8caf2b9b6a05"] == "libsystem_kernel.dylib")
        #expect(byUUID["4a6a588d-1afd-30f5-a64d-6304eb79be0b"] == "com.apple.Virtualization.VirtualMachine")
        let home = try #require(summary.images.firstIndex { $0.uuid == "9f8e7d6c-5b4a-4392-8170-6f5e4d3c2b1a" })
        #expect(summary.frames.filter { $0.image == home }.allSatisfy { $0.symbol == nil })
        #expect(summary.backtrace.filter { $0.image == home }.allSatisfy { $0.symbol == nil })
        #expect(ReportImage(uuid: nil, name: nil, path: nil) == ReportImage(uuid: nil, name: nil))
        #expect(ReportImage(uuid: "x", name: "Sparkle", path: "/Users/jane/Sparkle").name == "Sparkle")
        let core = "/Users/jane/OSMates.app/Contents/Frameworks/OSMatesCore.framework/Versions/A/OSMatesCore"
        #expect(ReportImage(uuid: "x", name: "OSMatesCore", path: core).keepsSymbols)
        #expect(ReportImage(uuid: nil, name: "Acme", path: "/System/Volumes/Data/Users/jane/Acme.dylib").name == nil)
        #expect(
            ReportImage(uuid: nil, name: "WebKit", path: "/System/Volumes/Preboot/Cryptexes/OS/System/Library/WebKit")
                .name == "WebKit")
    }

    // usedImages' absolute pseudo-image: source A, base 0 and the zero UUID, whose offsets are addresses.
    @Test func dropsFramesOfTheAbsoluteImage() throws {
        let summary = try Self.planted()
        #expect(!summary.frames.contains { $0.offset == 12345 })
        let unmarked = try ReportFixtures.changed(ReportFixtures.text("planted.ips")) { _, body in
            var images = body["usedImages"] as? [[String: Any]] ?? []
            images[5]["source"] = nil
            body["usedImages"] = images
        }
        let kept = try Self.summary(unmarked).0
        #expect(
            !kept.frames.contains { $0.offset == 12345 }
                && !kept.images.contains { $0.uuid?.hasPrefix("00000000") == true })
    }

    @Test func readsASecurityResponseBuild() throws {
        let ips = try ReportFixtures.worker { _, body in
            body["osVersion"] = ["build": "22F770820d", "releaseType": "User", "train": "macOS 13.4.1 (c)"]
        }
        let (_, mac, _) = try Self.summary(ips)
        #expect(mac.macOS == "13.4.1" && mac.macOSBuild == "22F770820d")
    }

    @Test(arguments: [
        ("OSMates", "com.osmates.OSMates", "", ReportProcess.app),
        ("osmatesd", "com.osmates.OSMates.Daemon", "com.osmates.OSMates.Daemon", .daemon),
        ("osmates", "com.osmates.OSMates.CLI", "", .cli),
        ("OSMatesWorker", "com.osmates.OSMates.Worker", "com.osmates.OSMates.Worker", .worker),
        (
            "com.apple.Virtualization.VirtualMachine", "com.apple.Virtualization.VirtualMachine",
            "com.osmates.OSMates.Worker", .virtualization
        ),
    ])
    func mapsEachProcess(name: String, bundle: String, coalition: String, process: ReportProcess) throws {
        let ips = try ReportFixtures.worker { header, body in
            body["procName"] = name
            body["coalitionName"] = coalition
            body["bundleInfo"] = [
                "CFBundleIdentifier": bundle, "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "308.1.7",
            ]
            header["name"] = name
        }
        #expect(Self.process(ips) == process)
    }

    @Test func leavesOtherProcesses() throws {
        let logd = try ReportFixtures.worker { _, body in
            body["procName"] = "logd"
            body["coalitionName"] = "com.apple.logd"
            body["bundleInfo"] = ["CFBundleIdentifier": "com.apple.logd"]
        }
        let elsewhere = try ReportFixtures.worker { _, body in
            body["procName"] = "com.apple.Virtualization.VirtualMachine"
            body["coalitionName"] = "com.example.OtherApp"
            body["bundleInfo"] = ["CFBundleIdentifier": "com.apple.Virtualization.VirtualMachine"]
        }
        for ips in [logd, elsewhere, try DiagnosticsFixtures.text("user/TextEdit-2026-10-27-120000.ips")] {
            guard case .notOurs = CrashSummary.make(ips: ips, appVersion: "0.1.0") else {
                Issue.record("another process was taken")
                continue
            }
        }
    }

    @Test func refusesAnotherVersion() throws {
        let ips = try ReportFixtures.text("planted.ips")
        guard case .otherVersion = CrashSummary.make(ips: ips, appVersion: "0.2.0") else {
            Issue.record("another version was taken")
            return
        }
        let virtualization = try DiagnosticsFixtures.text(
            "user/com.apple.Virtualization.VirtualMachine-2026-10-28-034812.ips")
        #expect(try Self.summary(virtualization, appVersion: "0.2.0").0.version == "308.1.7")
    }

    @Test func dropsTextOutsideTheCharset() throws {
        #expect(ReportText.safe("std::__1::thread::join()") == "std::__1::thread::join()")
        #expect(ReportText.safe("-[NSApplication run]") == "-[NSApplication run]")
        #expect(ReportText.safe("Jane's Mac") == nil)
        #expect(ReportText.safe("/Users/jane") == nil)
        #expect(ReportText.safe("~/Desktop") == nil)
        #expect(ReportText.safe("jane@example.com") == nil)
        #expect(ReportText.safe("tab\there") == nil)
        #expect(ReportText.safe("é") == nil)
        #expect(ReportText.safe(String(repeating: "a", count: 161)) == nil)
        #expect(ReportText.safe(String(repeating: "a", count: 160)) != nil)
        let ips = try ReportFixtures.worker { _, body in
            body["exception"] = ["type": "EXC_CRASH", "signal": "SIGABRT", "subtype": "Jane's MacBook Pro"]
        }
        #expect(try Self.summary(ips).0.exception.subtype == nil)
    }

    @Test func capsFramesAt64() throws {
        let ips = try ReportFixtures.worker { _, body in
            var threads = body["threads"] as? [[String: Any]] ?? []
            threads[1]["frames"] = (0..<100).map {
                ["imageIndex": 1, "imageOffset": $0, "symbol": "f\($0)"] as [String: Any]
            }
            body["threads"] = threads
            body["lastExceptionBacktrace"] = (0..<100).map { ["imageIndex": 4, "imageOffset": $0] }
        }
        let summary = try Self.summary(ips).0
        #expect(summary.frames.count == 64 && summary.backtrace.count == 64)
        #expect(summary.frames.last?.offset == 63)
        #expect(summary.images.count == 2)
    }

    @Test func bucketsTheRunTime() throws {
        let cases: [(String, RunTime?)] = [
            ("2026-10-27 22:15:00.1224 +0700", .under10s), ("2026-10-27 22:14:30.0000 +0700", .under1m),
            ("2026-10-27 22:10:00.0000 +0700", .under10m), ("2026-10-27 21:30:00.0000 +0700", .under1h),
            ("2026-10-27 01:00:00.0000 +0700", .under1d), ("2026-10-20 01:00:00.0000 +0700", .longer),
            ("2026-10-28 03:48:01.9645 +0700", nil),
        ]
        for (launch, bucket) in cases {
            let ips = try ReportFixtures.worker { _, body in body["procLaunch"] = launch }
            #expect(try Self.summary(ips).0.runTime == bucket, "\(launch)")
        }
    }

    @Test func readsTheVirtualizationReportOfMacOS27() throws {
        let ips = try DiagnosticsFixtures.text("user/com.apple.Virtualization.VirtualMachine-2026-10-28-034812.ips")
        let (summary, mac, _) = try Self.summary(ips)
        #expect(summary.process == .virtualization && summary.incident == "5C378562-E006-4209-9444-82EB48026003")
        #expect(
            summary.exception == CrashSummary.Exception(type: "EXC_CRASH", signal: "SIGKILL", code: 0, subtype: nil))
        #expect(summary.termination == CrashSummary.Termination(namespace: "GUARD", code: 20))
        #expect(summary.runTime == .under1m && summary.day == "2026-10-27" && mac.model == "Mac16,11")
        #expect(
            summary.frames.map(\.symbol) == ["__sigsuspend_nocancel", "_dispatch_sigsuspend", "_dispatch_sig_thread"])
        try ReportEnvelope(app: ReportFixtures.app, mac: mac, crash: summary).check()
    }

    @Test func encodesTheContractFixture() throws {
        let (summary, mac, _) = try Self.summary(ReportFixtures.text("planted.ips"))
        try ReportFixtures.hold(
            ReportEnvelope(
                id: try #require(UUID(uuidString: "3F2A9C1E-7B4D-4E8F-A1B2-C3D4E5F60718")), app: ReportFixtures.app,
                mac: mac, crash: summary),
            to: "crash.json")
    }

    @Test func leavesAReportThatDoesNotParse() {
        for text in ["", "{}", "{\"bug_type\":\"309\"}", "{\"bug_type\":\"309\"}\n{", "{\"bug_type\":\"210\"}\n{}"] {
            switch CrashSummary.make(ips: text, appVersion: "0.1.0") {
            case .summary: Issue.record("\(text) made a summary")
            default: break
            }
        }
    }
}
