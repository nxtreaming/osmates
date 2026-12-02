import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

// OSMates' own settings, which osmatesd keeps for every machine.
struct AppSettingsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "settings",
        abstract: "Show or change the settings of OSMates itself.",
        subcommands: [ImageCacheCommand.self])
}

// Where the images new machines start from are kept (ADR-0068).
struct ImageCacheCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image-cache",
        abstract: "Show where downloaded images are kept, or move them to another folder.",
        discussion: """
            The image cache holds the restore images, disk images and installers that new machines start from, one \
            copy of each for every machine made from it. It's in ~/Library/Caches/OSMates/Images until you move it. \
            While the folder you chose is on a drive that isn't attached, downloads go to that default folder.
            """,
        subcommands: [Show.self, Move.self],
        defaultSubcommand: Show.self)

    struct Show: AsyncParsableCommand, JSONCommand {
        // Named, so that --experimental-dump-help gives it as the default subcommand.
        static let configuration = CommandConfiguration(
            commandName: "show", abstract: "Say where the image cache is and what it holds.")

        @OptionGroup var output: OutputOptions<ImageCacheStatus>

        func run() async throws {
            guard let status = try await makeService().status().imageCache else {
                throw ValidationError("osmatesd doesn't say where its image cache is.")
            }
            if output.json {
                try output.printJSON(status)
                return
            }
            for line in ImageCacheCommand.describe(status) {
                print(line)
            }
        }
    }

    struct Move: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "move",
            abstract: "Move the image cache to a folder, or back to its default folder.",
            discussion: """
                The folder must be empty or hold only images, on an APFS volume attached to this Mac, outside iCloud \
                Drive and outside every folder a machine shares. A folder that doesn't exist yet is made. Images go to \
                another volume as copies, read back and compared, and leave where they were only once all are copied. \
                Control-C stops the move and leaves the cache where it was; moving to the same folder again goes on \
                from what was copied. The move is refused while a machine is being created or an image downloads, \
                and no machine can be created until it ends.
                """)

        @Argument(help: "The folder.", completion: .directory)
        var folder: String?

        @Flag(name: .customLong("default"), help: "Move it back to ~/Library/Caches/OSMates/Images.")
        var toDefault = false

        @OptionGroup var output: OutputOptions<ImageCacheMoveResult>

        func validate() throws {
            guard (folder == nil) == toDefault else { throw ValidationError("Name a folder, or pass --default.") }
        }

        func run() async throws {
            let service = makeService()
            let interrupt = JobInterrupt(service)
            defer { interrupt.end() }
            let request = ImageCacheMoveRequest(folder: folder.map(Self.absolute))
            let job = try await service.startJob(.moveImageCache(request))
            let status = try await follow(job, in: service, quiet: output.json, interrupt: interrupt)
            guard case .imageCacheMoved(let result) = try result(of: status) else { return }
            if output.json {
                try output.printJSON(result)
                return
            }
            print("The image cache is in \(result.status.folder).")
            if let volume = result.leftOn {
                print("Images on \(volume) stay there, as it isn't attached.")
            }
        }

        // From the current directory, ~ expanded.
        static func absolute(_ path: String) -> String {
            let expanded = (path as NSString).expandingTildeInPath
            let url = URL(filePath: expanded, directoryHint: .isDirectory, relativeTo: .currentDirectory())
            let absolute = url.standardizedFileURL.path(percentEncoded: false)
            return absolute.count > 1 && absolute.hasSuffix("/") ? String(absolute.dropLast()) : absolute
        }
    }

    static func describe(_ status: ImageCacheStatus) -> [String] {
        var lines = ["Image cache: \(status.summary)"]
        if let left = status.leftInDefault {
            lines.append(
                "\(left.formatted(.byteCount(style: .file))) is still in ~/Library/Caches/OSMates/Images. Move the "
                    + "cache to \(status.folder) again to take it along.")
        }
        if let job = status.movingJob {
            lines.append("It's moving now, as job \(job).")
        } else if let folder = status.unfinishedMove {
            lines.append("A move to \(folder) didn't finish. Move it there again to go on from what was copied.")
        }
        return lines
    }
}
