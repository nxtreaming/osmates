import Foundation

// What Windows makes of the engine's processors and caches (ADR-0076): WMI's processors and caches,
// GetLogicalProcessorInformationEx's relations and the ACPI tables EnumSystemFirmwareTables lists.
struct WindowsProcessors: Decodable {
    var processors: Int
    var cores: Int
    var logicalProcessors: Int
    // Win32_Processor.L2CacheSize, and each Win32_CacheMemory's InstalledSize, in KiB.
    var l2CacheSize: Int
    var caches: [Int]
    // "package <mask>", "core <flags> <efficiency class> <mask>" and
    // "cache <level> <type> <size> <associativity> <line size> <mask>", the type 0 unified, 1 instruction, 2 data.
    var relations: [String]
    var tables: [String]

    struct Core: Equatable {
        var flags: Int
        var efficiencyClass: Int
        var mask: UInt64
    }

    struct Cache: Equatable {
        var level: Int
        var type: Int
        var size: Int
        var ways: Int
        var lineSize: Int
        var mask: UInt64
    }

    var packages: [UInt64] {
        fields("package").compactMap { $0.count == 1 ? $0[0] : nil }
    }

    var coreRelations: [Core] {
        fields("core").compactMap {
            $0.count == 3 ? Core(flags: Int($0[0]), efficiencyClass: Int($0[1]), mask: $0[2]) : nil
        }
    }

    var cacheRelations: [Cache] {
        fields("cache").compactMap {
            $0.count == 6
                ? Cache(
                    level: Int($0[0]), type: Int($0[1]), size: Int($0[2]), ways: Int($0[3]), lineSize: Int($0[4]),
                    mask: $0[5]) : nil
        }
    }

    private func fields(_ kind: String) -> [[UInt64]] {
        relations.compactMap { line in
            let words = line.split(separator: " ")
            guard words.first == Substring(kind) else { return nil }
            let numbers = words.dropFirst().compactMap { UInt64($0) }
            return numbers.count == words.count - 1 ? numbers : nil
        }
    }

    // The relations, the firmware's tables, Windows' processor times and spinning threads, from kernel32.
    static let type = """
        Add-Type -TypeDefinition 'using System; using System.Collections.Generic; using System.Diagnostics; \
        using System.Runtime.InteropServices; using System.Threading; public static class OSMatesProcessors { \
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetLogicalProcessorInformationEx(\
        int relationship, IntPtr buffer, ref uint length); \
        [DllImport("kernel32.dll", SetLastError = true)] static extern uint EnumSystemFirmwareTables(uint provider, \
        byte[] buffer, uint size); \
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetSystemTimes(out long idle, \
        out long kernel, out long user); \
        public static string[] Relations() { uint length = 0; GetLogicalProcessorInformationEx(0xFFFF, IntPtr.Zero, \
        ref length); IntPtr buffer = Marshal.AllocHGlobal((int)length); var lines = new List<string>(); try { \
        if (!GetLogicalProcessorInformationEx(0xFFFF, buffer, ref length)) { throw new \
        System.ComponentModel.Win32Exception(); } for (int offset = 0; offset < length;) { \
        IntPtr item = IntPtr.Add(buffer, offset); int relationship = Marshal.ReadInt32(item); \
        if (relationship == 3) { lines.Add("package " + (ulong)Marshal.ReadInt64(item, 32)); } \
        else if (relationship == 0) { lines.Add("core " + Marshal.ReadByte(item, 8) + " " + \
        Marshal.ReadByte(item, 9) + " " + (ulong)Marshal.ReadInt64(item, 32)); } \
        else if (relationship == 2) { lines.Add("cache " + Marshal.ReadByte(item, 8) + " " + \
        Marshal.ReadInt32(item, 16) + " " + Marshal.ReadInt32(item, 12) + " " + Marshal.ReadByte(item, 9) + " " + \
        (ushort)Marshal.ReadInt16(item, 10) + " " + (ulong)Marshal.ReadInt64(item, 40)); } \
        offset += Marshal.ReadInt32(item, 4); } } finally { Marshal.FreeHGlobal(buffer); } return lines.ToArray(); } \
        public static string[] Tables() { uint size = EnumSystemFirmwareTables(0x41435049, null, 0); \
        var buffer = new byte[size]; EnumSystemFirmwareTables(0x41435049, buffer, size); \
        var names = new string[size / 4]; for (int i = 0; i < names.Length; i++) { \
        names[i] = System.Text.Encoding.ASCII.GetString(buffer, i * 4, 4); } return names; } \
        public static string Times() { long idle, kernel, user; GetSystemTimes(out idle, out kernel, out user); \
        return idle + " " + kernel + " " + user; } \
        public static void Spin(int threads, int milliseconds) { for (int i = 0; i < threads; i++) { \
        var thread = new Thread(() => { var clock = Stopwatch.StartNew(); \
        while (clock.ElapsedMilliseconds < milliseconds) { } }); thread.IsBackground = true; thread.Start(); } } }'
        """

    static let script = """
        \(type)
        $p = @(Get-CimInstance Win32_Processor); $c = @(Get-CimInstance Win32_CacheMemory)
        [pscustomobject]@{processors=$p.Count; cores=[int]$p[0].NumberOfCores; \
        logicalProcessors=[int]$p[0].NumberOfLogicalProcessors; l2CacheSize=[int]$p[0].L2CacheSize; \
        caches=@($c | % { [int]$_.InstalledSize }); relations=@([OSMatesProcessors]::Relations()); \
        tables=@([OSMatesProcessors]::Tables())} | ConvertTo-Json -Compress
        """

    static func read(_ machine: String, in environment: IntegrationEnvironment) throws -> WindowsProcessors {
        let output = try environment.guestOutput(machine, "powershell.exe", "-NoProfile", "-Command", script)
        return try JSONDecoder().decode(WindowsProcessors.self, from: Data(output.utf8))
    }
}
