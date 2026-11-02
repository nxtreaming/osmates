import Foundation

// What a desktop's set-up wrote on the guest's console, where anything in the guest may write: only whole lines that
// begin `OSMATES-DESKTOP `, and the last of each kind (ADR-0136).
public struct DesktopSetUpReport: Hashable, Sendable {
    // 0 to 100.
    public var progress: Int?
    public var installed: Bool
    // The guest's words, printable ASCII and at most `failureLimit` characters.
    public var failure: String?

    public init(progress: Int? = nil, installed: Bool = false, failure: String? = nil) {
        self.progress = progress
        self.installed = installed
        self.failure = failure
    }

    public static let failureLimit = 200

    public static func read(_ tail: String) -> DesktopSetUpReport {
        var report = DesktopSetUpReport()
        for line in tail.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix(LinuxDesktop.consolePrefix) else { continue }
            let rest = line.dropFirst(LinuxDesktop.consolePrefix.count)
            if rest == "installed" {
                report.installed = true
            } else if let digits = rest.wholeSuffix(after: "progress "), (1...3).contains(digits.count),
                digits.allSatisfy({ ("0"..."9").contains($0) }), let value = Int(digits)
            {
                report.progress = min(value, 100)
            } else if rest == "failed" {
                report.failure = ""
            } else if let words = rest.wholeSuffix(after: "failed "),
                words.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) })
            {
                report.failure = String(words.prefix(failureLimit))
            }
        }
        return report
    }
}

extension Substring {
    fileprivate func wholeSuffix(after prefix: String) -> Substring? {
        hasPrefix(prefix) ? dropFirst(prefix.count) : nil
    }
}
