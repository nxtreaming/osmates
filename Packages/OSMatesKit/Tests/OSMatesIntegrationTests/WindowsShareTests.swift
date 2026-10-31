import CryptoKit
import Foundation
import OSMatesDomain
import Synchronization
import Testing

// WG-02, ADR-0043: viofs and WinFsp, which the answer file installed, are attestation-signed and load; virtiofs.exe
// runs as the service upstream sets up, restarted when it fails, after a stop and a start; shares come and go while the
// machine runs, under a drive the agent names, for the service and for the user's desktop alike; a 1 GiB file round
// trips, a rename stays inside its share, names are found ignoring case, and a read-only share answers Access denied.
// shares-reads: two readers and an agent copy of one file at once, every read hash-checked (FX-25, ADR-0062).
extension IntegrationTests.Windows {
    static let viofsReads: Comment =
        "FX-25: viofs locks a read's buffer outside the reader's context (virtio-win #1659)"

    func checksTheShares(_ name: String, in environment: IntegrationEnvironment) async throws {
        let drivers = try environment.guestOutput(name, "pnputil.exe", "/enum-drivers")
            .replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
        let viofs = drivers.first { block in
            block.split(separator: "\n").contains { $0.hasPrefix("Original Name:") && $0.hasSuffix("viofs.inf") }
        }
        #expect(
            viofs?.contains(/Signer Name: +Microsoft Windows Hardware Compatibility Publisher/) == true,
            "\(viofs ?? "viofs is not in the driver store")")
        let refusals = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "@(Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-CodeIntegrity/Operational';"
                + "Id=3033,3077,3089} -ErrorAction SilentlyContinue | "
                + "Where-Object { $_.Message -match 'viofs|winfsp' }).Count")
        #expect(refusals == "0")
        let service = try environment.guestOutput(name, "sc.exe", "qc", "VirtioFsSvc")
        #expect(service.contains("AUTO_START") && service.contains("VirtioFsDrv"), "\(service)")
        let failure = try environment.guestOutput(name, "sc.exe", "qfailure", "VirtioFsSvc")
        #expect(failure.contains(/RESET_PERIOD \(in seconds\) *: 86400/) && failure.contains("RESTART"), "\(failure)")
        #expect(try environment.guestOutput(name, "sc.exe", "query", "VirtioFsSvc").contains("RUNNING"))
        let settings = try environment.guestOutput(name, "reg.exe", "query", "HKLM\\Software\\VirtIO-FS")
        #expect(
            settings.contains(/CaseInsensitive +REG_DWORD +0x1/) && settings.contains(/FileSystemName +REG_SZ +NTFS/))

        let folders = environment.workDirectory.appending(
            path: "\(name)-shares-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let (work, docs) = (folders.appending(path: "work"), folders.appending(path: "docs"))
        for folder in [work, docs] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: folders) }
        let digest = try bigFile(at: work.appending(path: "big.bin"))
        try Data("read me".utf8).write(to: work.appending(path: "README.TXT"))
        try Data("kept".utf8).write(to: docs.appending(path: "kept.txt"))
        try FileManager.default.createDirectory(at: docs.appending(path: "empty"), withIntermediateDirectories: true)

        let root = try await addsAShare("work", folder: work, to: name, in: environment)
        #expect(
            try environment.guestOutput(name, options: ["--desktop"], "cmd.exe", "/c", "dir", "/b", "\(root)work")
                .contains("big.bin"), "the user's desktop sees the drive too")

        // In 1 MiB reads, as a copy reads, rather than Get-FileHash's 4 KiB: each read risks the viofs failure.
        let hash =
            "(Get-FileHash -Algorithm SHA256 -InputStream ([IO.FileStream]::new('\(root)work\\big.bin', "
            + "[IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 1MB))).Hash.ToLower()"
        #expect(try readsTheShare(name, ["powershell.exe", "-NoProfile", "-Command", hash], in: environment) == digest)
        let copy = "Copy-Item '\(root)work\\big.bin' '\(root)work\\copy.bin'"
        _ = try readsTheShare(name, ["powershell.exe", "-NoProfile", "-Command", copy], in: environment)
        _ = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command", "Rename-Item '\(root)work\\copy.bin' 'moved.bin'")
        let moved = try Data(contentsOf: work.appending(path: "moved.bin"))
        #expect(SHA256.hash(data: moved).map { String(format: "%02x", $0) }.joined() == digest)
        // SF-13: what a guest writes into a share carries no quarantine; the person shares that folder.
        Quarantine.expectNone(work.appending(path: "moved.bin"))
        #expect(
            try readsTheShare(name, ["cmd.exe", "/c", "type", "\(root)work\\readme.txt"], in: environment) == "read me")

        try environment.run(
            environment.cli, "vm", "set", name, "--share", "docs=\(docs.path(percentEncoded: false))", "--read-only")
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                try environment.guestOutput(name, "cmd.exe", "/c", "dir", "/b", "\(root)").contains("docs")
            })
        let refused = try environment.exec(name, ["cmd.exe", "/c", "echo x> \(root)docs\\new.txt"])
        #expect(refused.exitCode != 0)
        #expect(String(decoding: refused.standardError + refused.standardOutput, as: UTF8.self).contains("denied"))
        #expect(!FileManager.default.fileExists(atPath: docs.appending(path: "new.txt").path(percentEncoded: false)))
        // cmd's del reports a failure without an exit code.
        for command in ["del \(root)docs\\kept.txt", "rmdir \(root)docs\\empty"] {
            let delete = try environment.exec(name, ["cmd.exe", "/c", command])
            #expect(String(decoding: delete.standardError + delete.standardOutput, as: UTF8.self).contains("denied"))
        }
        for item in ["kept.txt", "empty"] {
            #expect(FileManager.default.fileExists(atPath: docs.appending(path: item).path(percentEncoded: false)))
        }

        try environment.run(environment.cli, "vm", "set", name, "--unshare", "docs")
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                try !environment.guestOutput(name, "cmd.exe", "/c", "dir", "/b", "\(root)").contains("docs")
            })
        try environment.run(environment.cli, "vm", "set", name, "--unshare", "work")
    }

    func checksTheShareReads(_ name: String, in environment: IntegrationEnvironment) async throws {
        let folder = environment.workDirectory.appending(
            path: "\(name)-reads-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let digest = try bigFile(at: folder.appending(path: "big.bin"))
        defer { _ = try? environment.run(environment.cli, "vm", "set", name, "--unshare", "reads") }
        // A share of this name that a stopped run left is replaced.
        let root = try await addsAShare("reads", folder: folder, to: name, in: environment)
        let file = "\(root)reads\\big.bin"
        let copy = environment.workDirectory.appending(path: "\(folder.lastPathComponent).bin")
        var inPage: [CommandFailure] = []
        for round in 1...3 {
            let started = ContinuousClock.now
            // Get-FileHash reads 4 KiB at a time; the agent reads the copy's failed reads again (ADR-0062).
            let outcomes = await Self.atOnce(3) { reader in
                let began = ContinuousClock.now
                let read = Result { () throws -> String in
                    if reader < 2 { return try sha256(of: file, in: name, environment) }
                    defer { try? FileManager.default.removeItem(at: copy) }
                    try environment.run(environment.cli, "vm", "copy", "\(name):\(file)", copy.path)
                    return try WindowsLibrary.sha256(of: copy)
                }
                return (read, ContinuousClock.now - began)
            }
            var results: [String] = []
            for (reader, (read, took)) in outcomes.enumerated() {
                let who = reader < 2 ? "reader \(reader + 1)" : "the copy"
                let seconds = String(format: "%.0f s", took.seconds)
                switch read {
                case .success(let sha256):
                    #expect(sha256 == digest, "round \(round): \(who) read other bytes")
                    results.append("\(who) \(sha256 == digest ? "had the hash" : "read other bytes") in \(seconds)")
                case .failure(let failure as CommandFailure)
                where reader < 2 && failure.output.contains("Error performing inpage operation"):
                    inPage.append(failure)
                    results.append("\(who) failed with the in-page error in \(seconds)")
                case .failure(let error):
                    Issue.record(error, "round \(round): \(who)")
                    results.append("\(who) failed in \(seconds)")
                }
            }
            let seconds = String(format: "%.0f s", (ContinuousClock.now - started).seconds)
            print("shares-reads round \(round), \(seconds): \(results.joined(separator: ", ")).")
        }
        withKnownIssue(Self.viofsReads, isIntermittent: true) {
            if let failure = inPage.first { throw failure }
        }
    }

    // viofs fails a read it hands over from its completion DPC (FX-25, ADR-0062): it is read again.
    func readsTheShare(_ name: String, _ arguments: [String], in environment: IntegrationEnvironment) throws -> String {
        var attempt = 1
        while true {
            do {
                return try environment.guestOutput(name, arguments)
            } catch let failure as CommandFailure
                where attempt < 3 && failure.output.contains("Error performing inpage operation")
            {
                withKnownIssue(Self.viofsReads) { throw failure }
                attempt += 1
            }
        }
    }

    // Returns the drive Windows shows the shares under.
    func addsAShare(_ share: String, folder: URL, to name: String, in environment: IntegrationEnvironment)
        async throws -> String
    {
        let added = ContinuousClock.now
        try environment.run(
            environment.cli, "vm", "set", name, "--share", "\(share)=\(folder.path(percentEncoded: false))")
        let root = try await sharesDrive(of: name, in: environment)
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                try environment.guestOutput(name, "cmd.exe", "/c", "dir", "/b", "\(root)").contains(share)
            }, "a share added while the machine runs")
        print("The share \(share) appeared in the guest \(ContinuousClock.now - added) after vm set.")
        return root
    }

    // The drive Windows shows the shares under, once the agent mounted them.
    func sharesDrive(of name: String, in environment: IntegrationEnvironment) async throws -> String {
        var named: String?
        _ = try await environment.eventually(timeout: .seconds(60)) {
            named = try environment.run(environment.cli, "vm", "info", name)
                .firstMatch(of: /under ([A-Z]:\\) in the guest/).map { String($0.1) }
            return named != nil
        }
        return try #require(named, "the agent names the shares' drive")
    }

    func bigFile(at url: URL) throws -> String {
        var big = Data(count: 1 << 30)
        big.withUnsafeMutableBytes { bytes in
            var generator = SystemRandomNumberGenerator()
            for index in stride(from: 0, to: bytes.count, by: 8) {
                bytes.storeBytes(of: generator.next(), toByteOffset: index, as: UInt64.self)
            }
        }
        try big.write(to: url)
        return SHA256.hash(data: big).map { String(format: "%02x", $0) }.joined()
    }

    // Blocking calls at once, on a thread of their own rather than Swift's pool, which they would hold for minutes.
    static func atOnce<Value: Sendable>(_ count: Int, _ body: @escaping @Sendable (Int) -> Value) async -> [Value] {
        await withCheckedContinuation { continuation in
            Thread {
                let values = Mutex([Value?](repeating: nil, count: count))
                DispatchQueue.concurrentPerform(iterations: count) { index in
                    let value = body(index)
                    values.withLock { $0[index] = value }
                }
                continuation.resume(returning: values.withLock { $0.compactMap(\.self) })
            }.start()
        }
    }
}
