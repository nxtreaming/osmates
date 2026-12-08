import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A machine with BitLocker on gets another trixie build by hand, suspended for it as a person would, then
// `vm update-firmware` moves it to the cache's build: the drive unlocks without its recovery key, protection is back,
// PCR 7's variables keep their bytes, a revert brings the old build back and unlocks, and a second update works
// (ADR-0172).
extension IntegrationTests.Windows {
    // The data of the variables EDK2 measures into PCR 7, by name, from nvram.bin of the stopped machine. SecureBoot
    // is volatile, never in the store; the TPM protector's "Uses Secure Boot" shows it on.
    static let measuredVariables: [(name: String, vendor: UUID)] = [
        ("PK", SecureBoot.globalVariable), ("KEK", SecureBoot.globalVariable),
        ("db", SecureBoot.imageSecurityDatabase), ("dbx", SecureBoot.imageSecurityDatabase),
        ("dbt", SecureBoot.imageSecurityDatabase),
    ]

    func measuredVariables(of run: WindowsRun) throws -> [String: Data] {
        let store = try FirmwareVariableStore(image: Data(contentsOf: try run.bundle.variableStore))
        var found: [String: Data] = [:]
        for (name, vendor) in Self.measuredVariables {
            found[name] = store[name, vendor]?.data
        }
        return found
    }

    // TPM2_PCR_Read of SHA-256 PCR 0 and 7 through TBS, as LocalSystem: the response's two digests in hex.
    static let pcrRead = """
        Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class OSMatesTbs { \
        [StructLayout(LayoutKind.Sequential)] public struct Params { public uint version; public uint flags; } \
        [DllImport("tbs.dll")] public static extern uint Tbsi_Context_Create(ref Params p, out IntPtr c); \
        [DllImport("tbs.dll")] public static extern uint Tbsip_Submit_Command(IntPtr c, uint l, uint p, byte[] d, \
        uint n, byte[] r, ref uint m); [DllImport("tbs.dll")] public static extern uint Tbsip_Context_Close(IntPtr c); }'; \
        $p = New-Object OSMatesTbs+Params; $p.version = 2; $p.flags = 4; $c = [IntPtr]::Zero; \
        $e = [OSMatesTbs]::Tbsi_Context_Create([ref]$p, [ref]$c); if ($e -ne 0) { throw ('TBS context ' + $e) }; \
        $d = [byte[]](0x80,0x01,0,0,0,0x14,0,0,0x01,0x7E,0,0,0,1,0,0x0B,3,0x81,0,0); \
        $r = New-Object byte[] 4096; $m = [uint32]4096; \
        $e = [OSMatesTbs]::Tbsip_Submit_Command($c, 0, 200, $d, [uint32]$d.Length, $r, [ref]$m); \
        [OSMatesTbs]::Tbsip_Context_Close($c) | Out-Null; if ($e -ne 0) { throw ('TBS command ' + $e) }; \
        [BitConverter]::ToString($r, 0, $m) -replace '-',''
        """

