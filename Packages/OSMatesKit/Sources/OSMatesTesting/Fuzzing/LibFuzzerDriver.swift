import Darwin
import Foundation
import Synchronization

// LLVMFuzzerRunDriver is libFuzzer's entry for a process with its own main (llvm.org/docs/LibFuzzer.html); `make fuzz`
// links libFuzzer into its build, and every other build leaves it out (ADR-0103).
enum LibFuzzerDriver {
    typealias Callback = @convention(c) (UnsafePointer<UInt8>?, Int) -> Int32
    typealias Driver =
        @convention(c) (
            UnsafeMutablePointer<Int32>, UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>,
            Callback
        ) -> Int32

    private static let session = Mutex<FuzzSession?>(nil)
    static let mallocLimitMB = 512

    static func run(_ session: FuzzSession) -> Never {
        let campaign = session.campaign
        let target = session.target
        // RTLD_DEFAULT, a macro Swift does not import (dlfcn.h).
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "LLVMFuzzerRunDriver") else {
            fatalError("\(target.name): libFuzzer is not linked into this build; make fuzz links it")
        }
        let driver = unsafeBitCast(symbol, to: Driver.self)
        let corpus = campaign.work + "/corpus"
        try? FileManager.default.createDirectory(atPath: corpus, withIntermediateDirectories: true)
        // libFuzzer's alarm handler acts only on the thread that started it, and SIGALRM, sent to the process, reaches
        // another one here; the session's watchdog stops a slow input instead.
        var arguments = [
            target.name, "-max_total_time=\(campaign.seconds ?? 60)", "-timeout=0", "-malloc_limit_mb=\(mallocLimitMB)",
            "-max_len=\(target.maximumSize)",
            "-seed=\(campaign.seed % UInt64(UInt32.max) + 1)", "-artifact_prefix=\(campaign.work)/",
            "-print_final_stats=1",
        ]
        if let dictionary = dictionary(of: target, in: campaign.work) {
            arguments.append("-dict=\(dictionary)")
        }
        // New inputs go to the first folder; the committed corpus is only read.
        arguments += [corpus, campaign.corpus]
        FuzzRunner.say("osmates-fuzz: \(target.name) seed \(campaign.seed), libFuzzer")
        Self.session.withLock { $0 = session }
        var count = Int32(arguments.count)
        var pointers = arguments.map { strdup($0) } + [nil]
        let status = pointers.withUnsafeMutableBufferPointer { buffer in
            var argv = buffer.baseAddress
            return driver(&count, &argv) { data, size in
                guard let session = LibFuzzerDriver.session.withLock({ $0 }) else { return 0 }
                session.one(UnsafeRawBufferPointer(start: data, count: size))
                return 0
            }
        }
        exit(status)
    }

    // The target's tokens and words in libFuzzer's dictionary format, words as 8 bytes and as 4 when they fit.
    private static func dictionary(of target: FuzzTarget, in folder: String) -> String? {
        var entries = target.tokens.filter { !$0.isEmpty }
        for word in target.words {
            entries.append(withUnsafeBytes(of: word.littleEndian, Array.init))
            if word <= UInt64(UInt32.max) {
                entries.append(withUnsafeBytes(of: UInt32(word).littleEndian, Array.init))
            }
        }
        guard !entries.isEmpty else { return nil }
        let text = entries.map { entry in
            "\"" + entry.map { String(format: "\\x%02X", $0) }.joined() + "\""
        }.joined(separator: "\n")
        let path = folder + "/dictionary"
        guard FileManager.default.createFile(atPath: path, contents: Data((text + "\n").utf8)) else { return nil }
        return path
    }
}
