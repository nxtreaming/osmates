import Foundation
import OSMatesImages

// osmatesd's `--unpack-image` for ImageUnpackerTests, which name the diskutil it runs first (ADR-0090), and its
// `--read-windows-media` for WindowsMediaReaderTests (ADR-0115).
var arguments = Array(CommandLine.arguments.dropFirst())
var diskutil = URL(filePath: "/usr/sbin/diskutil")
if arguments.count >= 2, arguments[0] == "--diskutil" {
    diskutil = URL(filePath: arguments[1])
    arguments.removeFirst(2)
}
if arguments == [WindowsMediaReader.argument] {
    exit(WindowsMediaReader.answer())
}
guard arguments.first == ImageUnpacker.argument else {
    FileHandle.standardError.write(
        Data("usage: OSMatesUnpackerProbe [--diskutil <path>] --unpack-image ... | --read-windows-media\n".utf8))
    exit(EX_USAGE)
}
exit(ImageUnpacker.answer(Array(arguments.dropFirst()), diskutil: diskutil))
