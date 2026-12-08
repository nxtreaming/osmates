import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesTesting
import Testing

// ADR-0185: the matrix's and the soak's reports meet the JUnit schema of Jenkins' xUnit plugin, whose copy and source
// are in Fixtures/JUnit. Serialized: XMLDocument's schema validation crashes when two run at once.
@Suite(.serialized) struct JUnitReportTests {
    static let started = Date(timeIntervalSince1970: 1_800_000_000)

    // XMLDocument validates against the XML Schema the root names with xsi:noNamespaceSchemaLocation.
    static func validate(_ data: Data) throws {
        let schema = try #require(Bundle.module.url(forResource: "Fixtures/JUnit/junit-10", withExtension: "xsd"))
        let document = try XMLDocument(data: data)
        let root = try #require(document.rootElement())
        let namespace = try #require(
            XMLNode.namespace(withName: "xsi", stringValue: "http://www.w3.org/2001/XMLSchema-instance") as? XMLNode)
        root.addNamespace(namespace)
        let location = try #require(
            XMLNode.attribute(withName: "xsi:noNamespaceSchemaLocation", stringValue: schema.absoluteString)
                as? XMLNode)
        root.addAttribute(location)
        try document.validate()
    }

    static let report = JUnitReport(
        name: "test matrix",
        suites: [
            JUnitSuite(
                name: "ubuntu", timestamp: started, properties: [JUnitProperty("system", "linux")],
                cases: [
                    JUnitCase(name: "clone", classname: "ubuntu", time: 0.25),
                    JUnitCase(
                        name: "program", classname: "ubuntu", time: 12.5,
                        result: .failure(message: "The program exited 2.", type: "program"),
                        systemOut: "ok <1> & \u{1B}[31mred\u{1B}[0m ]]>\n", systemErr: "boom\n"),
                ]),
            JUnitSuite(
                name: "win11", timestamp: started,
                cases: [
                    JUnitCase(
                        name: "start", classname: "win11", time: 1234.5678,
                        result: .error(message: "line one\nline two", type: "start", detail: "line one\nline two")),
                    JUnitCase(name: "program", classname: "win11", result: .skipped(message: "Not run.")),
                ]),
        ], time: 1300)

    @Test func meetsTheSchema() throws {
        try Self.validate(Self.report.xml())
    }

    // The validation itself fails on what the schema refuses, so a pass means something.
    @Test func theSchemaRefusesAReportWithoutCounts() throws {
        let bare = Data(#"<?xml version="1.0"?><testsuites><testsuite name="a"/></testsuites>"#.utf8)
        #expect(throws: (any Error).self) { try Self.validate(bare) }
    }

    @Test func countsEachSuiteAndTheWhole() throws {
        let document = try XMLDocument(data: Self.report.xml())
        let root = try #require(document.rootElement())
        #expect(root.name == "testsuites")
        #expect(root.attribute(forName: "tests")?.stringValue == "4")
        #expect(root.attribute(forName: "failures")?.stringValue == "1")
        #expect(root.attribute(forName: "errors")?.stringValue == "1")
        #expect(root.attribute(forName: "time")?.stringValue == "1300.000")
        let suites = root.elements(forName: "testsuite")
        #expect(suites.map { $0.attribute(forName: "name")?.stringValue } == ["ubuntu", "win11"])
        #expect(suites[1].attribute(forName: "skipped")?.stringValue == "1")
        #expect(suites[1].attribute(forName: "time")?.stringValue == "1234.568")
        #expect(suites[0].attribute(forName: "timestamp")?.stringValue == "2027-01-15T08:00:00Z")
    }

    // Guest output keeps its text, escaped; a character XML 1.0 has no place for becomes U+FFFD, and an attribute is
    // one line.
    @Test func keepsOutputAsTextAndOnlyAsText() throws {
        let document = try XMLDocument(data: Self.report.xml())
        let program = try #require(
            document.rootElement()?.elements(forName: "testsuite").first?.elements(forName: "testcase").last)
        #expect(
            program.elements(forName: "system-out").first?.stringValue
                == "ok <1> & \u{FFFD}[31mred\u{FFFD}[0m ]]>\n")
        #expect(program.elements(forName: "system-err").first?.stringValue == "boom\n")
        #expect(program.elements(forName: "failure").first?.attribute(forName: "type")?.stringValue == "program")
        let error = try #require(
            document.rootElement()?.elements(forName: "testsuite").last?.elements(forName: "testcase").first?
                .elements(forName: "error").first)
        #expect(error.attribute(forName: "message")?.stringValue == "line one line two")
        #expect(error.stringValue == "line one\nline two")
    }

    @Test func writesSecondsAsTheSchemaReadsThem() {
        #expect(JUnitReport.seconds(0) == "0.000")
        #expect(JUnitReport.seconds(1.0005) == "1.000" || JUnitReport.seconds(1.0005) == "1.001")
        #expect(JUnitReport.seconds(61.25) == "61.250")
        #expect(JUnitReport.seconds(-3) == "0.000")
        #expect(JUnitReport.seconds(.nan) == "0.000")
    }

    // MARK: - The matrix's report

    static func machine(
        _ name: String, _ system: GuestOperatingSystem, _ outcome: MatrixOutcome, steps: [MatrixStepResult],
        exit: Int32? = nil
    ) -> MatrixMachineResult {
        MatrixMachineResult(
            machine: name, operatingSystem: system, outcome: outcome, job: JobID(), clone: "\(name)-run-0a1b2c3d",
            started: started, elapsed: .milliseconds(90_000),
            exit: exit.map { GuestProcessState(isRunning: false, exitCode: $0) }, steps: steps)
    }

    static let matrix = MatrixResult(
        outcome: .error, started: started, elapsed: .milliseconds(120_000), folder: "/Users/me/matrix",
        machines: [
            machine(
                "fedora", .linux, .passed,
                steps: RunStep.allCases.filter { $0 != .signIn }.map {
                    MatrixStepResult(step: $0, outcome: .passed, elapsed: .milliseconds(1500))
                }, exit: 0),
            machine(
                "macos-26", .macOS, .failed,
                steps: [
                    MatrixStepResult(step: .clone, outcome: .passed),
                    MatrixStepResult(step: .start, outcome: .passed),
                    MatrixStepResult(step: .program, outcome: .failed, problem: "The program exited 1."),
                    MatrixStepResult(step: .delete, outcome: .passed),
                ], exit: 1),
            machine(
                "win11", .windows, .error,
                steps: [
                    MatrixStepResult(step: .clone, outcome: .passed),
                    MatrixStepResult(step: .start, outcome: .error, problem: "win11-run-0a1b2c3d did not start."),
                    MatrixStepResult(step: .program, outcome: .skipped, problem: "Not run: the run stopped at start."),
                    MatrixStepResult(step: .delete, outcome: .passed),
                ]),
        ])

    @Test func theMatrixsReportMeetsTheSchema() throws {
        var out = KeptOutput()
        out.append(Data("all good\n".utf8))
        let run = MatrixRun(result: Self.matrix, kept: ["macos-26": [.standardOutput: out]])
        try Self.validate(run.junit.xml())
    }

    // A testsuite per machine, a testcase per step, and the program's output on the program's testcase.
    @Test func theMatrixsReportHasASuitePerMachineAndACasePerStep() throws {
        var out = KeptOutput()
        out.append(Data("1 test failed\n".utf8))
        let junit = MatrixRun(result: Self.matrix, kept: ["macos-26": [.standardOutput: out]]).junit
        #expect(junit.suites.map(\.name) == ["fedora", "macos-26", "win11"])
        #expect(
            junit.suites[0].cases.map(\.name) == [
                "clone", "start", "workspace", "copy in", "program", "copy out", "diff", "delete",
            ])
        #expect(junit.suites[1].cases.map(\.classname) == Array(repeating: "macos-26", count: 4))
        let program = junit.suites[1].cases[2]
        #expect(
            program.result
                == .failure(message: "The program exited 1.", type: "program", detail: "The program exited 1."))
        #expect(program.systemOut == "1 test failed\n")
        #expect(junit.suites[1].cases[0].systemOut == nil)
        #expect(junit.suites[2].errors == 1)
        #expect(junit.suites[2].skipped == 1)
        #expect(junit.suites[1].properties.contains(JUnitProperty("exitCode", "1")))
        #expect(junit.time == 120)
    }

    // The report holds a stream's last MiB, and says where the rest is.
    @Test func keepsTheEndOfALongStream() {
        var kept = KeptOutput()
        kept.append(Data(repeating: UInt8(ascii: "a"), count: KeptOutput.limit))
        kept.append(Data("end\n".utf8))
        #expect(kept.dropped == 4)
        #expect(kept.data.count == KeptOutput.limit)
        let text = kept.text(file: "fedora/stdout.txt")
        #expect(text.hasPrefix("[4 bytes before this are in fedora/stdout.txt]\n"))
        #expect(text.hasSuffix("aend\n"))
    }

    // MARK: - The soak's report

    @Test func theSoaksReportMeetsTheSchema() throws {
        try Self.validate(Self.soak.junit.xml())
    }

    // A testsuite per phase, a testcase per cycle with its findings, the cycles not reached skipped, and the run.
    @Test func theSoaksReportHasASuitePerPhaseAndACasePerCycle() {
        let junit = Self.soak.junit
        #expect(junit.suites.map(\.name) == ["restarts-1", "cold-boots-1", "run"])
        #expect(junit.suites[0].cases.map(\.name) == ["restarts-1 1", "restarts-1 2", "restarts-1 3"])
        #expect(junit.suites[0].failures == 1)
        #expect(junit.suites[0].skipped == 1)
        #expect(junit.suites[0].cases[1].systemOut == "a sign-in needed a second attempt")
        if case .failure(let message, let type, let detail) = junit.suites[0].cases[0].result {
            #expect(message == "2 checks failed, first clock: 3.1 s off the Mac")
            #expect(type == "clock")
            #expect(detail == "clock: 3.1 s off the Mac\nevents: Kernel-Power 41")
        } else {
            Issue.record("the first cycle passed: \(junit.suites[0].cases[0].result)")
        }
        #expect(junit.suites[1].skipped == 2)
        #expect(junit.suites[2].cases.map(\.result) == [.passed])
        #expect(junit.suites[2].properties.contains(JUnitProperty("partial", "true")))
    }

    static var soak: ReleaseSoakPlan.Report {
        var report = ReleaseSoakPlan.Report(
            run: "run-1", version: "0.9.0", commit: "abc123", clean: true, build: .release, app: "/Applications",
            folder: "/tmp/soak",
            host: ReleaseSoakPlan.Host(
                chip: "Apple M4 Pro", model: "Mac16,11", cores: 14, memory: 24 << 30, macOS: "27.0", name: "mac",
                user: "me"),
            machine: "it-soak-run-1", base: "it-windows-base",
            iso: WindowsBaseManifest.Media(name: "Win11.iso", sha256: "00"),
            selection: [
                ReleaseSoakPlan.Phase("restarts-1", .restarts, count: 3),
                ReleaseSoakPlan.Phase("cold-boots-1", .coldBoots, count: 2),
            ], started: started)
        var first = ReleaseSoakPlan.Cycle(phase: "restarts-1", index: 1, kind: .restarts, started: started)
        first.awake = 95
        first.findings = [
            ReleaseSoakPlan.Finding(.clock, "3.1 s off the Mac"), ReleaseSoakPlan.Finding(.events, "Kernel-Power 41"),
        ]
        var second = ReleaseSoakPlan.Cycle(
            phase: "restarts-1", index: 2, kind: .restarts, started: started.addingTimeInterval(100))
        second.awake = 80
        second.slept = 20
        second.notes = ["a sign-in needed a second attempt"]
        report.cycles = [first, second]
        report.notRun = 3
        report.conclude(at: started.addingTimeInterval(400))
        return report
    }
}
