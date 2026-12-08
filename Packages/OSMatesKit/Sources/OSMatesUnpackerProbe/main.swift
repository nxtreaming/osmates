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
// For MachineImportSurveyTests: fcntl's read lock on one byte, as QEMU holds an image, until standard input ends.
if arguments.count == 3, arguments[0] == "--hold-read-lock", let offset = off_t(arguments[2]) {
    var lock = Darwin.flock()
    lock.l_type = Int16(F_RDLCK)
    lock.l_whence = Int16(SEEK_SET)
    lock.l_start = offset
    lock.l_len = 1
    let descriptor = open(arguments[1], O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0, fcntl(descriptor, F_SETLK, &lock) == 0 else { exit(EXIT_FAILURE) }
    FileHandle.standardOutput.write(Data("held\n".utf8))
    _ = FileHandle.standardInput.readDataToEndOfFile()
    exit(EXIT_SUCCESS)
}
guard arguments.first == ImageUnpacker.argument else {
    FileHandle.standardError.write(
        Data(
            ("usage: OSMatesUnpackerProbe [--diskutil <path>] --unpack-image ... | --read-windows-media | "
                + "--import-machine ... | --list-descriptors | --hold-read-lock <file> <offset>\n").utf8))
    exit(EX_USAGE)
}
exit(ImageUnpacker.answer(Array(arguments.dropFirst()), diskutil: diskutil))
