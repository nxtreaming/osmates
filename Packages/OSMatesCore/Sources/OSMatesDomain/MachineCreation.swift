import Foundation

// What a creation does now, as a step with the figures a client shows (ADR-0047).
public enum CreationStep: Codable, Hashable, Sendable, CustomStringConvertible {
    case preparing
    // Bytes of the image downloaded, an earlier attempt's part included, and the whole image's when known.
    case downloading(received: UInt64, total: UInt64?)
    case verifying
    case unpacking
    case copyingInstallationFile(copied: UInt64, total: UInt64)
    // Two macOS machines run, and its installation or set-up waits for one to stop (ADR-0104).
    case waitingForMacOS
    // The machines the edition runs at once run, and it waits for one to stop (ADR-0164).
    case waitingForMachine
    case installingMacOS(fraction: Double)
    // Windows Setup reports no progress.
    case installingWindows
    // A desktop's set-up boot, with what its console last said, nil before its first progress line (ADR-0136).
    case installingDesktop(fraction: Double?)
    // An installer's own run, which says nothing on the console before the desktop's set-up starts (ADR-0156).
    case installingLinux(installer: LinuxInstaller)
    // A template's set-up boot: cloud-init's first boot, then the seal, then off (ADR-0162).
    case settingUpTemplate
    // A macOS creation's set-up boot (ADR-0080).
    case startingMacOS
    case installingGuestAgent
    // The template for Xcode work's boot after the set-up (ADR-0179).
    case copyingXcode
    case settingUpXcode
    case downloadingSimulator
    // Another app's machine: its files read, then its disk written (ADR-0117).
    case readingMachine
    case convertingDisk(written: UInt64, total: UInt64)
    case finishing
    // The creation was cancelled, deleted or failed, and its install worker ends first (ADR-0063).
    case stopping

    public var fraction: Double? {
        switch self {
        case .downloading(let received, let total?) where total > 0: min(1, Double(received) / Double(total))
        case .copyingInstallationFile(let copied, let total) where total > 0: min(1, Double(copied) / Double(total))
        case .convertingDisk(let written, let total) where total > 0: min(1, Double(written) / Double(total))
        case .installingMacOS(let fraction): Self.clamped(fraction)
        case .installingDesktop(let fraction?): Self.clamped(fraction)
        default: nil
        }
    }

    static func gigabytes(_ bytes: UInt64) -> String {
        (Double(bytes) / 1e9).formatted(.number.precision(.fractionLength(1)).locale(Locale(identifier: "en_US_POSIX")))
    }

    // A fraction that is not a number counts as none.
    private static func clamped(_ fraction: Double) -> Double? {
        fraction.isFinite ? min(max(fraction, 0), 1) : nil
    }

    public var description: String {
        switch self {
        case .preparing: "Preparing"
        case .downloading(let received, let total?): "Downloading \(received >> 20) of \(total >> 20) MiB"
        case .downloading(let received, nil): "Downloading, \(received >> 20) MiB so far"
        case .verifying: "Verifying the image"
        case .unpacking: "Unpacking the image"
        case .copyingInstallationFile(let copied, let total):
            "Copying the installation file, \(copied >> 20) of \(total >> 20) MiB"
        case .waitingForMacOS: "Waiting for a macOS machine to stop"
        case .waitingForMachine: "Waiting for a machine to stop"
        case .installingMacOS(let fraction): "Installing macOS, \(Int((Self.clamped(fraction) ?? 0) * 100))%"
        case .installingWindows: "Installing Windows"
        case .installingDesktop(let fraction?) where Self.clamped(fraction) != nil:
            "Installing the desktop, \(Int(((Self.clamped(fraction) ?? 0) * 100).rounded()))%"
        case .installingDesktop: "Installing the desktop"
        case .installingLinux(let installer): "Installing \(installer.title)"
        case .settingUpTemplate: "Setting up the template"
        case .startingMacOS: "Starting macOS for the first time"
        case .installingGuestAgent: "Installing the guest agent"
        case .copyingXcode: "Copying Xcode"
        case .settingUpXcode: "Setting up Xcode"
        case .downloadingSimulator: "Downloading the iOS Simulator"
        case .readingMachine: "Reading the machine"
        case .convertingDisk(let written, let total):
            "Converting the disk, \(Self.gigabytes(written)) of \(Self.gigabytes(total)) GB"
        case .finishing: "Finishing"
        case .stopping: "Stopping the installation"
        }
    }

