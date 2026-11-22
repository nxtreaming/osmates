import CryptoKit
import Foundation
import OSMatesDomain
import Synchronization
import Testing

// ADR-0043: viofs and WinFsp, which the answer file installed, are attestation-signed and load; virtiofs.exe
// runs as the service upstream sets up, restarted when it fails, after a stop and a start; shares come and go while the
// machine runs, under a drive the agent names, for the service and for the user's desktop alike; a 1 GiB file round
// trips, a rename stays inside its share, names are found ignoring case, Run as administrator refuses a program in a
// share and takes its copy on the machine's disk, 1,000 small files read as on the machine's disk, and a read-only
// share answers Access denied.
// shares-reads: two readers and an agent copy of one file at once, every read hash-checked (ADR-0062).
extension IntegrationTests.Windows {
    static let viofsReads: Comment =
        "Shared file reads: viofs locks a read's buffer outside the reader's context (virtio-win #1659)"

    func checksTheShares(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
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
        // What a guest writes into a share carries no quarantine; the person shares that folder.
        Quarantine.expectNone(work.appending(path: "moved.bin"))
        #expect(
            try readsTheShare(name, ["cmd.exe", "/c", "type", "\(root)work\\readme.txt"], in: environment) == "read me")
        try await refusesToElevateAProgramInTheShare(run, root: root, folder: work)
        try readsSmallFiles(name, root: root, folder: work, in: environment)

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

