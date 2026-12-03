import Foundation

// Why a handed Windows file cannot install Windows, as OSMates finds before its copy (ADR-0115) or after it (ADR-0104).
public enum WindowsMediaProblem: Codable, Hashable, Sendable {
    // No UDF volume: macOS mounts none from the copy, and the reader finds no recognition sequence before it.
    case notUDF
    // A UDF volume OSMates cannot read.
    case damagedVolume(UDFProblem)
    // No sources/install.wim or sources/install.esd.
    case noWindowsImage
    // An install.swm, or a WIM that is one part of several.
    case splitImage
    case unreadableImageList(WindowsImageListProblem)
    // An image list for another processor, with whether it holds Enterprise's evaluation.
    case architecture(Int, evaluation: Bool)
    // Builds older than WindowsInstallation.minimumBuild, the newest it holds.
    case build(Int)
    // Arm64 images of a recent build, but none of a client edition OSMates names.
    case noClientEdition
    // Windows Server alone, for the processor its first image gives, with whether it is an evaluation (ADR-0207).
    case windowsServer(Int, evaluation: Bool)
    // A file handed again on resume without the image of the edition the creation installs, in its language.
    case lacksEdition(String, language: String)
    // A file or folder Setup boots from, by its path on the disc.
    case missingSetupFile(String)
    // The firmware's status, as an ISO for x64 PCs gives; empty when it gave none (ADR-0051).
    case setupDidNotStart(String)

    // Without a creation, the file was refused before anything was recorded, and there is nothing to resume.
    public func explanation(file: String, creation: String?) -> Explanation {
        let problem =
            switch self {
            case .notUDF:
                "\(file) is not Microsoft's ISO image of Windows: it has no UDF volume."
            case .damagedVolume(let problem):
                "\(file) cannot be read as Microsoft's ISO image of Windows: \(problem.words)."
            case .noWindowsImage:
                "\(file) is not Microsoft's ISO image of Windows: it has no sources\\install.wim or install.esd."
            case .splitImage:
                "\(file) holds Windows split into several files (install.swm), which OSMates does not read: it reads "
                    + "one install.wim or install.esd."
            case .unreadableImageList(let problem):
                "\(file) cannot be read as Microsoft's ISO image of Windows: \(problem.words)."
            case .architecture(let architecture, true):
                "\(file) is Windows 11 Enterprise's evaluation for \(Self.processor(architecture)) PCs; Microsoft "
                    + "publishes the evaluation for x64 only, and a Mac runs Windows for Arm."
            case .architecture(let architecture, false):
                "\(file) is Windows for \(Self.processor(architecture)) PCs; a Mac runs Windows for Arm."
            case .build(let build):
                "\(file) holds Windows of build \(build), older than build \(WindowsInstallation.minimumBuild) "
                    + "(Windows 11 24H2), the oldest OSMates installs."
            case .noClientEdition:
                "\(file) holds no edition of Windows 11 OSMates installs: Home, Pro, Pro for Workstations, Education "
                    + "or Enterprise."
            case .windowsServer(WindowsImage.arm64, _):
                "\(file) is Windows Server for Arm. OSMates installs Windows Server once Microsoft publishes it for "
                    + "Arm, and Windows 11 until then."
            case .windowsServer(let architecture, let evaluation):
                "\(file) is Windows Server\(evaluation ? "'s evaluation" : "") for \(Self.processor(architecture)) "
                    + "PCs. Microsoft publishes Windows Server for x64 only, and a Mac runs Windows for Arm."
            case .lacksEdition(let edition, let language):
                "\(file) holds no \(WindowsEdition.name(of: edition)) image in \(language), which this creation installs."
            case .missingSetupFile(let path):
                "\(file) is not Microsoft's ISO image of Windows 11 for Arm: it has no \(path), which Setup starts from."
            case .setupDidNotStart(let status) where status.isEmpty:
                "The firmware could not start Windows Setup from \(file). An ISO for x64 PCs fails this way."
            case .setupDidNotStart(let status):
                "The firmware could not start Windows Setup from \(file) (\(status)). An ISO for x64 PCs fails this way."
            }
        guard let creation else {
            return Explanation(
                problem: problem, suggestion: "Download Windows 11 (multi-edition ISO for Arm64) from Microsoft.",
                actions: [.openPage(.windowsArm64Download)], kind: .wrongInput)
        }
        return Explanation(
            problem: problem,
            suggestion: "Download Windows 11 (multi-edition ISO for Arm64) from Microsoft, then resume with it.",
            actions: [.openPage(.windowsArm64Download), .resumeCreation(name: creation, file: .iso)], kind: .wrongInput)
    }

    // False for media with no Windows Setup at all (ADR-0122).
    public var holdsWindows: Bool {
        switch self {
        case .notUDF, .noWindowsImage: false
        case .damagedVolume, .splitImage, .unreadableImageList, .architecture, .build, .noClientEdition, .windowsServer,
            .lacksEdition, .missingSetupFile, .setupDidNotStart:
            true
        }
    }

    var isTheReaders: Bool {
        switch self {
        case .notUDF, .damagedVolume, .noWindowsImage, .splitImage, .unreadableImageList, .noClientEdition: true
        case .architecture(let architecture, _), .windowsServer(let architecture, _):
            (0...0xFFFF).contains(architecture)
        case .build(let build): (0...999_999_999).contains(build)
        case .lacksEdition, .missingSetupFile, .setupDidNotStart: false
        }
    }

