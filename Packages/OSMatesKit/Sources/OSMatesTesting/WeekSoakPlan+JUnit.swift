import Foundation
import OSMatesDomain

extension WeekSoakPlan.Report {
    // The test matrix's writer (ADR-0185, ADR-0211).
    public var junit: JUnitReport {
        let days = (hours + 23) / 24
        var suites = (1...max(days, 1)).map { day in
            let range = ((day - 1) * 24 + 1)...min(day * 24, hours)
            let cases = range.map { index in
                guard let hour = rounds.first(where: { $0.index == index }) else {
                    return JUnitCase(
                        name: "hour \(index)", classname: "day \(day)", result: .skipped(message: "Not run."))
                }
                return JUnitCase(
                    name: "hour \(index)", classname: "day \(day)", time: hour.steps.values.reduce(0, +),
                    result: ReleaseSoakPlan.junitResult(of: hour.findings),
                    systemOut: hour.notes.isEmpty ? nil : hour.notes.joined(separator: "\n"))
            }
            return JUnitSuite(
                name: "day \(day)", timestamp: rounds.first { range.contains($0.index) }?.started, cases: cases)
        }
        let all = allFindings
        func judged(_ name: String, _ checks: Set<WeekSoakPlan.Check>) -> JUnitCase {
            JUnitCase(
                name: name, classname: "judgement",
                result: ReleaseSoakPlan.junitResult(of: all.filter { checks.contains($0.check) }))
        }
        var growthCase = judged("growth", [.growth])
        if growth == nil, ended != nil {
            growthCase.result = .skipped(
                message:
                    "Not judged: no worker lived through two windows of \(WeekSoakPlan.hoursText(WeekSoakPlan.window(hours: hours)))."
            )
        }
        suites.append(
            JUnitSuite(
                name: "judgement",
                cases: [
                    judged("budget", [.memory]), growthCase, judged("restarts", [.worker, .daemon, .restarted]),
                    judged("stalls", [.stall, .agent]),
                ]))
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
                    JUnitProperty("hours", String(hours)), JUnitProperty("result", (result ?? outcome).rawValue),
                    JUnitProperty("partial", String(partial ?? true)),
                ],
                cases: [whole]))
        return JUnitReport(name: "week soak \(run)", suites: suites, time: ended.map { $0.timeIntervalSince(started) })
    }
}
