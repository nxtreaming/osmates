import CoreServices
import Foundation

// Writes the quarantine OSMates writes on fresh files from several threads, reads each back at once and again later.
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
func xattr(_ url: URL) -> String {
    let size = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0)
    guard size > 0 else { return "none" }
    var b = [UInt8](repeating: 0, count: size)
    _ = getxattr(url.path, "com.apple.quarantine", &b, size, 0, 0)
    return String(decoding: b, as: UTF8.self)
}
let threads = Int(CommandLine.arguments[2])!
let mode = CommandLine.arguments[4]
let gate = NSLock()
func guarded<T>(_ on: Bool, _ body: () throws -> T) rethrows -> T { if on { gate.lock() }; defer { if on { gate.unlock() } }; return try body() }
let perThread = Int(CommandLine.arguments[3])!
let root = URL(filePath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
let lock = NSLock()
var incomplete: [(URL, String, String)] = []
var writeErrors: [String] = []
DispatchQueue.concurrentPerform(iterations: threads) { t in
    for i in 0..<perThread {
        let url = root.appending(path: "f-\(t)-\(i)")
        FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8))
        var u = url
        var values = URLResourceValues()
        values.quarantineProperties = properties
        do { try guarded(mode != "none") { try u.setResourceValues(values) } } catch {
            lock.lock(); writeErrors.append("\(error)"); lock.unlock(); continue
        }
        let back = guarded(mode == "all") { read(url) }
        if !complete(back) {
            lock.lock(); incomplete.append((url, "\(back.map { Array($0.keys).sorted() } ?? [])", xattr(url))); lock.unlock()
        }
    }
}
print("writes \(threads * perThread), write errors \(writeErrors.count), incomplete at once \(incomplete.count)")
for e in writeErrors.prefix(3) { print("  write error: \(e)") }
for (_, keys, x) in incomplete.prefix(5) { print("  keys \(keys) xattr \(x)") }
for delay in [0.1, 0.5, 2.0, 5.0] {
    Thread.sleep(forTimeInterval: delay)
    let still = incomplete.filter { !complete(read($0.0)) }.count
    print("after +\(delay)s still incomplete \(still)")
}
try? FileManager.default.removeItem(at: root)
