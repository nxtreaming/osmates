import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// WE-06: what NTFS frees leaves the disk image as it deletes and on a retrim (ADR-0075).
extension IntegrationTests.Windows {
    static let trimFiles = (
        kept: #"C:\osmates-trim-kept.dat"#, large: #"C:\osmates-trim-4g.dat"#, small: #"C:\osmates-trim-1g.dat"#
    )

    // Random data in 1 MiB writes, then the volume's cache flushed.
    static func writesRandomFiles(_ files: [(path: String, mebibytes: Int)]) -> String {
        let list = files.map { "@('\($0.path)', \($0.mebibytes))" }.joined(separator: ", ")
        return """
            $r = [System.Security.Cryptography.RandomNumberGenerator]::Create(); $b = New-Object byte[] 1MB; \
            foreach ($f in @(\(list))) { $s = [System.IO.File]::Create($f[0]); \
            try { for ($i = 0; $i -lt $f[1]; $i++) { $r.GetBytes($b); $s.Write($b, 0, $b.Length) } } \
            finally { $s.Dispose() } }; Write-VolumeCache C
            """
    }

    // Past Windows' cache: FILE_FLAG_NO_BUFFERING needs a buffer aligned as VirtualAlloc's pages are.
    static func diskSHA256(of path: String) -> String {
        """
        $ErrorActionPreference = 'Stop'
        Add-Type -TypeDefinition 'using System; using System.IO; using System.Runtime.InteropServices; \
        using System.Security.Cryptography; using Microsoft.Win32.SafeHandles; public static class UncachedFile { \
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern SafeFileHandle \
        CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, \
        IntPtr template); \
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadFile(SafeFileHandle file, \
        IntPtr buffer, uint count, out uint read, IntPtr overlapped); \
        [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr VirtualAlloc(IntPtr address, \
        UIntPtr size, uint type, uint protect); \
        [DllImport("kernel32.dll")] static extern bool VirtualFree(IntPtr address, UIntPtr size, uint type); \
        public static string Sha256(string path) { \
        const uint size = 1 << 20; var bytes = new byte[size]; \
        IntPtr buffer = VirtualAlloc(IntPtr.Zero, (UIntPtr)size, 0x3000, 4); \
        if (buffer == IntPtr.Zero) { throw new IOException("VirtualAlloc " + Marshal.GetLastWin32Error()); } \
        try { using (var file = CreateFile(path, 0x80000000, 1, IntPtr.Zero, 3, 0x20000000, IntPtr.Zero)) \
        using (var sha = SHA256.Create()) { \
        if (file.IsInvalid) { throw new IOException("CreateFile " + Marshal.GetLastWin32Error()); } \
        uint read; \
        while (true) { \
        if (!ReadFile(file, buffer, size, out read, IntPtr.Zero)) { \
        throw new IOException("ReadFile " + Marshal.GetLastWin32Error()); } \
        if (read == 0) { break; } \
        Marshal.Copy(buffer, bytes, 0, (int)read); sha.TransformBlock(bytes, 0, (int)read, null, 0); } \
        sha.TransformFinalBlock(bytes, 0, 0); return BitConverter.ToString(sha.Hash).Replace("-", ""); } } \
        finally { VirtualFree(buffer, UIntPtr.Zero, 0x8000); } } }'
        [UncachedFile]::Sha256('\(path)')
        """
    }

    struct ClusterRun {
        var lcn: UInt64
        var count: UInt64
    }

    // Where a file's clusters lie on the disk, and so in disk.img.
    struct Clusters {
        var offset: UInt64
        var size: UInt64
        var runs: [ClusterRun]

        func bytes(_ runs: [ClusterRun]) -> [Range<UInt64>] {
            runs.map { offset + $0.lcn * size..<offset + ($0.lcn + $0.count) * size }
        }
    }

    // The partition's offset and the cluster's size, then a "lcn count" line for each of the file's runs, from
    // fsutil's extents. [long] reads hex and decimal.
    static func clusterRuns(of path: String) -> String {
        """
        $ErrorActionPreference = 'Stop'; \
        "$((Get-Partition -DriveLetter C).Offset) $((Get-Volume -DriveLetter C).AllocationUnitSize)"; \
        $x = (fsutil.exe file queryextents '\(path)') -join ' '; $n = '(0x[0-9a-f]+|[0-9]+)'; \
        foreach ($m in [regex]::Matches($x, "Clusters:\\s*$n\\s+LCN:\\s*$n", 'IgnoreCase')) { \
        '{0} {1}' -f [long]$m.Groups[2].Value, [long]$m.Groups[1].Value }
        """
    }