    // PCR 0 and 7 from the response: header, update counter, the selection out, then two 32-byte digests.
    func pcrs(of name: String, in environment: IntegrationEnvironment) throws -> (pcr0: String, pcr7: String) {
        let hex = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.pcrRead)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = stride(from: 0, to: hex.count - 1, by: 2).compactMap { offset -> UInt8? in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)
        }
        try #require(bytes.count >= 64 + 30, "TPM2_PCR_Read answered \(hex)")
        try #require(bytes[6..<10].allSatisfy { $0 == 0 }, "TPM2_PCR_Read failed: \(hex)")
        let digests = Array(bytes[24...])
        try #require(digests[0..<4] == [0, 0, 0, 2] && digests[4..<6] == [0, 32], "two SHA-256 digests in \(hex)")
        let first = digests[6..<38].map { String(format: "%02x", $0) }.joined()
        let second = digests[40..<72].map { String(format: "%02x", $0) }.joined()
        return (first, second)
    }

    func firmwareDigest(_ file: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }

    // `vm update-firmware --json`, within 30 minutes: two boots and two stops, Windows' servicing included.
    func updateFirmware(of run: WindowsRun) throws -> FirmwareUpdateResult {
        let output = try run.environment.run(
            run.environment.cli, "vm", "update-firmware", run.name, "--json", timeout: .seconds(30 * 60))
        return try PublishedJSON.decoder().decode(FirmwareUpdateResult.self, from: Data(output.utf8))
    }

    // Unlocked by itself, protection on, no suspension left, PCR 7 and 11 with Secure Boot.
    func unlocksWithItsTPM(_ run: WindowsRun, _ when: String) async throws {
        try await run.answers()
        let encryption = try await fullProtection(of: run.name, in: run.environment, within: .seconds(120))
        #expect(
            encryption?.protection == "On" && encryption?.encrypted == 100, "\(when): \(String(describing: encryption))"
        )
        let protector = encryption?.tpmProtector ?? ""
        #expect(
            protector.contains("7, 11") && protector.contains("Uses Secure Boot for integrity validation"),
            "\(when): \(protector)")
    }

    func updatesTheFirmware(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let other = try #require(IntegrationEnvironment.otherFirmware, "OSMATES_EDK2_OTHER names the other build")
        let otherCode = other.appending(path: "code.fd")
        let otherVersion = try String(contentsOf: other.appending(path: "version.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle = try run.bundle
        try await unlocksWithItsTPM(run, "before")
        let hardwareBefore = try hardware(of: name, in: environment)

        // The other build, put in as a person who suspended BitLocker first would.
        _ = try environment.guestOutput(name, "manage-bde.exe", "-protectors", "-disable", "C:", "-RebootCount", "1")
        try await run.stops()
        try DiskImageFileForTests.replace(bundle.firmwareCode, with: otherCode)
        try await run.answers()
        _ = try environment.guestOutput(name, "manage-bde.exe", "-protectors", "-enable", "C:")
        try await unlocksWithItsTPM(run, "on \(otherVersion)")
        #expect(try hardware(of: name, in: environment).biosVersion == otherVersion)
        let pcrsBefore = try pcrs(of: name, in: environment)
        try await run.stops()
        let variablesBefore = try measuredVariables(of: run)
        #expect(variablesBefore["PK"] != nil && variablesBefore["db"] != nil, "the store has Secure Boot's keys")
        let recordBefore = try run.configuration().firmware

        // The update, from a build config.json does not record.
        let mark = try environment.lastEvent(of: name)
        let started = ContinuousClock.now
        let update = try updateFirmware(of: run)
        let took = ContinuousClock.now - started
        print("Windows: \(update.text.description) (\(took)).")
        #expect(update.updated && update.from == nil && update.bitLocker == .suspendedAndResumed, "\(update)")
        #expect(update.to.version != otherVersion && update.to != recordBefore)
        #expect(try firmwareDigest(bundle.firmwareCode) == update.to.sha256)
        #expect(try run.configuration().firmware == update.to)
        let snapshot = try #require(update.snapshot)
        #expect(snapshot.name == "Before firmware \(update.to.version)")
        #expect(try firmwareDigest(bundle.snapshot(snapshot.id).firmwareCode) == firmwareDigest(otherCode))
        #expect(try environment.status(of: try run.spec)?.state.isFinal == true, "the update leaves it stopped")
        #expect(try measuredVariables(of: run) == variablesBefore, "PCR 7's variables keep their bytes")
        let events = try environment.events(of: name, after: mark)
        #expect(
            events.contains { $0.contains("its firmware went from an unrecorded build to EDK2 \(update.to.version)") },
            "\(events)")

        // The new build: unlocks by itself, and again after a restart.
        try await unlocksWithItsTPM(run, "on \(update.to.version)")
        let pcrsAfter = try pcrs(of: name, in: environment)
        print(
            "Windows: PCR 0 \(pcrsBefore.pcr0) on \(otherVersion), \(pcrsAfter.pcr0) on \(update.to.version); "
                + "PCR 7 \(pcrsBefore.pcr7), \(pcrsAfter.pcr7).")
        var hardwareAfter = try hardware(of: name, in: environment)
        #expect(hardwareAfter.biosVersion == update.to.version)
        hardwareAfter.biosVersion = hardwareBefore.biosVersion
        #expect(hardwareAfter == hardwareBefore, "only the BIOS version changes")
        _ = try? environment.guestOutput(name, "shutdown.exe", "/r", "/t", "0")
        try await Task.sleep(for: .seconds(20))
        try await unlocksWithItsTPM(run, "after a restart")

        // The snapshot has the old build back, which unlocks; a second update from there works the same.
        try await run.stops()
        try environment.run(environment.cli, "snapshot", "revert", name, snapshot.id.uuidString)
        #expect(try firmwareDigest(bundle.firmwareCode) == firmwareDigest(otherCode))
        #expect(try run.configuration().firmware == nil, "the hand-copied build stays unrecorded")
        try await unlocksWithItsTPM(run, "after the revert")
        #expect(try hardware(of: name, in: environment).biosVersion == otherVersion)
        try await run.stops()
        let again = try updateFirmware(of: run)
        #expect(again.updated && again.bitLocker == .suspendedAndResumed && again.to == update.to, "\(again)")
        try await unlocksWithItsTPM(run, "after the second update")
        try await run.stops()
        let current = try updateFirmware(of: run)
        #expect(!current.updated, "the same build changes nothing: \(current)")
        try await run.answers()
        run.note(
            "updated from \(otherVersion) to \(update.to.version) in \(took); PCR 7 "
                + (pcrsBefore.pcr7 == pcrsAfter.pcr7 ? "kept" : "changed") + ", its variables kept")
    }
}

// The harness's own swap, as a hand copy would make it: firmware.fd's mode kept. replaceItemAt would put the old
// file's extended attributes on the new one, which a 0444 file refuses (Cocoa 513), so the copy is renamed over it.
enum DiskImageFileForTests {
    struct SystemCallFailed: Error, CustomStringConvertible {
        var call: String
        var code: Int32

        var description: String { "\(call) failed: errno \(code) (\(String(cString: strerror(code))))" }
    }

    static func replace(_ file: URL, with source: URL) throws {
        let folder = file.deletingLastPathComponent()
        let incoming = folder.appending(path: ".\(file.lastPathComponent).test")
        do {
            try? FileManager.default.removeItem(at: incoming)
            try FileManager.default.copyItem(at: source, to: incoming)
            guard rename(incoming.path, file.path) == 0 else {
                let call = "rename(\(incoming.lastPathComponent), \(file.lastPathComponent))"
                throw SystemCallFailed(call: call, code: errno)
            }
            guard chmod(file.path, 0o444) == 0 else {
                throw SystemCallFailed(call: "chmod(\(file.lastPathComponent), 0444)", code: errno)
            }
        } catch {
            // The modes, ACLs, flags and extended attributes of the bundle and its files.
            let listing = [["-lde@O", folder.path], ["-lae@O", folder.path]].map { arguments in
                (try? IntegrationEnvironment.finished(URL(filePath: "/bin/ls"), arguments))
                    .map { $0.output + $0.errors } ?? "ls did not run"
            }
            throw CommandFailure(command: "replace \(file.path)", output: "\(error)\n\(listing.joined())")
        }
    }
}