    // Windows refuses Run as administrator on a program in a share before any consent prompt, with
    // ERROR_UNRECOGNIZED_VOLUME, although the volume says NTFS. The same program copied to the machine's disk is
    // elevated (ADR-0043 point 2, as amended). Each run prints the volume's information and whether the elevated copy
    // wrote the share's file.
    func refusesToElevateAProgramInTheShare(_ run: WindowsRun, root: String, folder: URL) async throws {
        let (environment, name) = (run.environment, run.name)
        guard let probes = IntegrationEnvironment.archProbes else {
            return run.note("Run as administrator from a share needs OSMATES_ARCH_PROBES")
        }
        try FileManager.default.copyItem(
            at: probes.appending(path: "arch-probe-admin.exe"), to: folder.appending(path: "admin.exe"))
        let shared = "\(root)work\\admin.exe"
        let written = folder.appending(path: "elevated.txt")
        // The probe also writes its line on the system's drive, naming there a share's file it could not open.
        let onDisk = "C:\\Users\\Public\\osmates-elevated.txt"
        let files = ["\(root)work\\elevated.txt", onDisk]
        let copyFolder = "C:\\Users\\Public\\osmates-share-admin"
        let removeOnDisk = {
            _ = try? environment.guestOutput(name, "cmd.exe", "/c", "del", "/f", "/q", onDisk)
            _ = try? environment.guestOutput(name, "cmd.exe", "/c", "rmdir", "/s", "/q", copyFolder)
        }
        removeOnDisk()
        defer { removeOnDisk() }
        // Defender's cloud protection can take the unsigned probe for unwanted software (os error 225).
        let excluded = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "try { Add-MpPreference -ExclusionPath '\(root)work','\(copyFolder)' -ErrorAction Stop; 'excluded' } "
                + "catch { \"Defender: $_\" }")
        print("The share's program for Run as administrator: \(excluded)")
        defer {
            _ = try? environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "Remove-MpPreference -ExclusionPath '\(root)work','\(copyFolder)' -ErrorAction SilentlyContinue")
        }
        let volume = try? environment.guestOutput(name, "fsutil.exe", "fsinfo", "volumeinfo", String(root.prefix(2)))
        print("The share's volume: \(volume ?? "fsutil did not answer")")

        let fromShare = try environment.lastEvent(of: name)
        let refused = try environment.detach(
            name, ["powershell.exe", "-NoProfile", "-Command", Self.elevation(of: shared, writing: files)],
            options: ["--desktop"])
        defer { _ = try? environment.run(environment.cli, "job", "cancel", refused) }
        let report = await elevationReport(refused, onDisk: onDisk, of: name, in: environment)
        print("Run as administrator from the share: \(report)")
        let prompt = try environment.event("a system prompt shows: elevation", of: name, after: fromShare)
        if prompt != nil {
            keepsTheElevation(of: name, in: environment)
            _ = try? environment.run(environment.cli, "vm", "key", name, "escape")
        }
        #expect(prompt == nil, "Run as administrator on the share's program raised a consent prompt: \(report)")
        #expect(report.contains(Self.unrecognizedVolume), "\(report)")
        #expect(!FileManager.default.fileExists(atPath: written.path(percentEncoded: false)), "\(report)")

        let copied = "\(copyFolder)\\admin.exe"
        _ = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "New-Item -ItemType Directory -Force '\(copyFolder)' | Out-Null; Copy-Item '\(shared)' '\(copied)'")
        let fromDisk = try environment.lastEvent(of: name)
        let elevated = try environment.detach(
            name, ["powershell.exe", "-NoProfile", "-Command", Self.elevation(of: copied, writing: files)],
            options: ["--desktop"])
        defer { _ = try? environment.run(environment.cli, "job", "cancel", elevated) }
        let consent = try await answerConsent(shownAfter: fromDisk, with: "alt+y", in: name, environment)
        #expect(consent != nil, "Run as administrator on the copy raised no consent prompt")
        if consent == nil {
            keepsTheElevation(of: name, in: environment)
        }
        let ran = try await environment.eventually(timeout: .seconds(60)) {
            (try? environment.guestOutput(name, "cmd.exe", "/c", "type", onDisk))?.contains("elevated=") == true
        }
        let copyReport = await elevationReport(elevated, onDisk: onDisk, of: name, in: environment)
        let sharedFile = FileManager.default.fileExists(atPath: written.path(percentEncoded: false))
        print("Run as administrator from the machine's disk: \(copyReport); the share's file written: \(sharedFile)")
        guard ran else {
            Issue.record("the program copied to the machine's disk did not run as administrator: \(copyReport)")
            return
        }
        let line = try environment.guestOutput(name, "cmd.exe", "/c", "type", onDisk)
        #expect(line.hasPrefix("arm64 ") && line.contains("elevated=1"), "\(line)")
    }

    // What the script prints when Start-Process fails with ERROR_UNRECOGNIZED_VOLUME, whose words it reads in the
    // guest's own language.
    static let unrecognizedVolume = "Start-Process refused it with Windows error 1005"

    // -Wait alone hides how the program ended.
    static func elevation(of program: String, writing files: [String]) -> String {
        let arguments = files.map { "'\($0)'" }.joined(separator: ",")
        return "$unrecognized = ((New-Object ComponentModel.Win32Exception 1005).Message -split \"`r?`n\")[0]; "
            + "try { $p = Start-Process '\(program)' -ArgumentList \(arguments) -Verb RunAs -Wait -PassThru "
            + "-ErrorAction Stop; \"admin.exe exit code $($p.ExitCode)\" } catch { "
            + "if ($unrecognized -and \"$_\".Contains($unrecognized)) { '\(unrecognizedVolume)' } "
            + "else { \"Start-Process failed: $_\" }; "
            + "exit 1 }"
    }

    // A prompt the event missed would show on the screen and as consent.exe in the guest's processes.
    func keepsTheElevation(of name: String, in environment: IntegrationEnvironment) {
        environment.keepTheScreen(of: name, as: "run-as-administrator")
        let reads: [(String, () throws -> String)] = [
            ("events", { try environment.run(environment.cli, "vm", "events", name) }),
            ("tasklist", { try environment.guestOutput(name, "tasklist.exe", "/v") }),
        ]
        for (kind, read) in reads {
            let said: String
            do { said = try read() } catch { said = "\(error)" }
            Attachment.record(said, named: "\(name)-run-as-administrator-\(kind).txt")
        }
    }

    func elevationReport(_ job: String, onDisk: String, of name: String, in environment: IntegrationEnvironment)
        async -> String
    {
        let decoder = PublishedJSON.decoder()
        var status: JobStatus?
        _ = try? await environment.eventually(timeout: .seconds(15)) {
            status = try decoder.decode(
                JobStatus.self, from: Data(environment.run(environment.cli, "job", "status", job, "--json").utf8))
            return status?.state.isFinal == true
        }
        let ended =
            switch (status?.state, status?.result) {
            case (.succeeded?, .process(let process)?):
                "powershell.exe exited \(process.exitCode.map(String.init) ?? "without a code")"
            case (let state?, _): "the job is \(state.rawValue)"
            case (nil, _): "job status did not answer"
            }
        let printed =
            (try? IntegrationEnvironment.finished(environment.cli, ["job", "output", job])).map {
                ($0.output + $0.errors).trimmingCharacters(in: .whitespacesAndNewlines)
            } ?? "job output did not run"
        let line = (try? environment.guestOutput(name, "cmd.exe", "/c", "type", onDisk)) ?? "missing"
        return "\(ended), printing \"\(printed)\"; \(onDisk): \(line)"
    }

    // Each open of a small file costs the share's round trips.
    func readsSmallFiles(_ name: String, root: String, folder: URL, in environment: IntegrationEnvironment) throws {
        let small = folder.appending(path: "small", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: small, withIntermediateDirectories: true)
        var hash = SHA256()
        for index in 0..<1000 {
            let data = Data(repeating: UInt8(index % 251), count: 1024 + index)
            try data.write(to: small.appending(path: String(format: "f%04d.bin", index)))
            hash.update(data: data)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let copy = "C:\\Users\\Public\\osmates-small-\(UUID().uuidString.prefix(8))"
        defer { _ = try? environment.guestOutput(name, "cmd.exe", "/c", "rmdir", "/s", "/q", copy) }

        func pass(_ folder: String, throughTheShare: Bool) throws -> Int {
            let script =
                "$files = [IO.Directory]::GetFiles('\(folder)') | Sort-Object; "
                + "$sha = [Security.Cryptography.SHA256]::Create(); $watch = [Diagnostics.Stopwatch]::StartNew(); "
                + "foreach ($file in $files) { $bytes = [IO.File]::ReadAllBytes($file); "
                + "[void]$sha.TransformBlock($bytes, 0, $bytes.Length, $null, 0) }; $watch.Stop(); "
                + "[void]$sha.TransformFinalBlock([byte[]]::new(0), 0, 0); "
                + "'{0} {1} {2}' -f $files.Count, [long]$watch.Elapsed.TotalMilliseconds, "
                + "(-join ($sha.Hash | ForEach-Object { $_.ToString('x2') }))"
            let arguments = ["powershell.exe", "-NoProfile", "-Command", script]
            let output =
                throughTheShare
                ? try readsTheShare(name, arguments, in: environment) : try environment.guestOutput(name, arguments)
            let fields = output.split(separator: " ").map(String.init)
            #expect(fields.count == 3 && fields.first == "1000" && fields.last == digest, "\(folder): \(output)")
            return fields.count == 3 ? Int(fields[1]) ?? -1 : -1
        }

        let share = try (1...2).map { _ in try pass("\(root)work\\small", throughTheShare: true) }
        _ = try readsTheShare(
            name,
            [
                "powershell.exe", "-NoProfile", "-Command",
                "Remove-Item -Recurse -Force -ErrorAction SilentlyContinue '\(copy)'; "
                    + "Copy-Item -Recurse '\(root)work\\small' '\(copy)'",
            ], in: environment)
        let disk = try (1...2).map { _ in try pass(copy, throughTheShare: false) }
        print(
            "1,000 small files: the share in \(share[0]) then \(share[1]) ms, the machine's disk in \(disk[0]) then "
                + "\(disk[1]) ms."
        )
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

    // viofs fails a read it hands over from its completion DPC (ADR-0062): it is read again.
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