    // A "lcn count" line for each run of `runs`' clusters that NTFS has free: a 0 in the volume's bitmap, which
    // FSCTL_GET_VOLUME_BITMAP reads from a start the file system rounds down.
    static func freeClusters(_ runs: [ClusterRun]) -> String {
        let list = runs.map { "\($0.lcn),\($0.count)" }.joined(separator: ",")
        return """
            $ErrorActionPreference = 'Stop'
            Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; using System.Text; \
            using Microsoft.Win32.SafeHandles; public static class VolumeBitmap { \
            [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern SafeFileHandle \
            CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, \
            IntPtr template); \
            [DllImport("kernel32.dll", SetLastError = true)] static extern bool DeviceIoControl(SafeFileHandle device, \
            uint code, ref long input, int inputSize, byte[] output, int outputSize, out int returned, \
            IntPtr overlapped); \
            public static string Free(long[] runs) { \
            var lines = new StringBuilder(); \
            using (var volume = CreateFile(@"\\\\.\\C:", 0x80000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)) { \
            if (volume.IsInvalid) { throw new Exception("CreateFile " + Marshal.GetLastWin32Error()); } \
            for (int r = 0; r + 1 < runs.Length; r += 2) { \
            long lcn = runs[r], count = runs[r + 1], start = lcn; \
            var bitmap = new byte[16 + count / 8 + 1024]; int returned; \
            if (!DeviceIoControl(volume, 0x9006F, ref start, 8, bitmap, bitmap.Length, out returned, IntPtr.Zero) \
            && Marshal.GetLastWin32Error() != 234) { \
            throw new Exception("FSCTL_GET_VOLUME_BITMAP " + Marshal.GetLastWin32Error()); } \
            long first = BitConverter.ToInt64(bitmap, 0), free = -1; \
            for (long i = 0; i <= count; i++) { \
            long bit = lcn - first + i; \
            bool isFree = i < count && (bitmap[16 + bit / 8] & (1 << (int)(bit % 8))) == 0; \
            if (isFree && free < 0) { free = i; } \
            if (!isFree && free >= 0) { lines.AppendLine((lcn + free) + " " + (i - free)); free = -1; } } } } \
            return lines.ToString(); } }'
            [VolumeBitmap]::Free([long[]]@(\(list)))
            """
    }

    // The bytes two lists of ranges share, where neither list overlaps itself.
    static func overlap(_ first: [Range<UInt64>], _ second: [Range<UInt64>]) -> UInt64 {
        let first = first.sorted { $0.lowerBound < $1.lowerBound }
        let second = second.sorted { $0.lowerBound < $1.lowerBound }
        var (index, other, shared) = (0, 0, UInt64(0))
        while index < first.count, other < second.count {
            let lower = max(first[index].lowerBound, second[other].lowerBound)
            let upper = min(first[index].upperBound, second[other].upperBound)
            if lower < upper { shared += upper - lower }
            if first[index].upperBound < second[other].upperBound { index += 1 } else { other += 1 }
        }
        return shared
    }

