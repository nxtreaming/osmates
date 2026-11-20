import Foundation
import OSMatesDomain

extension ReleaseSoakPlan.Report {
    // junit.xml beside report.json, through the test matrix's writer: a testsuite per phase and a testcase per cycle,
    // whose findings are its failure and its notes its output; a cycle the run did not reach is skipped, and the run's
    // own findings are the testcase of a last suite (ADR-0118, ADR-0185).
    public var junit: JUnitReport {
        var suites = selection.map { phase in
            let mine = cycles.filter { $0.phase == phase.id }
            var cases = mine.map { cycle in
                JUnitCase(
                    name: "\(phase.id) \(cycle.index)", classname: phase.id, time: cycle.awake + cycle.slept,
                    result: ReleaseSoakPlan.junitResult(of: cycle.findings),
                    systemOut: cycle.notes.isEmpty ? nil : cycle.notes.joined(separator: "\n"))
            }
            let reached = Set(mine.map(\.index))
            for index in 1...max(phase.count, 1) where !reached.contains(index) {
                cases.append(
                    JUnitCase(name: "\(phase.id) \(index)", classname: phase.id, result: .skipped(message: "Not run.")))
            }
            return JUnitSuite(name: phase.id, timestamp: mine.first?.started, cases: cases)
        }
        var whole = JUnitCase(name: "run", classname: "run", result: ReleaseSoakPlan.junitResult(of: findings))
        if let interrupted, findings.isEmpty {
            whole.result = .error(message: JUnitReport.line(interrupted), type: "interrupted", detail: interrupted)
        }
        suites.append(
            JUnitSuite(
                name: "run", timestamp: started,
                properties: [
                    JUnitProperty("version", version), JUnitProperty("commit", commit),
                    JUnitProperty("build", build.rawValue), JUnitProperty("clean", String(clean)),
                    JUnitProperty("result", (result ?? outcome).rawValue), JUnitProperty("partial", String(partial)),
                ],
                cases: [whole]))
        return JUnitReport(
            name: "release soak \(run)", suites: suites, time: ended.map { $0.timeIntervalSince(started) })
    }
}

extension ReleaseSoakPlan {
    static func junitResult(of findings: [Finding]) -> JUnitCase.Result {
        guard let first = findings.first else { return .passed }
        let message = findings.count == 1 ? first.description : "\(findings.count) checks failed, first \(first)"
        return .failure(
            message: message, type: first.check.rawValue,
            detail: findings.map(\.description).joined(separator: "\n"))
    }
}
