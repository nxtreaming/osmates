import Foundation
import OSMatesDomain
import Testing

// What a registry's manifest and config give is checked whole before anything is written: a registry is untrusted
// (ADR-0186).
@Suite struct MachineImageLayoutTests {
    static let size: UInt64 = 8 << 30
    static let chunk: UInt64 = 1 << 20
    static let reference = "ghcr.io/acme/base:1.0"

    static func machine() -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: "base", cpuCount: 2, memorySize: 2 << 30, diskSize: size,
            network: .nat(macAddress: .randomLocallyAdministered()), account: GuestAccount(user: "me"),
            shares: [SharedFolder(name: "projects", folder: URL(filePath: "/Users/me/Projects"))], forwards: [],
            startsAtLogin: true, templateSince: Date(timeIntervalSince1970: 1_790_000_000))
        machine.keepsMacAwake = true
        return machine
    }

    static func config(
        _ machine: MachineConfiguration = machine(),
        files: [MachineImageFile] = [MachineImageFile(path: "disk.img", size: size)], chunkSize: UInt64 = chunk
    ) throws -> Data {
        try MachineImageConfig(machine: machine.forImage(), files: files, chunkSize: chunkSize).encoded()
    }

    static func layer(_ path: String, at offset: UInt64, length: UInt64 = chunk, byte: UInt8 = 1) -> OCIDescriptor {
        MachineImageChunk(
            path: path, offset: offset, length: length,
            digest: OCIDigest.of(Data(repeating: byte, count: Int(length)))
        ).descriptor
    }

    static func manifest(config: Data, layers: [OCIDescriptor]) -> OCIManifest {
        OCIManifest(
            artifactType: MachineImageFormat.artifactType,
            config: OCIDescriptor(
                mediaType: MachineImageFormat.configMediaType, digest: OCIDigest.of(config),
                size: UInt64(config.count)),
            layers: layers)
    }

    func refusal(_ manifest: OCIManifest, _ config: Data) -> ImageTransferProblem? {
        do {
            _ = try MachineImageLayout(manifest: manifest, config: config, reference: Self.reference)
            return nil
        } catch {
            return error
        }
    }

    @Test func readsTheChunksInTheFilesOrder() throws {
        let files = [
            MachineImageFile(path: "disk.img", size: Self.size), MachineImageFile(path: "nvram.bin", size: 3 << 20),
        ]
        let config = try Self.config(files: files)
        let manifest = Self.manifest(
            config: config,
            layers: [
                Self.layer("nvram.bin", at: 2 << 20), Self.layer("disk.img", at: 5 << 20),
                Self.layer("disk.img", at: 0),
            ])
        let layout = try MachineImageLayout(manifest: manifest, config: config, reference: Self.reference)
        #expect(layout.chunks.map(\.path) == ["disk.img", "disk.img", "nvram.bin"])
        #expect(layout.chunks.map(\.offset) == [0, 5 << 20, 2 << 20])
        #expect(layout.bytes == 3 << 20)
        #expect(layout.config.files == files)
    }

    @Test func theImageCarriesNothingOfThePersonsOrThisMacs() throws {
        let config = try MachineImageConfig.decode(try Self.config())
        #expect(config.machine.shares.isEmpty)
        #expect(config.machine.forwards == nil && config.machine.startsAtLogin == nil)
        #expect(config.machine.keepsMacAwake == nil && config.machine.pulledFrom == nil)
        let reference = try RegistryReference(parsing: Self.reference)
        let digest = OCIDigest.of(Data("manifest".utf8))
        let template = config.machine.pulledTemplate(
            named: MachineNames(name: "Web Base", hostName: "web"), from: reference, digest: digest,
            at: Date(timeIntervalSince1970: 1_800_000_000.7))
        #expect(template.name == "Web Base" && template.hostName == "web" && template.id != Self.machine().id)
        #expect(template.network?.macAddress != Self.machine().network?.macAddress)
        #expect(template.templateSince == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(template.pulledFrom?.reference == Self.reference && template.pulledFrom?.digest == digest.description)
        try template.validate()
    }

    // The Mac's camera is named by this Mac, and a pulled template starts with the camera and the key off.
    @Test func theImageCarriesNoCameraOrSecurityKey() throws {
        var machine = Self.machine()
        machine.camera = CameraSettings(on: true, device: "Alice’s iPhone Camera")
        machine.securityKey = true
        let config = try MachineImageConfig.decode(try Self.config(machine))
        #expect(config.machine.camera == nil && config.machine.securityKey == nil)
        let template = config.machine.pulledTemplate(
            named: MachineNames(name: "web", hostName: "web"), from: try RegistryReference(parsing: Self.reference),
            digest: OCIDigest.of(Data("m".utf8)), at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(template.camera == nil && template.securityKey == nil)
    }

    // The USB devices are this Mac's, by vendor, product and serial number (ADR-0191), whoever wrote the image.
    @Test func theImageCarriesNoUSBDevices() throws {
        var machine = Self.machine()
        machine.usbDevices = [USBDeviceKey(vendorID: 0x1050, productID: 0x0407, serial: "0012", name: "Key")]
        #expect(machine.forImage().usbDevices == nil)
        let template = machine.pulledTemplate(
            named: MachineNames(name: "web", hostName: "web"), from: try RegistryReference(parsing: Self.reference),
            digest: OCIDigest.of(Data("m".utf8)), at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(template.usbDevices == nil)
    }

    @Test func aManifestPushedTwiceIsTheSame() throws {
        let config = try Self.config()
        let layout = MachineImageLayout(
            config: try MachineImageConfig.decode(config),
            chunks: [MachineImageChunk(path: "disk.img", offset: 0, length: Self.chunk, digest: OCIDigest.of(config))])
        let descriptor = OCIDescriptor(
            mediaType: MachineImageFormat.configMediaType, digest: OCIDigest.of(config), size: UInt64(config.count))
        let created = Date(timeIntervalSince1970: 1_790_000_000)
        let first = try layout.manifest(config: descriptor, created: created).encoded()
        #expect(try layout.manifest(config: descriptor, created: created).encoded() == first)
        let decoded = try OCIManifest.decode(first)
        #expect(decoded.artifactType == MachineImageFormat.artifactType)
        #expect(decoded.mediaType == OCIMediaType.imageManifest && decoded.schemaVersion == 2)
        #expect(decoded.layers.first?.annotations?["org.opencontainers.image.title"] == "disk.img")
    }

    @Test func refusesWhatIsNotAMachine() throws {
        let config = try Self.config()
        var other = Self.manifest(config: config, layers: [])
        other.config.mediaType = "application/vnd.oci.image.config.v1+json"
        #expect(refusal(other, config).map(Self.isNotAMachine) == true)
        other = Self.manifest(config: config, layers: [])
        other.artifactType = "application/vnd.example+type"
        #expect(refusal(other, config).map(Self.isNotAMachine) == true)
        other = Self.manifest(config: config, layers: [])
        other.schemaVersion = 1
        #expect(refusal(other, config).map(Self.isNotAMachine) == true)
        other = Self.manifest(config: config, layers: [])
        other.mediaType = OCIMediaType.imageIndex
        #expect(refusal(other, config).map(Self.isNotAMachine) == true)
    }

    @Test func aConfigThatIsNotItsDigestsBytesIsRefused() throws {
        let config = try Self.config()
        let manifest = Self.manifest(config: config, layers: [])
        var changed = config
        changed[changed.startIndex] = UInt8(ascii: " ")
        #expect(
            refusal(manifest, changed)
                == .digestMismatch(reference: Self.reference, digest: manifest.config.digest.description))
        #expect(refusal(manifest, config + Data(" ".utf8)).map(Self.isNotAMachine) == true)
    }

    @Test func refusesFilesAMachineDoesNotCarry() throws {
        for path in [
            "../disk.img", "ssh/id_ed25519", "config.json", "tpm/../../x", "tpm/.hidden", "disk-99.img", "/etc/x",
        ] {
            let config = try Self.config(
                files: [MachineImageFile(path: "disk.img", size: Self.size), MachineImageFile(path: path, size: 1)])
            #expect(
                refusal(Self.manifest(config: config, layers: []), config).map(Self.isNotAMachine) == true, "\(path)")
        }
        let tpm = try Self.config(
            files: [
                MachineImageFile(path: "disk.img", size: Self.size),
                MachineImageFile(path: "tpm/tpm2-00.permall", size: 1),
            ])
        #expect(refusal(Self.manifest(config: tpm, layers: []), tpm) == nil)
    }

    // An earlier release's image carries its template's TPM state, which a pull leaves out (ADR-0260 point 17).
    @Test func aPullLeavesTheTPMStateOut() throws {
        let config = try Self.config(
            files: [
                MachineImageFile(path: "disk.img", size: Self.size),
                MachineImageFile(path: "tpm/tpm2-00.permall", size: 1),
            ])
        let layer = OCIDescriptor(
            mediaType: MachineImageFormat.chunkMediaType, digest: OCIDigest.of(Data([1])), size: 1,
            annotations: [
                MachineImageFormat.titleAnnotation: "tpm/tpm2-00.permall", MachineImageFormat.offsetAnnotation: "0",
            ])

        let layout = try MachineImageLayout(
            manifest: Self.manifest(config: config, layers: [layer]), config: config, reference: Self.reference)

        #expect(layout.config.files.map(\.path) == ["disk.img"])
        #expect(layout.chunks.isEmpty)
    }

    @Test func refusesSizesTheSettingsDoNotGive() throws {
        let small = try Self.config(files: [MachineImageFile(path: "disk.img", size: Self.size - 512)])
        #expect(refusal(Self.manifest(config: small, layers: []), small).map(Self.isNotAMachine) == true)
        let twice = try Self.config(
            files: [
                MachineImageFile(path: "disk.img", size: Self.size),
                MachineImageFile(path: "disk.img", size: Self.size),
            ])
        #expect(refusal(Self.manifest(config: twice, layers: []), twice).map(Self.isNotAMachine) == true)
        let large = try Self.config(
            files: [
                MachineImageFile(path: "disk.img", size: Self.size), MachineImageFile(path: "clock", size: 1 << 20),
            ])
        #expect(refusal(Self.manifest(config: large, layers: []), large).map(Self.isNotAMachine) == true)
        let odd = try Self.config(chunkSize: (1 << 20) + 1)
        #expect(refusal(Self.manifest(config: odd, layers: []), odd).map(Self.isNotAMachine) == true)
        let notListed = try Self.config(
            files: [
                MachineImageFile(path: "disk.img", size: Self.size),
                MachineImageFile(path: "disk-2.img", size: 1 << 30),
            ])
        #expect(refusal(Self.manifest(config: notListed, layers: []), notListed).map(Self.isNotAMachine) == true)
    }

    @Test func aMacOSImageNeedsItsPlatformFiles() throws {
        var mac = Self.machine()
        mac.operatingSystem = .macOS
        mac.network = nil
        let config = try Self.config(mac)
        #expect(refusal(Self.manifest(config: config, layers: []), config).map(Self.isNotAMachine) == true)
    }

    @Test func refusesLayersThatAreNotRangesOfItsFiles() throws {
        let config = try Self.config()
        let cases: [OCIDescriptor] = [
            Self.layer("nvram.bin", at: 0),
            Self.layer("disk.img", at: 3),
            Self.layer("disk.img", at: Self.size),
            Self.layer("disk.img", at: 0, length: Self.chunk - 1),
            OCIDescriptor(mediaType: "application/octet-stream", digest: OCIDigest.of(Data()), size: Self.chunk),
            OCIDescriptor(
                mediaType: MachineImageFormat.chunkMediaType, digest: OCIDigest.of(Data()), size: Self.chunk,
                annotations: [
                    MachineImageFormat.titleAnnotation: "disk.img", MachineImageFormat.offsetAnnotation: "-0",
                ]),
        ]
        for layer in cases {
            #expect(
                refusal(Self.manifest(config: config, layers: [layer]), config).map(Self.isNotAMachine) == true,
                "\(layer)")
        }
        let twice = [Self.layer("disk.img", at: 0), Self.layer("disk.img", at: 0, byte: 2)]
        #expect(refusal(Self.manifest(config: config, layers: twice), config).map(Self.isNotAMachine) == true)
    }

    @Test func aFilesLastRangeIsShort() throws {
        let files = [MachineImageFile(path: "disk.img", size: Self.size), MachineImageFile(path: "clock", size: 12)]
        let config = try Self.config(files: files)
        let manifest = Self.manifest(config: config, layers: [Self.layer("clock", at: 0, length: 12)])
        #expect(refusal(manifest, config) == nil)
        #expect(
            MachineImageFormat.ranges(ofSize: (2 << 20) + 5, chunkSize: 1 << 20).map(\.length) == [1 << 20, 1 << 20, 5])
    }

    static func isNotAMachine(_ problem: ImageTransferProblem) -> Bool {
        if case .notAMachineImage(let reference, _) = problem { return reference == Self.reference }
        return false
    }
}
