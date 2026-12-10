import CryptoKit
import Foundation
import OSMatesDomain
import Synchronization
import Testing

// ADR-0043: viofs and WinFsp, which the answer file installed, are attestation-signed and load; virtiofs.exe
// runs as the service upstream sets up, restarted when it fails, after a stop and a start; shares come and go while the
// machine runs, under a drive the agent names, for the service and for the user's desktop alike; a 1 GiB file round
// trips, a rename stays inside its share, names are found ignoring case, Run as administrator elevates a program in a
// share, 1,000 small files read as on the machine's disk, a folder of 5,000 entries lists in dir and Explorer while
// Explorer answers within a second and the worker runs on, and a read-only share answers Access denied.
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
        try await elevatesAProgramInTheShare(run, root: root, folder: work)
        try readsSmallFiles(name, root: root, folder: work, in: environment)
        try listsAFolderOfManyEntries(run, root: root, folder: work)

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

    // The shares are a Mount Manager drive, which Windows resolves a file's volume through: Run as administrator on a
    // program in a share raises the consent prompt and runs it elevated, writing the share, and
    // GetFinalPathNameByHandleW names a share's file on that drive (ADR-0043 point 2). The program is Windows' own
    // cmd.exe copied into the share: Defender's cloud protection took an unsigned test program for unwanted software
    // (os error 225), and the step adds no exclusion. Each run prints the volume's information.
    func elevatesAProgramInTheShare(_ run: WindowsRun, root: String, folder: URL) async throws {
        let (environment, name) = (run.environment, run.name)
        let mountPoint = try environment.guestOutput(
            name, "reg.exe", "query", "HKLM\\Software\\VirtIO-FS", "/v", "MountPoint")
        #expect(mountPoint.contains("\\\\.\\\(root.prefix(2))"), "the shares' drive \(root): \(mountPoint)")
        let finalPath = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command", Self.finalPath(of: "\(root)work\\README.TXT"))
        #expect(
            finalPath.caseInsensitiveCompare("\\\\?\\\(root)work\\README.TXT") == .orderedSame,
            "GetFinalPathNameByHandleW: \(finalPath)")
        let shared = "\(root)work\\cmd.exe"
        _ = try environment.guestOutput(name, "cmd.exe", "/c", "copy", "/y", "C:\\Windows\\System32\\cmd.exe", shared)
        let written = folder.appending(path: "elevated.txt")
        // The elevated cmd writes its groups on the system's drive first, which says it ran when the share's file is
        // missing.
        let onDisk = "C:\\Users\\Public\\osmates-elevated.txt"
        let files = [onDisk, "\(root)work\\elevated.txt"]
        let removeOnDisk = { _ = try? environment.guestOutput(name, "cmd.exe", "/c", "del", "/f", "/q", onDisk) }
        removeOnDisk()
        defer { removeOnDisk() }
        let volume = try? environment.guestOutput(name, "fsutil.exe", "fsinfo", "volumeinfo", String(root.prefix(2)))
        print("The share's volume: \(volume ?? "fsutil did not answer")")

        let fromShare = try environment.lastEvent(of: name)
        let elevated = try environment.detach(
            name, ["powershell.exe", "-NoProfile", "-Command", Self.elevation(of: shared, writing: files)],
            options: ["--desktop"])
        defer { _ = try? environment.run(environment.cli, "job", "cancel", elevated) }
        let consent = try await answerConsent(shownAfter: fromShare, with: "alt+y", in: name, environment)
        #expect(consent != nil, "Run as administrator on the share's program raised no consent prompt")
        if consent == nil {
            keepsTheElevation(of: name, in: environment)
        }
        let ran = try await environment.eventually(timeout: .seconds(60)) {
            (try? environment.guestOutput(name, "cmd.exe", "/c", "type", onDisk))?.contains("S-1-16-") == true
        }
        let report = await elevationReport(elevated, onDisk: onDisk, of: name, in: environment)
        print("Run as administrator from the share: \(report)")
        guard ran else {
            Issue.record("the share's program did not run as administrator: \(report)")
            return
        }
        let groups = try environment.guestOutput(name, "cmd.exe", "/c", "type", onDisk)
        #expect(groups.contains(Self.highIntegrity), "\(groups)")
        let inTheShare = (try? Data(contentsOf: written)).map { String(decoding: $0, as: UTF8.self) }
        #expect(inTheShare?.contains(Self.highIntegrity) == true, "\(report)")
    }

    // Mandatory Label\High Mandatory Level, which an elevated token carries; a SID reads the same in any language.
    static let highIntegrity = "S-1-16-12288"

    // What GetFinalPathNameByHandleW names for an open file, or the Windows error it failed with.
    static func finalPath(of file: String) -> String {
        "Add-Type -Namespace OSMates -Name FinalPath -MemberDefinition '[DllImport(\"kernel32.dll\", "
            + "CharSet = CharSet.Unicode, SetLastError = true)] public static extern uint GetFinalPathNameByHandleW("
            + "Microsoft.Win32.SafeHandles.SafeFileHandle file, System.Text.StringBuilder path, uint length, "
            + "uint flags);'; $f = [IO.File]::Open('\(file)', 'Open', 'Read', 'ReadWrite'); "
            + "$p = New-Object Text.StringBuilder 1024; $n = [OSMates.FinalPath]::GetFinalPathNameByHandleW("
            + "$f.SafeFileHandle, $p, 1024, 0); $e = [Runtime.InteropServices.Marshal]::GetLastWin32Error(); "
            + "$f.Close(); if ($n -gt 0) { $p.ToString() } else { \"error $e\" }"
    }

    // cmd.exe run as administrator writes `whoami /groups` into each file. -Wait alone hides how it ended.
    static func elevation(of program: String, writing files: [String]) -> String {
        let commands = files.map { "whoami /groups > \"\($0)\"" }.joined(separator: " & ")
        return "try { $p = Start-Process '\(program)' -ArgumentList '/c \(commands)' -Verb RunAs -Wait -PassThru "
            + "-ErrorAction Stop; \"cmd.exe exit code $($p.ExitCode)\" } catch { \"Start-Process failed: $_\"; exit 1 }"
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
        let groups = try? environment.guestOutput(name, "cmd.exe", "/c", "type", onDisk)
        let level =
            switch groups {
            case nil: "missing"
            case let groups? where groups.contains(Self.highIntegrity): "High Mandatory Level"
            case let groups?: groups.firstMatch(of: /S-1-16-\d+/).map { String($0.0) } ?? "no integrity level"
            }
        return "\(ended), printing \"\(printed)\"; \(onDisk): \(level)"
    }

    // Each open of a small file costs the share's round trips. Get-FileHash reads them as a person would: Defender
    // stopped a command line of .NET calls that hashed the files' bytes as Trojan:Win32/ClickFix.ZZH!MTB.
    func readsSmallFiles(_ name: String, root: String, folder: URL, in environment: IntegrationEnvironment) throws {
        let small = folder.appending(path: "small", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: small, withIntermediateDirectories: true)
        var digests: [String] = []
        for index in 0..<1000 {
            let data = Data(repeating: UInt8(index % 251), count: 1024 + index)
            try data.write(to: small.appending(path: String(format: "f%04d.bin", index)))
            digests.append(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        let copy = "C:\\Users\\Public\\osmates-small-\(UUID().uuidString.prefix(8))"
        defer { _ = try? environment.guestOutput(name, "cmd.exe", "/c", "rmdir", "/s", "/q", copy) }

        // The milliseconds the hashes took, then each file's hash in the order of the names.
        func pass(_ folder: String, throughTheShare: Bool) throws -> Int {
            let script =
                "$ErrorActionPreference = 'Stop'; $files = Get-ChildItem -File -LiteralPath '\(folder)' | "
                + "Sort-Object Name; $started = Get-Date; $hashes = $files | Get-FileHash -Algorithm SHA256; "
                + "[long]((Get-Date) - $started).TotalMilliseconds; $hashes.Hash"
            let arguments = ["powershell.exe", "-NoProfile", "-Command", script]
            let output =
                throughTheShare
                ? try readsTheShare(name, arguments, in: environment) : try environment.guestOutput(name, arguments)
            let lines = output.split(whereSeparator: \.isNewline).map(String.init)
            let hashes = lines.dropFirst().map { $0.lowercased() }
            #expect(hashes == digests, "\(folder): \(hashes.count) hashes, \(lines.first ?? "no output")")
            return lines.first.flatMap { Int($0) } ?? -1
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

    // Another app's virtio-fs server crashed its host on a share of over 3,000 entries, and its guests' Explorer stopped
    // for 2 to 4 s with the shares' drive mapped. Explorer opens This PC, the shares' root and the folder, while
    // SendMessageTimeout to its window times its answers: the longest is Explorer's longest stop.
    func listsAFolderOfManyEntries(_ run: WindowsRun, root: String, folder: URL) throws {
        let (environment, name) = (run.environment, run.name)
        let many = folder.appending(path: "many", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
        for index in 0..<Self.manyEntries {
            try Data("\(index)".utf8).write(to: many.appending(path: String(format: "entry-%05d.txt", index)))
        }
        let id = try #require(run.machine?.id)
        let workers = environment.workers(of: id)
        let started = ContinuousClock.now
        let listed = try readsTheShare(name, ["cmd.exe", "/c", "dir", "/b", "\(root)work\\many"], in: environment)
            .split(whereSeparator: \.isNewline).count
        let dir = ContinuousClock.now - started
        #expect(listed == Self.manyEntries, "dir listed \(listed) entries")
        let explorer = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
            Self.explorerAnswers(root: root, folder: "\(root)work\\many"))
        let fields = explorer.split(separator: " ").compactMap { Int($0) }
        #expect(fields.count == 2, "Explorer's check said \(explorer)")
        let (longest, items) = (fields.first ?? -1, fields.last ?? -1)
        #expect(items == Self.manyEntries, "Explorer's folder holds \(items) items")
        #expect((0...1000).contains(longest), "Explorer did not answer for \(longest) ms")
        let after = environment.workers(of: id)
        #expect(after == workers && !after.isEmpty, "the worker was \(workers), then \(after)")
        print(
            "\(Self.manyEntries) entries: dir in \(dir); Explorer listed \(items) and answered its window within "
                + "\(longest) ms at the longest, on This PC, the shares' root and the folder.")
    }

    static let manyEntries = 5000

    // Prints the longest answer in milliseconds, then how many items Explorer's folder holds.
    static func explorerAnswers(root: String, folder: String) -> String {
        "$ErrorActionPreference = 'Stop'; Add-Type -Namespace OSMates -Name Answers -MemberDefinition "
            + "'[DllImport(\"user32.dll\")] public static extern IntPtr SendMessageTimeoutW(IntPtr window, uint message, "
            + "IntPtr w, IntPtr l, uint flags, uint timeout, out IntPtr result);'; "
            + "$shell = New-Object -ComObject Shell.Application; $before = @($shell.Windows() | ForEach-Object { $_.HWND }); "
            + "Start-Process explorer.exe -ArgumentList 'shell:MyComputerFolder'; $window = $null; "
            + "for ($i = 0; $i -lt 150 -and -not $window; $i++) { Start-Sleep -Milliseconds 100; "
            + "$window = @($shell.Windows() | Where-Object { $before -notcontains $_.HWND })[0] }; "
            + "if (-not $window) { 'no Explorer window'; exit 1 }; $handle = [IntPtr]$window.HWND; $script:longest = 0; "
            + "function Watch([int]$milliseconds) { $end = (Get-Date).AddMilliseconds($milliseconds); "
            + "while ((Get-Date) -lt $end) { $watch = [Diagnostics.Stopwatch]::StartNew(); $answer = [IntPtr]::Zero; "
            + "[void][OSMates.Answers]::SendMessageTimeoutW($handle, 0, [IntPtr]::Zero, [IntPtr]::Zero, 0, 20000, "
            + "[ref]$answer); $took = $watch.ElapsedMilliseconds; if ($took -gt $script:longest) { $script:longest = $took }; "
            + "Start-Sleep -Milliseconds 20 } }; "
            + "Watch 4000; $window.Navigate('\(root)'); Watch 4000; $window.Navigate('\(folder)'); Watch 6000; "
            + "$items = $window.Document.Folder.Items().Count; $window.Quit(); \"$script:longest $items\""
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
