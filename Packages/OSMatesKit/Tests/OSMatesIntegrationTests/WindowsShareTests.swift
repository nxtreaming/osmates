import CryptoKit
import Foundation
import OSMatesDomain
import Testing

// WG-02, ADR-0043: viofs and WinFsp, which the answer file installed, are attestation-signed and load; virtiofs.exe
// runs as the service upstream sets up, restarted when it fails, after a stop and a start; shares come and go while the
// machine runs, under a drive the agent names, for the service and for the user's desktop alike; a 1 GiB file round
// trips, a rename stays inside its share, names are found ignoring case, and a read-only share answers Access denied.
extension IntegrationTests.Windows {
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
        var big = Data(count: 1 << 30)
        big.withUnsafeMutableBytes { bytes in
            var generator = SystemRandomNumberGenerator()
            for index in stride(from: 0, to: bytes.count, by: 8) {
                bytes.storeBytes(of: generator.next(), toByteOffset: index, as: UInt64.self)
            }
        }
        try big.write(to: work.appending(path: "big.bin"))
        let digest = SHA256.hash(data: big).map { String(format: "%02x", $0) }.joined()
        big = Data()
        try Data("read me".utf8).write(to: work.appending(path: "README.TXT"))
        try Data("kept".utf8).write(to: docs.appending(path: "kept.txt"))
        try FileManager.default.createDirectory(at: docs.appending(path: "empty"), withIntermediateDirectories: true)

        let added = ContinuousClock.now
        try environment.run(environment.cli, "vm", "set", name, "--share", "work=\(work.path(percentEncoded: false))")
        var named: String?
        _ = try await environment.eventually(timeout: .seconds(60)) {
            named = try environment.run(environment.cli, "vm", "info", name)
                .firstMatch(of: /under ([A-Z]:\\) in the guest/).map { String($0.1) }
            return named != nil
        }
        let root = try #require(named, "the agent names the shares' drive")
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                try environment.guestOutput(name, "cmd.exe", "/c", "dir", "/b", "\(root)").contains("work")
            }, "a share added while the machine runs")
        print("The share appeared in the guest \(ContinuousClock.now - added) after vm set.")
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

    // viofs fails a read that reaches it before its queue lets the last request go (ADR-0043): it is tried again.
    func readsTheShare(_ name: String, _ arguments: [String], in environment: IntegrationEnvironment) throws -> String {
        var attempt = 1
        while true {
            do {
                return try environment.guestOutput(name, arguments)
            } catch let failure as CommandFailure
                where attempt < 3 && failure.output.contains("Error performing inpage operation")
            {
                withKnownIssue("viofs failed a read that waited behind another request") { throw failure }
                attempt += 1
            }
        }
    }
}
