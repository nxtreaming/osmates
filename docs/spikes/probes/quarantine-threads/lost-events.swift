import CoreServices
import Foundation

let properties: [String: Any] = [
    kLSQuarantineAgentNameKey as String: "OSMates",
    kLSQuarantineAgentBundleIdentifierKey as String: "com.osmates.OSMates",
    kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
]
func read(_ url: URL) -> [String: Any]? {
    try? URL(filePath: url.path(percentEncoded: false)).resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
}
func complete(_ p: [String: Any]?) -> Bool {
    guard let p else { return false }
    return p[kLSQuarantineAgentNameKey as String] as? String == "OSMates"
        && p[kLSQuarantineAgentBundleIdentifierKey as String] as? String == "com.osmates.OSMates"
        && p[kLSQuarantineTypeKey as String] as? String == kLSQuarantineTypeOtherDownload as String
}
// lost-events write <folder> <threads> <per thread>: writes and reads back as quarantine-threads.swift does without a
// lock, keeps the files and names each that read back incomplete
// lost-events read <path>...: reads each again in this new process
let verb = CommandLine.arguments[1]
if verb == "read" {
    for path in CommandLine.arguments.dropFirst(2) {
        let p = read(URL(filePath: path))
        print("\(path): complete \(complete(p)) keys \(p.map { Array($0.keys).sorted() } ?? [])")
    }
    exit(0)
}
let root = URL(filePath: CommandLine.arguments[2])
let threads = Int(CommandLine.arguments[3])!
let perThread = Int(CommandLine.arguments[4])!
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
let lock = NSLock()
var incomplete: [String] = []
DispatchQueue.concurrentPerform(iterations: threads) { t in
    for i in 0..<perThread {
        var url = root.appending(path: "f-\(t)-\(i)")
        FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8))
        var values = URLResourceValues()
        values.quarantineProperties = properties
        try! url.setResourceValues(values)
        if !complete(read(url)) { lock.lock(); incomplete.append(url.path); lock.unlock() }
    }
}
print("writes \(threads * perThread), incomplete \(incomplete.count)")
for path in incomplete { print("INCOMPLETE \(path)") }
