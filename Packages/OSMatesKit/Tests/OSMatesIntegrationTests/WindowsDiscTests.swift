import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0152: the empty DVD drive every Windows machine has, a disc in and changed while Windows runs, Explorer's Eject,
// a disc Windows locks, a memory revert and a suspend with a disc in, and a disc whose path became a link while the
// machine was shut down.
extension IntegrationTests.Windows {
    func changesItsDisc(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let folder = environment.workDirectory.appending(path: "\(name)-discs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try environment.discImage(labelled: "OSMDISC1", in: folder)
        let second = try environment.discImage(labelled: "OSMDISC2", in: folder)
        func system(_ script: String) throws -> String {
            try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", script)
        }
        func drive() throws -> (letter: String, label: String?, loaded: Bool) {
            let line = try system(
                "$d = Get-CimInstance Win32_CDROMDrive; \"$($d.Drive)|$($d.VolumeName)|$($d.MediaLoaded)\"")
            let parts = line.trimmingCharacters(in: .whitespacesAndNewlines).split(
                separator: "|", omittingEmptySubsequences: false)
            return (
                String(parts.first ?? ""), parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : nil,
                parts.count > 2 && parts[2] == "True"
            )
        }
        func disc(_ arguments: String...) throws {
            try IntegrationEnvironment.run(environment.cli, ["vm", "disc"] + arguments)
        }
        func drive1() throws -> DiscDrive? {
            try environment.info(of: name).discDrives?.first
        }

        // (0) An empty DVD drive with a letter.
        let empty = try drive()
        #expect(!empty.letter.isEmpty && !empty.loaded, "\(empty)")
        #expect(try drive1() == DiscDrive())

        // (1) After an idle guest: the label within 10 seconds, and the file.
        try await Task.sleep(for: .seconds(5 * 60))
        try disc("insert", name, first.path)
        #expect(try await environment.eventually(timeout: .seconds(10)) { try drive().label == "OSMDISC1" })
        #expect(try system("Get-Content \(empty.letter)\\hello.txt").contains("OSMDISC1 hello"))

        // (2) A change: the new label within 10 seconds.
        try disc("insert", name, second.path)
        #expect(try await environment.eventually(timeout: .seconds(10)) { try drive().label == "OSMDISC2" })

        // (3) Explorer's Eject, in the signed-in session, reaches osmatesd.
        let beforeEject = try environment.lastEvent(of: name)
        _ = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command", Self.explorerEject(empty.letter))
        #expect(try await environment.eventually(timeout: .seconds(10)) { try drive1() == DiscDrive() })
        #expect(try environment.events(of: name, after: beforeEject).contains { $0.contains("the guest ejected") })

        // (4) A disc Windows locks: Explorer's Eject leaves it in, and Windows answers no eject request, so the eject
        // exits 75 naming the forced command, and --force takes it, recorded as forced (probe W1); unlocked, a plain
        // eject at once.
        try disc("insert", name, first.path)
        #expect(try await environment.eventually(timeout: .seconds(10)) { try drive().label == "OSMDISC1" })
        _ = try system(Self.mediaRemoval(letter: empty.letter, prevent: true))
        _ = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command", Self.explorerEject(empty.letter))
        try await Task.sleep(for: .seconds(5))
        #expect(try drive1()?.disc != nil, "a locked drive refuses Explorer's Eject")
        let refused = try IntegrationEnvironment.finished(environment.cli, ["vm", "disc", "eject", name])
        #expect(refused.status == 75, "\(refused.status): \(refused.errors)")
        #expect(refused.errors.contains("osmates vm disc eject \(name) --force"), "\(refused.errors)")
        let beforeForce = try environment.lastEvent(of: name)
        try disc("eject", name, "--force")
        #expect(try drive1() == DiscDrive())
        #expect(
            try environment.events(of: name, after: beforeForce).contains {
                $0.contains("osmdisc1.iso was ejected from disc drive 1 though the guest held it")
            })
        _ = try system(Self.mediaRemoval(letter: empty.letter, prevent: false))
        try disc("insert", name, first.path)
        #expect(try await environment.eventually(timeout: .seconds(10)) { try drive().label == "OSMDISC1" })
        let started = ContinuousClock.now
        try disc("eject", name)
        #expect(ContinuousClock.now - started < .seconds(5), "the drive is no longer held")

        // (5) A memory snapshot with the disc in, an eject, the revert: the disc reads again at once, without a boot.
        try disc("insert", name, first.path)
        #expect(try await environment.eventually(timeout: .seconds(10)) { try drive().label == "OSMDISC1" })
        // A FILETIME, 100 ns since 1601, which needs 64 bits.
        func bootTime() throws -> Int64? {
            Int64(
                try system("(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToFileTimeUtc()")
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let uptime = try #require(try bootTime())
        try environment.run(environment.cli, "snapshot", "create", name, "--name", "disc", "--memory")
        try disc("eject", name)
        try environment.run(environment.cli, "snapshot", "revert", name, "disc")
        #expect(try await environment.eventually(timeout: .seconds(60)) { try drive().label == "OSMDISC1" })
        #expect(try system("Get-Content \(empty.letter)\\hello.txt").contains("OSMDISC1 hello"), "it reads at once")
        #expect(try bootTime() == uptime, "the same boot")
        #expect(try drive1()?.disc?.lastPathComponent == "osmdisc1.iso")

        // (6) A suspend and a resume with the disc in.
        try environment.run(environment.cli, "vm", "suspend", name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(try system("Get-Content \(empty.letter)\\hello.txt").contains("OSMDISC1 hello"))

        // (7) A link in place of the image while shut down: the machine runs with the drive empty.
        try await environment.stopsAndWaits(name)
        try FileManager.default.removeItem(at: first)
        try FileManager.default.createSymbolicLink(at: first, withDestinationURL: second)
        let beforeStart = try environment.lastEvent(of: name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(try drive1() == DiscDrive())
        #expect(
            try environment.events(of: name, after: beforeStart).contains {
                $0.contains("disc drive 1 is empty") && $0.contains("link")
            })
        let trail = try environment.run(environment.cli, "audit", "show", name, "--json")
        #expect(trail.contains("osmdisc1.iso") && !trail.contains(folder.path), "by the disc's name")
    }

    static func explorerEject(_ letter: String) -> String {
        "(New-Object -ComObject Shell.Application).Namespace(17).ParseName('\(letter)\\').InvokeVerb('Eject')"
    }

    // PreventMediaRemoval through IOCTL_STORAGE_MEDIA_REMOVAL, which the drive's count keeps after the handle closes.
    // PowerShell ends a here-string only at a '@ alone at the start of its line.
    static func mediaRemoval(letter: String, prevent: Bool) -> String {
        #"""
        Add-Type -TypeDefinition @'
        using System; using System.Runtime.InteropServices;
        public static class OSMatesDisc {
          [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
          static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
          [DllImport("kernel32.dll", SetLastError = true)]
          static extern bool DeviceIoControl(IntPtr device, uint code, byte[] input, int inputSize, IntPtr output, int outputSize, out int returned, IntPtr overlapped);
          [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
          public static bool Removal(string letter, bool prevent) {
            IntPtr device = CreateFile(@"\\.\" + letter, 0x80000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
            int returned;
            bool done = DeviceIoControl(device, 0x2D4804, new byte[] { (byte)(prevent ? 1 : 0) }, 1, IntPtr.Zero, 0, out returned, IntPtr.Zero);
            CloseHandle(device);
            return done;
          }
        }
        '@
        """# + "\n[OSMatesDisc]::Removal('\(letter)', $\(prevent ? "true" : "false"))"
    }
}