    private static func processor(_ architecture: Int) -> String {
        switch architecture {
        case 0: "x86"
        case 5: "32-bit Arm"
        case 9: "x64"
        default: "other"
        }
    }
}

// An adapter throws it, which the library words with the creation and its file.
extension WindowsMediaProblem: Error {}

// What a Windows ISO holds, read through its descriptor before anything is copied (ADR-0115).
public struct WindowsMedia: Codable, Hashable, Sendable {
    public enum ImageFile: String, Codable, Hashable, Sendable {
        case wim = "install.wim"
        case esd = "install.esd"
    }

    public var imageFile: ImageFile
    public var images: [WindowsImage]

    public init(imageFile: ImageFile, images: [WindowsImage]) {
        self.imageFile = imageFile
        self.images = images
    }

    public var installable: [WindowsImage] {
        images.filter(\.isInstallable)
    }

    // The newest installable build, as BUILD.SPBUILD.
    public var version: String? {
        installable.max { ($0.build, $0.revision ?? 0) < ($1.build, $1.revision ?? 0) }?.version
    }

    // Every language an installable image holds, in the order the list gives them.
    public var languages: [String] {
        var seen: [String] = []
        for image in installable {
            for language in image.languages
            where !seen.contains(where: { $0.caseInsensitiveCompare(language) == .orderedSame }) {
                seen.append(language)
            }
        }
        return seen
    }

    // Reads the UDF volume, its sources\install.wim or install.esd, and the image list: a few dozen reads.
    public static func read(size: UInt64, read: @escaping UDFVolume.Read) throws(WindowsMediaProblem) -> WindowsMedia {
        do {
            let volume = try UDFVolume(size: size, read: read)
            var found: (UDFFile, ImageFile)?
            for kind in [ImageFile.wim, .esd] {
                if let file = try volume.file(at: ["sources", kind.rawValue]) {
                    found = (file, kind)
                    break
                }
            }
            guard let (file, kind) = found else {
                throw try volume.file(at: ["sources", "install.swm"]) != nil
                    ? WindowsMediaProblem.splitImage : .noWindowsImage
            }
            let range = try WindowsImageFile.header(
                try file.read(at: 0, count: WindowsImageFile.headerSize), fileSize: file.size)
            let list = try file.read(at: range.lowerBound, count: Int(range.count))
            guard UInt64(list.count) == UInt64(range.count) else {
                throw WindowsMediaProblem.unreadableImageList(.header)
            }
            let media = WindowsMedia(imageFile: kind, images: try WindowsImageFile.images(fromList: list))
            try media.check()
            return media
        } catch let error as UDFError {
            switch error {
            case .notUDF: throw .notUDF
            case .unreadable(let problem): throw .damagedVolume(problem)
            }
        } catch let problem as WindowsMediaProblem {
            throw problem
        } catch {
            throw .unreadableImageList(.malformed)
        }
    }

    // Media with nothing OSMates installs says why: Windows Server first, then the processor, the build and the
    // edition.
    public func check() throws(WindowsMediaProblem) {
        guard installable.isEmpty else { return }
        if let first = images.first, images.allSatisfy(\.isServer) {
            // Microsoft's evaluation edition IDs include Eval, as ServerDatacenterEval does.
            let evaluation = images.contains { $0.editionID.lowercased().contains("eval") }
            throw .windowsServer(first.architecture, evaluation: evaluation)
        }
        let arm64 = images.filter { $0.architecture == WindowsImage.arm64 }
        guard !arm64.isEmpty else {
            let evaluation = images.contains { WindowsEdition.isEvaluation($0.editionID) }
            throw .architecture(images.first?.architecture ?? 0, evaluation: evaluation)
        }
        let recent = arm64.filter { $0.build >= WindowsInstallation.minimumBuild }
        guard !recent.isEmpty else { throw .build(arm64.map(\.build).max() ?? 0) }
        throw .noClientEdition
    }

    private enum CodingKeys: String, CodingKey {
        case imageFile, images
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        imageFile = try container.decode(ImageFile.self, forKey: .imageFile)
        images = try container.decode([WindowsImage].self, forKey: .images)
        guard images.count <= WindowsImageFile.maximumImages else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "too many images"))
        }
    }
}

// The reader child's one line: what the media holds, or why it cannot install Windows.
public enum WindowsMediaReading: Codable, Hashable, Sendable {
    case media(WindowsMedia)
    case unsuitable(WindowsMediaProblem)

    public static func read(size: UInt64, read: @escaping UDFVolume.Read) -> WindowsMediaReading {
        do {
            return .media(try WindowsMedia.read(size: size, read: read))
        } catch {
            return .unsuitable(error)
        }
    }

    public var media: WindowsMedia? {
        if case .media(let media) = self { media } else { nil }
    }

    private enum Line: Decodable {
        case media(WindowsMedia)
        case unsuitable(WindowsMediaProblem)
    }

    // The child's line is checked again: a reason only the reader finds, and none that carries text.
    public init(from decoder: any Decoder) throws {
        switch try Line(from: decoder) {
        case .media(let media):
            self = .media(media)
        case .unsuitable(let problem) where problem.isTheReaders:
            self = .unsuitable(problem)
        case .unsuitable:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "not a reason the reader gives")
            )
        }
    }

    public func result() throws(WindowsMediaProblem) -> WindowsMedia {
        switch self {
        case .media(let media):
            try media.check()
            return media
        case .unsuitable(let problem):
            throw problem
        }
    }
}