    public var isMacOSSetUp: Bool {
        switch self {
        case .startingMacOS, .installingGuestAgent, .finishing: true
        default: false
        }
    }
}

// Where a creation is, which says how it goes on after osmatesd restarts.
public enum CreationPhase: String, Codable, Hashable, Sendable, CaseIterable {
    // Downloading, verifying or unpacking an image: it resumes by itself.
    case download
    // Copying a handed file into the staging bundle: cut by a restart, it needs the file again.
    case copy
    // A worker installs the system: it goes on if the worker rejoins, and starts over on Resume.
    case install
    // The first boot of a macOS machine makes its account and installs its agent; Resume runs it again (ADR-0080).
    case setUp
    // The template for Xcode work's next boot copies Xcode in and sets it up; Resume runs it again (ADR-0179).
    case xcode

    // Goes on if the worker rejoins a restarted osmatesd (ADR-0063).
    public var hasWorker: Bool {
        self == .install || self == .setUp || self == .xcode
    }
}

public enum CreationInterruption: Codable, Hashable, Sendable, CustomStringConvertible, HostTextConvertible {
    // osmatesd stopped while it read the handed file, whose descriptor ended with it.
    case installationFileNeeded(String)
    // The worker that installed the system is gone, as after a restart of the Mac.
    case installerStopped
    // The worker of a macOS machine's set-up boot is gone (ADR-0080).
    case setUpStopped
    case failed(Explanation)

    public var text: HostText {
        switch self {
        case .installationFileNeeded(let name): "osmatesd stopped while it read \(host: name); hand it over again."
        case .installerStopped: "The installation stopped with its worker, as when the Mac restarts."
        case .setUpStopped: "The set-up stopped with its worker, as when the Mac restarts; Resume starts it again."
        case .failed(let explanation): explanation.text
        }
    }

    public var description: String {
        text.description
    }
}

public struct InstallationFileRecord: Codable, Hashable, Sendable {
    public var name: String
    public var size: UInt64

    public init(name: String, size: UInt64) {
        self.name = name
        self.size = size
    }
}

// A creation as osmatesd records it in its staging bundle, as `creation.json`, before anything is downloaded or
// copied. The request keeps no password, which the Keychain does, and no user-data, which the bundle's `user-data`
// does (ADR-0090).
public struct MachineCreation: Codable, Hashable, Sendable, Identifiable {
    // The machine's own identifier, which it keeps when it joins the library.
    public var id: VirtualMachineID
    public var request: MachineRequest
    public var startedAt: Date
    public var phase: CreationPhase
    public var installationFile: InstallationFileRecord?
    // The handed file, or an installer's ISO, is copied whole into the staging bundle.
    public var mediaStaged: Bool
    // The restore image a macOS creation installs, once it is known: a resumed download fetches the same, and the
    // library shows the version of an IPSW once it is copied.
    public var restoreImage: RestoreImage?
    // Why the creation's last run failed; it waits for Resume or Delete, also after osmatesd restarts.
    public var failure: Explanation?
    // A disk image's digest, once a checksum file gave it or a handed file was hashed: a resume fetches no checksum
    // file again, and finds a handed file's cache entry without the file (ADR-0090).
    public var imageDigest: FileDigest?
    // What a Windows creation installs, resolved once from the ISO and the Mac when it began (ADR-0115).
    public var windowsSetup: WindowsSetup?
    // What a macOS creation's set-up sets, resolved once from the request and the Mac when it began; dropped once the
    // restore image is older than macOS 27, whose Setup Assistant asks (ADR-0125).
    public var macOSLocale: MacOSLocale?
    // What a Linux creation's cloud-init sets, resolved once from the request and the Mac when it began (ADR-0165).
    public var linuxLocale: LinuxLocale?
    // What an import read of the other app's machine when it began (ADR-0117).
    public var importSurvey: ImportSurvey?

