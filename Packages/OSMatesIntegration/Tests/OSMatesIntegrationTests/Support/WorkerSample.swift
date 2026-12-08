import Foundation
import Testing

extension IntegrationEnvironment {
    // Where each of the worker's threads is over three seconds, a vCPU's among them, which no log line says.
    func keepASample(ofWorker pid: Int32, as label: String) {
        let file = workDirectory.appending(path: "\(label)-sample.txt")
        try? FileManager.default.removeItem(at: file)
        let ended = try? Self.finished(
            URL(filePath: "/usr/bin/sample"), ["\(pid)", "3", "-file", file.path], timeout: .seconds(60))
        let kept = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let said = ended.map { "sample \(pid): exit \($0.status)\n\($0.output)\n\($0.errors)" } ?? "sample did not run"
        Attachment.record(kept.isEmpty ? said : kept, named: "\(label)-sample.txt")
    }
}
