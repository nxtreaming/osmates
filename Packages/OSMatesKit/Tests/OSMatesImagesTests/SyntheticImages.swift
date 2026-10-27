import Compression
import Foundation
import OSMatesDomain
import OSMatesTesting

// Disk images built in the tests: a disk a new machine boots, as RAW, sparse RAW, qcow2, xz and GNU sparse tar.
enum SyntheticImages {
    // A GPT with an 8 MiB EFI system partition that holds an arm64 loader, and `extra` written where it says.
    static func bootableDisk(size: Int, extra: [(offset: Int, data: Data)] = []) -> Data {
        let esp = SyntheticDisk.fat(sectors: 8 << 11, kind: .fat12, files: [SyntheticDisk.arm64Loader]).bytes
        var disk = SyntheticDisk.gpt(
            size: size, partitions: [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 2048, volume: esp)])
        for (offset, data) in extra {
            disk.replaceSubrange(offset..<offset + data.count, with: data)
        }
        return disk
    }

    // Runs of 512-byte blocks that are not all zeros.
    static func dataRuns(_ disk: Data) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start: Int?
        for block in stride(from: 0, to: disk.count, by: 512) {
            let isData = disk[block..<min(block + 512, disk.count)].contains { $0 != 0 }
            if isData, start == nil { start = block }
            if !isData, let first = start {
                runs.append(first..<block)
                start = nil
            }
        }
        if let first = start { runs.append(first..<disk.count) }
        return runs
    }

    // Writes only the blocks with data, so that the file has holes.
    static func writeSparse(_ disk: Data, to url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        for run in dataRuns(disk) {
            try handle.seek(toOffset: UInt64(run.lowerBound))
            try handle.write(contentsOf: disk[run])
        }
        try handle.truncate(atOffset: UInt64(disk.count))
    }

    // Compression's LZMA encoder writes the xz format.
    static func xz(_ data: Data) throws -> Data {
        var output = Data()
        let filter = try OutputFilter(.compress, using: .lzma) { output.append($0 ?? Data()) }
        var offset = 0
        while offset < data.count {
            let end = min(offset + (1 << 20), data.count)
            try filter.write(data[offset..<end])
            offset = end
        }
        try filter.finalize()
        return output
    }

    // A GNU tar with `disk` as a sparse entry (type `S`): four regions in the header, 21 in each extension block. The
    // regular files of `leading` come before it, those of `others` after it.
    static func gnuSparseTar(
        name: String, disk: Data, leading: [(String, Data)] = [], others: [(String, Data)] = []
    ) -> Data {
        let runs = dataRuns(disk)
        let stored = runs.reduce(0) { $0 + $1.count }
        var header = Data(repeating: 0, count: 512)
        func put(_ text: String, _ block: inout Data, at offset: Int) {
            block.replaceSubrange(offset..<offset + text.utf8.count, with: Data(text.utf8))
        }
        func octal(_ value: Int, width: Int = 12) -> String {
            let digits = String(value, radix: 8)
            return String(repeating: "0", count: max(0, width - 1 - digits.count)) + digits + "\0"
        }
        put(name, &header, at: 0)
        put("0000644\0", &header, at: 100)
        put(octal(stored), &header, at: 124)
        put("S", &header, at: 156)
        put("ustar  \0", &header, at: 257)
        for (index, run) in runs.prefix(4).enumerated() {
            put(octal(run.lowerBound), &header, at: 386 + index * 24)
            put(octal(run.count), &header, at: 386 + index * 24 + 12)
        }
        header[482] = runs.count > 4 ? 1 : 0
        put(octal(disk.count), &header, at: 483)
        var archive = leading.reduce(Data()) { $0 + regular($1.0, $1.1) }
        archive.append(checksummed(header))
        var rest = Array(runs.dropFirst(4))
        while !rest.isEmpty {
            var block = Data(repeating: 0, count: 512)
            for (index, run) in rest.prefix(21).enumerated() {
                put(octal(run.lowerBound), &block, at: index * 24)
                put(octal(run.count), &block, at: index * 24 + 12)
            }
            rest = Array(rest.dropFirst(21))
            block[504] = rest.isEmpty ? 0 : 1
            archive.append(block)
        }
        for run in runs { archive.append(disk[run]) }
        archive.append(Data(count: (512 - stored % 512) % 512))
        for (other, contents) in others {
            archive.append(regular(other, contents))
        }
        return archive + Data(count: 1024)
    }

    private static func regular(_ name: String, _ contents: Data) -> Data {
        var entry = Data(repeating: 0, count: 512)
        func put(_ text: String, at offset: Int) {
            entry.replaceSubrange(offset..<offset + text.utf8.count, with: Data(text.utf8))
        }
        let digits = String(contents.count, radix: 8)
        put(name, at: 0)
        put("0000644\0", at: 100)
        put(String(repeating: "0", count: max(0, 11 - digits.count)) + digits + "\0", at: 124)
        put("0", at: 156)
        put("ustar  \0", at: 257)
        return checksummed(entry) + contents + Data(count: (512 - contents.count % 512) % 512)
    }

    private static func checksummed(_ header: Data) -> Data {
        var header = header
        header.replaceSubrange(148..<156, with: Data("        ".utf8))
        let sum = header.reduce(0) { $0 + Int($1) }
        let digits = String(sum, radix: 8)
        header.replaceSubrange(
            148..<156, with: Data((String(repeating: "0", count: 6 - digits.count) + digits + "\0 ").utf8))
        return header
    }

    // A qcow2 version 3 image with 64 KiB clusters, each with data in a cluster of its own, not compressed.
    static func qcow2(_ disk: Data) -> Data {
        let cluster = 1 << 16
        let l2Entries = cluster / 8
        let l1Size = (disk.count + l2Entries * cluster - 1) / (l2Entries * cluster)
        var file = Data(count: 3 * cluster)
        func put64(_ value: UInt64, at offset: Int) {
            for index in 0..<8 { file[offset + index] = UInt8(truncatingIfNeeded: value >> (56 - 8 * index)) }
        }
        func put32(_ value: UInt32, at offset: Int) {
            for index in 0..<4 { file[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
        }
        file.replaceSubrange(0..<4, with: [0x51, 0x46, 0x49, 0xFB])
        put32(3, at: 4)
        put32(16, at: 20)
        put64(UInt64(disk.count), at: 24)
        put32(UInt32(l1Size), at: 36)
        put64(UInt64(2 * cluster), at: 40)
        put64(UInt64(cluster), at: 48)
        put32(1, at: 56)
        put32(4, at: 96)
        put32(104, at: 100)
        var tables: [Int: Int] = [:]
        for index in 0..<(disk.count + cluster - 1) / cluster {
            let range = index * cluster..<min((index + 1) * cluster, disk.count)
            guard disk[range].contains(where: { $0 != 0 }) else { continue }
            let l1Index = index / l2Entries
            if tables[l1Index] == nil {
                tables[l1Index] = file.count
                put64(UInt64(file.count) | 1 << 63, at: 2 * cluster + l1Index * 8)
                file.append(Data(count: cluster))
            }
            let data = file.count
            file.append(disk[range] + Data(count: cluster - range.count))
            put64(UInt64(data) | 1 << 63, at: (tables[l1Index] ?? 0) + (index % l2Entries) * 8)
        }
        return file
    }
}