    public init(
        id: VirtualMachineID = VirtualMachineID(), request: MachineRequest, startedAt: Date = .now,
        phase: CreationPhase = .download, installationFile: InstallationFileRecord? = nil, mediaStaged: Bool = false,
        restoreImage: RestoreImage? = nil, failure: Explanation? = nil, imageDigest: FileDigest? = nil,
        windowsSetup: WindowsSetup? = nil, macOSLocale: MacOSLocale? = nil, linuxLocale: LinuxLocale? = nil,
        importSurvey: ImportSurvey? = nil
    ) {
        self.id = id
        var request = request
        request.password = nil
        request.productKey = nil
        request.userData = nil
        self.request = request
        self.startedAt = Date(timeIntervalSince1970: startedAt.timeIntervalSince1970.rounded(.down))
        self.phase = phase
        self.installationFile = installationFile
        self.mediaStaged = mediaStaged
        self.restoreImage = restoreImage
        self.failure = failure
        self.imageDigest = imageDigest
        self.windowsSetup = windowsSetup
        self.macOSLocale = macOSLocale
        self.linuxLocale = linuxLocale
        self.importSurvey = importSurvey
    }

    public var name: String { request.name }

    // osmatesd records the host name it made; a request without one takes it from its name (ADR-0235).
    public var hostName: String { request.hostName ?? HostName.base(from: request.name) }

    // What clients see: the image's URL and its checksum file's without query and fragment, where a presigned URL
    // keeps its credentials. Only the record on disk keeps them whole, to resume.
    public var forClients: MachineCreation {
        var creation = self
        creation.request.productKey = nil
        creation.request.imageURL = request.imageURL.map(ImageURL.withoutQuery)
        if case .list(let url) = request.checksum {
            creation.request.checksum = .list(ImageURL.withoutQuery(url))
        }
        return creation
    }

    // A copy that did not finish died with the descriptor it read.
    public var needsInstallationFile: Bool {
        installationFile != nil && !mediaStaged
    }

    // Why the handed file is the wrong one, while no other file is staged in its place (ADR-0104).
    public var fileRefusal: Explanation? {
        guard let failure, failure.kind == .wrongInput, request.installationFileName != nil, !mediaStaged else {
            return nil
        }
        return failure
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder.sortedPretty()
        encoder.dateEncodingStrategy = .iso8601
        var record = self
        record.request.password = nil
        record.request.productKey = nil
        record.request.userData = nil
        return try encoder.encode(record)
    }

    public static func decode(_ data: Data) throws -> MachineCreation {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(MachineCreation.self, from: data)
    }
}

public enum CreationState: Codable, Hashable, Sendable {
    case inProgress(step: CreationStep, job: JobID?)
    case interrupted(CreationInterruption)

    enum InterruptedCodingKeys: String, CodingKey { case _0 = "interruption" }
}

// A creation as clients see it.
public struct CreationStatus: Codable, Hashable, Sendable, Identifiable {
    public var creation: MachineCreation
    public var state: CreationState
    // Why the installing machine is paused, such as a full host volume, while it is; it goes on by itself (ADR-0046).
    public var pauseReason: String?

    public init(creation: MachineCreation, state: CreationState, pauseReason: String? = nil) {
        self.creation = creation
        self.state = state
        self.pauseReason = pauseReason
    }

    public var id: VirtualMachineID { creation.id }
    public var name: String { creation.name }
    public var hostName: String { creation.hostName }
}

extension CreationInterruption: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case installationFileNeeded, installerStopped, setUpStopped, failed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .installationFileNeeded: .installationFileNeeded
        case .installerStopped: .installerStopped
        case .setUpStopped: .setUpStopped
        case .failed: .failed
        }
    }
}