    func returnsFreedSpace(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let files = Self.trimFiles
        func powershell(_ script: String, timeout: Int = 300) throws -> String {
            try environment.guestOutput(
                name, options: ["--timeout", "\(timeout)"], "powershell.exe", "-NoProfile", "-Command", script)
        }
        func gibibytes(_ bytes: UInt64) -> String {
            String(format: "%.2f GiB", Double(bytes) / Double(1 << 30))
        }
        func mebibytes(_ bytes: UInt64) -> String {
            "\(bytes >> 20) MiB"
        }
        let disk = try run.bundle.rootDisk
        let gibibyte: UInt64 = 1 << 30
        func pairs(_ output: String) -> [(UInt64, UInt64)] {
            output.split(whereSeparator: \.isNewline).compactMap { line in
                let fields = line.split(separator: " ").compactMap { UInt64($0) }
                return fields.count == 2 ? (fields[0], fields[1]) : nil
            }
        }
        func clusters(of path: String, mebibytes: UInt64) throws -> Clusters {
            let output = try powershell(Self.clusterRuns(of: path))
            let lines = pairs(output)
            let (offset, size) = try #require(lines.first, "no partition offset or cluster size: \(output)")
            let runs = lines.dropFirst().map { ClusterRun(lcn: $0.0, count: $0.1) }
            let total = runs.reduce(0) { $0 + $1.count } * size
            try #require(total == mebibytes << 20, "\(path) takes \(total) bytes in \(runs.count) runs: \(output)")
            return Clusters(offset: offset, size: size, runs: runs)
        }
        // What disk.img holds in the file's own clusters, so what Windows writes elsewhere does not count.
        func held(_ clusters: Clusters) throws -> UInt64 {
            try IntegrationEnvironment.dataRanges(of: disk, in: clusters.bytes(clusters.runs))
                .reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        }
        // The clusters NTFS has free, and what disk.img holds in them: Windows may have taken others again. The
        // image is read first, so a cluster Windows wrote meanwhile is no longer free in the bitmap read after.
        func heldWhileFree(_ clusters: Clusters) throws -> (free: UInt64, held: UInt64) {
            let data = try IntegrationEnvironment.dataRanges(of: disk, in: clusters.bytes(clusters.runs))
            var free: [ClusterRun] = []
            for start in stride(from: 0, to: clusters.runs.count, by: 200) {
                let runs = Array(clusters.runs[start..<min(start + 200, clusters.runs.count)])
                free += pairs(try powershell(Self.freeClusters(runs))).map { ClusterRun(lcn: $0.0, count: $0.1) }
            }
            let bytes = clusters.bytes(free)
            return (bytes.reduce(0) { $0 + $1.upperBound - $1.lowerBound }, Self.overlap(data, bytes))
        }
        // At most 64 MiB in the clusters NTFS has free, with `least` of them still free for the check to count.
        func trimmed(_ clusters: Clusters, keeping least: UInt64, after what: String) async throws -> (
            free: UInt64, held: UInt64
        ) {
            var found = (free: UInt64(0), held: UInt64(0))
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    found = try heldWhileFree(clusters)
                    return found.held <= 64 << 20
                },
                "\(what) left \(mebibytes(found.held)) in the \(gibibytes(found.free)) of its clusters NTFS has free")
            #expect(found.free >= least, "Windows took all but \(gibibytes(found.free)) of the clusters again")
            return found
        }
        // `du` of disk.img once two reads 10 s apart are within 8 MiB, or after 2 minutes, and the MiB it changed by
        // in each 10 s.
        func settled() async throws -> (bytes: UInt64, steps: [Int64]) {
            _ = try powershell("Write-VolumeCache C")
            var last = try IntegrationEnvironment.allocatedBytes(of: disk)
            var steps: [Int64] = []
            for _ in 0..<12 {
                try await Task.sleep(for: .seconds(10))
                let now = try IntegrationEnvironment.allocatedBytes(of: disk)
                let step = Int64(now) - Int64(last)
                steps.append(step >> 20)
                last = now
                if abs(step) < 8 << 20 { break }
            }
            return (last, steps)
        }
        let mark = try marksTheSource(name, in: environment)

        let sectors = try environment.guestOutput(name, "fsutil.exe", "fsinfo", "sectorinfo", "C:")
        #expect(sectors.contains("Trim Supported"), "\(sectors)")
        #expect(sectors.contains("Not Thinly-Provisioned"), "\(sectors)")
        let query = ["fsutil.exe", "behavior", "query", "DisableDeleteNotify"]
        #expect(try environment.guestOutput(name, query).contains("NTFS DisableDeleteNotify = 0"))
        let media = try powershell(
            "$d = Get-Partition -DriveLetter C | Get-Disk; "
                + "\"$((Get-PhysicalDisk | ? DeviceId -eq $d.Number).MediaType) $($d.ProvisioningType)\"")
        #expect(media == "SSD Fixed", "C: is on \(media)")

        defer {
            let paths = [files.kept, files.large, files.small].map { "'\($0)'" }.joined(separator: ", ")
            _ = try? powershell("Remove-Item -LiteralPath \(paths) -ErrorAction SilentlyContinue")
        }
        _ = try powershell(
            Self.writesRandomFiles([(files.kept, 64), (files.large, 4096), (files.small, 1024)]), timeout: 600)
        let kept = try powershell("(Get-FileHash -Algorithm SHA256 '\(files.kept)').Hash")
        let stored = try powershell(Self.diskSHA256(of: files.kept))
        #expect(stored == kept, "the disk holds \(stored) of the file written as \(kept)")
        let large = try clusters(of: files.large, mebibytes: 4096)
        let small = try clusters(of: files.small, mebibytes: 1024)
        let written = try held(large)
        #expect(written == gibibyte * 4, "the 4 GiB file's clusters hold \(gibibytes(written)) in disk.img")

        // Delete notifications are NTFS's TRIM: with them off a delete sends none.
        _ = try environment.guestOutput(name, "fsutil.exe", "behavior", "set", "disabledeletenotify", "1")
        defer { _ = try? environment.guestOutput(name, "fsutil.exe", "behavior", "set", "disabledeletenotify", "0") }
        _ = try powershell("Remove-Item -LiteralPath '\(files.large)'; Write-VolumeCache C")
        try await Task.sleep(for: .seconds(5))
        let deleted = try held(large)
        #expect(deleted + gibibyte / 2 > written, "\(gibibytes(written)) before, \(gibibytes(deleted)) after")
        _ = try environment.guestOutput(name, "fsutil.exe", "behavior", "set", "disabledeletenotify", "0")
        #expect(try environment.guestOutput(name, query).contains("NTFS DisableDeleteNotify = 0"))

        let retrim = ContinuousClock.now
        _ = try powershell("Optimize-Volume -DriveLetter C -ReTrim -Verbose", timeout: 600)
        let took = ContinuousClock.now - retrim
        let retrimmed = try await trimmed(large, keeping: gibibyte, after: "the retrim")
        let left = try held(large)

        let (before, steps) = try await settled()
        _ = try powershell("Remove-Item -LiteralPath '\(files.small)'")
        let freed = try await trimmed(small, keeping: gibibyte / 2, after: "deleting 1 GiB")
        let again = ContinuousClock.now
        _ = try powershell("Optimize-Volume -DriveLetter C -ReTrim; Write-VolumeCache C", timeout: 600)
        let tookAgain = ContinuousClock.now - again
        // Recorded, not checked: `du` also counts what Windows writes meanwhile and the gaps APFS fills around those
        // writes (ADR-0075).
        let du = try IntegrationEnvironment.allocatedBytes(of: disk)
        let measured = ContinuousClock.now
        let retrimmedSmall = try await trimmed(small, keeping: gibibyte / 2, after: "another retrim")
        try await Task.sleep(until: measured + .seconds(30))
        let later = try IntegrationEnvironment.allocatedBytes(of: disk)
        let growth = "disk.img changed by \(steps.map(String.init).joined(separator: ", ")) MiB every 10 s"
        let reported = try #require(try environment.info(of: name).disk?.allocated, "vm info shows no disk")

        let read = try powershell(Self.diskSHA256(of: files.kept))
        #expect(read == kept, "the file kept reads \(read) after the trims, written as \(kept)")
        _ = try powershell("Remove-Item -LiteralPath '\(files.kept)'")
        try await checksTheSource(
            name, since: mark, loaded: false, after: "the trims", allowsResets: false, in: environment)
        let line =
            "the 4 GiB file's \(large.runs.count) runs held \(gibibytes(written)) in disk.img, \(gibibytes(deleted)) "
            + "after its delete without delete notifications, \(gibibytes(left)) after the retrim of "
            + "\(String(format: "%.1f", took.seconds)) s, \(mebibytes(retrimmed.held)) of it in the "
            + "\(gibibytes(retrimmed.free)) NTFS had free; the 1 GiB file's \(small.runs.count) runs held "
            + "\(mebibytes(freed.held)) in the \(gibibytes(freed.free)) NTFS had free after its delete with them, "
            + "\(mebibytes(retrimmedSmall.held)) in \(gibibytes(retrimmedSmall.free)) after another retrim of "
            + "\(String(format: "%.1f", tookAgain.seconds)) s; disk.img took \(gibibytes(before)) before the delete "
            + "(\(growth)), \(gibibytes(du)) after the retrim, \(gibibytes(later)) 30 s later, "
            + "\(gibibytes(reported)) in vm info"
        print("Windows: \(line).")
        run.note(line)
    }
}
