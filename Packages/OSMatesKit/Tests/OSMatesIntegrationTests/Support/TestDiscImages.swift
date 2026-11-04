import Foundation

// ISO images of a label with hello.txt naming it, made with hdiutil as a person makes one (ADR-0152).
extension IntegrationEnvironment {
    func discImage(labelled label: String, in folder: URL) throws -> URL {
        let contents = folder.appending(path: label, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data("\(label) hello\n".utf8).write(to: contents.appending(path: "hello.txt"))
        let image = folder.appending(path: "\(label.lowercased()).iso")
        try run(
            URL(filePath: "/usr/bin/hdiutil"), "makehybrid", "-quiet", "-ov", "-iso", "-joliet",
            "-default-volume-name", label, "-o", image.path, contents.path)
        return image
    }
}
