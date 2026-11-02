import Darwin
import Foundation
import OSMatesImages

// osmatesd's `--unpack-image` for ImageUnpackerTests, which name the diskutil it runs first (ADR-0090), its
// `--read-windows-media` for WindowsMediaReaderTests (ADR-0115), and its `--import-machine` for ImportChildTests
// (ADR-0117). `--list-descriptors` prints the descriptors it holds and the first bytes of those from 3 on, for
// ImageChildTests.
var arguments = Array(CommandLine.arguments.dropFirst())
var diskutil = URL(filePath: "/usr/sbin/diskutil")
if arguments.count >= 2, arguments[0] == "--diskutil" {
    diskutil = URL(filePath: arguments[1])
    arguments.removeFirst(2)
}
if arguments == [WindowsMediaReader.argument] {
    exit(WindowsMediaReader.answer())
}
if arguments.first == MachineImportReader.argument {
    exit(MachineImportReader.answer(Array(arguments.dropFirst()), diskutil: diskutil))
}
if arguments == ["--list-descriptors"] {
    var open: [Int32] = []
    var heads: [String] = []
    for descriptor in Int32(0)..<Int32(4096) where fcntl(descriptor, F_GETFD) != -1 {
        open.append(descriptor)
        guard descriptor >= 3 else { continue }
        var buffer = [UInt8](repeating: 0, count: 16)
        let read = pread(descriptor, &buffer, buffer.count, 0)
        heads.append("\(descriptor)=" + String(decoding: buffer.prefix(max(read, 0)), as: UTF8.self))
    }
    print(open.map(String.init).joined(separator: ",") + ";" + heads.joined(separator: ","))
    exit(EXIT_SUCCESS)
}
guard arguments.first == ImageUnpacker.argument else {
    FileHandle.standardError.write(
        Data(
            ("usage: OSMatesUnpackerProbe [--diskutil <path>] --unpack-image ... | --read-windows-media | "
                + "--import-machine ... | --list-descriptors\n").utf8))
    exit(EX_USAGE)
}
exit(ImageUnpacker.answer(Array(arguments.dropFirst()), diskutil: diskutil))
