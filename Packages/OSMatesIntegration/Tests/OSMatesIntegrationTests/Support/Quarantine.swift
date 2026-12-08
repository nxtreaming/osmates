import Foundation
import OSMatesTesting
import Testing

enum Quarantine {
    @discardableResult
    static func expectFromAGuest(_ root: URL, sourceLocation: SourceLocation = #_sourceLocation) -> Int {
        let base = root.path(percentEncoded: false)
        let below = ((try? FileManager.default.subpathsOfDirectory(atPath: base)) ?? []).map { base + "/" + $0 }
        var count = 0
        for path in [base] + below {
            let url = URL(filePath: path)
            count += 1
            if QuarantineReading.isLink(url) {
                #expect(
                    !QuarantineReading.attributeNames(of: url).contains("com.apple.quarantine"), "\(path) is a link",
                    sourceLocation: sourceLocation)
            } else {
                #expect(
                    QuarantineReading.isFromAGuest(url),
                    "\(path): \(String(describing: QuarantineReading.properties(of: url)))",
                    sourceLocation: sourceLocation)
            }
        }
        return count
    }

    static func expectNone(_ url: URL, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(
            !QuarantineReading.attributeNames(of: url).contains("com.apple.quarantine"),
            "\(url.path(percentEncoded: false))", sourceLocation: sourceLocation)
    }
}
