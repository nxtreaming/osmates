import Foundation

// macOS's .ips: a JSON header line and a JSON body, which diagnostics and crash summaries read alike (ADR-0100 point 5,
// ADR-0126 point 3).
public enum IPSReport {
    public static func parse(_ report: String) -> (header: [String: Any]?, body: [String: Any]?) {
        let parts = report.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let object = { (text: Substring) in
            try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        }
        return (parts.first.flatMap(object), parts.count > 1 ? object(parts[1]) : nil)
    }
}
