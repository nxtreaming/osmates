import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

extension VirtualMachineCommand {
    struct Clipboard: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Read and write the clipboard of the user at a Windows, macOS or Linux machine's screen.",
            discussion: """
                These use the guest's clipboard only, never the Mac's pasteboard. What was pasted from the Mac, or a \
                program marked as concealed, is not read. Files go as a tar stream through the agent as the user at the \
                screen, as a job.
                """,
            subcommands: [Read.self, Write.self])

        struct Read: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Print the text on the guest's clipboard, or save its image or copy its files.")

            @Argument(help: "The machine's name or identifier.")
            var machine: String

            @Option(help: "Save the image as a PNG file.")
            var image: String?

            @Option(
                help: """
                    Copy the files into this folder on the Mac. A name already in it stops the copy. The files arrive \
                    quarantined, as a download is: macOS checks an app or a script from them before it first opens, \
                    and xattr -dr com.apple.quarantine <path> removes that, after chmod -R u+rwX <path> where items \
                    are read-only.
                    """)
            var files: String?

            func validate() throws {
                guard image == nil || files == nil else { throw ValidationError("Choose --image or --files.") }
            }

            func run() async throws {
                let service = makeService()
                let target = try await runningMachine(machine, in: service)
                if let files {
                    let transfer = ClipboardFileTransfer(
                        machine: target.name, direction: .toMac, paths: [VirtualMachineCommand.Copy.absolute(files)])
                    let job = try await service.startJob(.clipboard(transfer))
                    guard case .clipboard(let copy) = try result(of: try await follow(job, in: service)) else { return }
                    print("Copied \(copy.bytes) bytes:\n" + copy.paths.joined(separator: "\n"))
                    return
                }
                let clipboard = ServiceGuestClipboard(service: service, machine: target.id)
                let state = try await clipboard.state()
                if let reason = state.withholding {
                    throw ServiceError.clipboardWithheld(reason)
                }
                let part: ClipboardPart = image == nil ? .text : .image
                guard state.parts.contains(part) else {
                    throw ValidationError("The guest's clipboard holds no \(part.rawValue).")
                }
                let content = try await clipboard.read(part, of: state)
                if let image {
                    guard let png = content.image?.png else { return }
                    try png.write(to: URL(filePath: VirtualMachineCommand.Copy.absolute(image)))
                    print("Saved the \(content.image?.width ?? 0) x \(content.image?.height ?? 0) image to \(image).")
                } else {
                    FileHandle.standardOutput.write(Data((content.text ?? "").utf8))
                }
            }
        }

        struct Write: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Put text, a PNG image or files on the guest's clipboard; text from standard input otherwise."
            )

            @Argument(help: "The machine's name or identifier.")
            var machine: String

            @Option(help: "The text to put there.")
            var text: String?

            @Option(help: "A PNG file to put there.")
            var image: String?

            @Option(parsing: .upToNextOption, help: "Files and folders on the Mac to copy there.")
            var files: [String] = []

            func validate() throws {
                guard [text != nil, image != nil, !files.isEmpty].filter(\.self).count <= 1 else {
                    throw ValidationError("Choose one of --text, --image and --files.")
                }
            }

            func run() async throws {
                let service = makeService()
                let target = try await runningMachine(machine, in: service)
                if !files.isEmpty {
                    let transfer = ClipboardFileTransfer(
                        machine: target.name, direction: .toGuest, paths: files.map(VirtualMachineCommand.Copy.absolute)
                    )
                    let job = try await service.startJob(.clipboard(transfer))
                    guard case .clipboard(let copy) = try result(of: try await follow(job, in: service)) else { return }
                    print("Copied \(copy.bytes) bytes onto the clipboard as:\n" + copy.paths.joined(separator: "\n"))
                    return
                }
                var content = ClipboardContent()
                if let image {
                    let png = try Data(contentsOf: URL(filePath: VirtualMachineCommand.Copy.absolute(image)))
                    let decoded = try ClipboardImage(png: png)
                    try decoded.validate()
                    content.image = decoded
                } else if let text {
                    content.text = text
                } else {
                    let input = try FileHandle.standardInput.readToEnd() ?? Data()
                    guard let text = String(data: input, encoding: .utf8) else {
                        throw ValidationError("Standard input is not UTF-8 text.")
                    }
                    content.text = text
                }
                let clipboard = ServiceGuestClipboard(service: service, machine: target.id)
                _ = try await clipboard.set(content, origin: .host, concealed: false)
                print("Set \(target.name)'s clipboard.")
            }
        }
    }
}