extension CreationInterruption {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .installationFileNeeded: self = .installationFileNeeded(try coded.value("file"))
        case .installerStopped: self = .installerStopped
        case .setUpStopped: self = .setUpStopped
        case .failed: self = .failed(try coded.value("error"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .installerStopped, .setUpStopped: try CaseEncoder.name(encodedCase, to: encoder)
        case .installationFileNeeded(let file):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(file, "file")
        case .failed(let error):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(error, "error")
        }
    }
}

extension CreationState: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case inProgress, interrupted
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .inProgress: .inProgress
        case .interrupted: .interrupted
        }
    }
}

extension CreationStep: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case preparing, downloading, verifying, unpacking, copyingInstallationFile, waitingForMacOS, waitingForMachine
        case installingMacOS
        case installingWindows, installingDesktop, installingLinux, settingUpTemplate, startingMacOS,
            installingGuestAgent
        case copyingXcode, settingUpXcode, downloadingSimulator
        case readingMachine, convertingDisk, finishing, stopping
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .preparing: .preparing
        case .downloading: .downloading
        case .verifying: .verifying
        case .unpacking: .unpacking
        case .copyingInstallationFile: .copyingInstallationFile
        case .waitingForMacOS: .waitingForMacOS
        case .waitingForMachine: .waitingForMachine
        case .installingMacOS: .installingMacOS
        case .installingWindows: .installingWindows
        case .installingDesktop: .installingDesktop
        case .installingLinux: .installingLinux
        case .settingUpTemplate: .settingUpTemplate
        case .startingMacOS: .startingMacOS
        case .installingGuestAgent: .installingGuestAgent
        case .copyingXcode: .copyingXcode
        case .settingUpXcode: .settingUpXcode
        case .downloadingSimulator: .downloadingSimulator
        case .readingMachine: .readingMachine
        case .convertingDisk: .convertingDisk
        case .finishing: .finishing
        case .stopping: .stopping
        }
    }
}

extension CreationStep {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .preparing: self = .preparing
        case .downloading:
            self = .downloading(received: try coded.value("received"), total: try coded.optional("total"))
        case .verifying: self = .verifying
        case .unpacking: self = .unpacking
        case .copyingInstallationFile:
            self = .copyingInstallationFile(copied: try coded.value("copied"), total: try coded.value("total"))
        case .waitingForMacOS: self = .waitingForMacOS
        case .waitingForMachine: self = .waitingForMachine
        case .installingMacOS: self = .installingMacOS(fraction: try coded.value("fraction"))
        case .installingWindows: self = .installingWindows
        case .installingDesktop: self = .installingDesktop(fraction: try coded.optional("fraction"))
        case .installingLinux: self = .installingLinux(installer: try coded.value("installer"))
        case .settingUpTemplate: self = .settingUpTemplate
        case .startingMacOS: self = .startingMacOS
        case .installingGuestAgent: self = .installingGuestAgent
        case .copyingXcode: self = .copyingXcode
        case .settingUpXcode: self = .settingUpXcode
        case .downloadingSimulator: self = .downloadingSimulator
        case .readingMachine: self = .readingMachine
        case .convertingDisk:
            self = .convertingDisk(written: try coded.value("written"), total: try coded.value("total"))
        case .finishing: self = .finishing
        case .stopping: self = .stopping
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .preparing, .verifying, .unpacking, .waitingForMacOS, .waitingForMachine, .installingWindows,
            .settingUpTemplate, .startingMacOS, .installingGuestAgent, .copyingXcode, .settingUpXcode,
            .downloadingSimulator, .readingMachine, .finishing, .stopping:
            try CaseEncoder.name(encodedCase, to: encoder)
        case .downloading(let received, let total):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(received, "received")
            try values.encodeIfPresent(total, "total")
        case .copyingInstallationFile(let copied, let total):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(copied, "copied")
            try values.encode(total, "total")
        case .installingMacOS(let fraction):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(fraction, "fraction")
        case .installingDesktop(let fraction):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encodeIfPresent(fraction, "fraction")
        case .installingLinux(let installer):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(installer, "installer")
        case .convertingDisk(let written, let total):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(written, "written")
            try values.encode(total, "total")
        }
    }
}
