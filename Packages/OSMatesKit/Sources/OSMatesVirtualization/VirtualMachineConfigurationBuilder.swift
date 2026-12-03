import DiskImageKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Virtualization

struct VirtualMachineConfigurationBuilder {
    var macGuestTools: URL?
    // Throws where Rosetta is not available, which osmatesd checks before the start (ADR-0134).
    var rosettaShare: () throws -> VZDirectoryShare = { try VZLinuxRosettaDirectoryShare() }
    var nestedVirtualization: any NestedVirtualizationSupport = FrameworkNestedVirtualization()

    // `console` is the write end of the pipe the worker drains into the console log (ADR-0073); nil makes no console.
    // `consoleInput` is the read end of the pipe a console sign-in types into (ADR-0156).
    // A test's control row attaches the disks with `diskCaching`; nil caches them. A measurement's `rootDiskImage`, opened
    // through DiskImageKit, takes the root disk's place (ADR-0124). `discs` are the clones of the discs a cold start puts
    // in its drives, by drive from 0 (ADR-0152). `accelerated` is a Linux display's accelerated GPU, in place of the
    // framework's.
    func makeConfiguration(
        for spec: VirtualMachineSpec,
        networkAttachment: VZNetworkDeviceAttachment?,
        console: FileHandle?,
        consoleInput: FileHandle? = nil,
        diskCaching: VZDiskImageCachingMode? = nil,
        rootDiskImage: URL? = nil,
        discs: [Int: URL] = [:],
        accelerated: (any AcceleratedDisplay)? = nil
    ) throws -> VZVirtualMachineConfiguration {
        let configuration = try assemble(
            for: spec, networkAttachment: networkAttachment, console: console, consoleInput: consoleInput,
            diskCaching: diskCaching, rootDiskImage: rootDiskImage, discs: discs)
        if let accelerated, spec.display != nil {
            accelerated.replaceDisplay(of: configuration)
        }
        do {
            try configuration.validate()
        } catch {
            throw VirtualizationError.configurationRejected(error.localizedDescription)
        }
        return configuration
    }

    // The accelerated GPU is the guest's only one, so its compositor has one GPU to choose. The framework's view hands
    // no input to the framework's keyboard and pointer without its display, so the guest agent makes the machine's
    // (ADR-0175).
    @available(macOS 27.0, *)
    static func accelerate(_ configuration: VZVirtualMachineConfiguration, with gpu: VZCustomVirtioDeviceConfiguration)
    {
        configuration.graphicsDevices = []
        configuration.keyboards = []
        configuration.pointingDevices = []
        configuration.customVirtioDevices = [gpu]
    }

    // The configuration before the framework checks it, which needs the virtualization entitlement.
    func assemble(
        for spec: VirtualMachineSpec,
        networkAttachment: VZNetworkDeviceAttachment?,
        console: FileHandle? = nil,
        consoleInput: FileHandle? = nil,
        diskCaching: VZDiskImageCachingMode? = nil,
        rootDiskImage: URL? = nil,
        discs: [Int: URL] = [:]
    ) throws -> VZVirtualMachineConfiguration {
        let configuration = VZVirtualMachineConfiguration()
        // The framework's own name for the machine, in Apple's logs.
        if #available(macOS 27.0, *) {
            configuration.label = spec.name
        }
        configuration.cpuCount = spec.cpuCount
        configuration.memorySize = spec.memorySize
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        switch spec.boot {
        case .linuxKernel(let boot):
            configuration.platform = try makePlatform(for: spec)
            let bootLoader = VZLinuxBootLoader(kernelURL: boot.kernel)
            bootLoader.initialRamdiskURL = boot.initialRamdisk
            bootLoader.commandLine = boot.commandLine
            configuration.bootLoader = bootLoader
        case .uefi(let boot):
            configuration.platform = try makePlatform(for: spec)
            let bootLoader = VZEFIBootLoader()
            bootLoader.variableStore = try makeVariableStore(at: boot.variableStore)
            configuration.bootLoader = bootLoader
        case .macOS(let boot):
            guard spec.nestedVirtualization != true else { throw NestedVirtualizationError.notOnMacOS }
            configuration.platform = try makeMacPlatform(boot, for: spec)
            configuration.bootLoader = VZMacOSBootLoader()
        case .firmware:
            throw VirtualizationError.configurationRejected("firmware machines run on the OSMates engine")
        }
        configuration.storageDevices = try spec.disks.enumerated().map { index, disk in
            try makeDisk(disk, caching: diskCaching ?? .cached, image: index == 0 ? rootDiskImage : nil)
        }
        configuration.usbControllers = try usbControllers(for: spec, discs: discs)

        if let network = spec.network, let networkAttachment {
            guard let macAddress = VZMACAddress(string: network.macAddress.description) else {
                throw VirtualizationError.invalidMACAddress(network.macAddress)
            }
            let device = VZVirtioNetworkDeviceConfiguration()
            device.macAddress = macAddress
            device.attachment = networkAttachment
            configuration.networkDevices = [device]
        }

        if let display = spec.display, case .macOS = spec.boot {
            let graphics = VZMacGraphicsDeviceConfiguration()
            graphics.displays = [
                VZMacGraphicsDisplayConfiguration(
                    widthInPixels: display.width, heightInPixels: display.height,
                    pixelsPerInch: display.macPixelsPerInch)
            ]
            configuration.graphicsDevices = [graphics]
            configuration.keyboards = [VZMacKeyboardConfiguration()]
            configuration.pointingDevices = [VZMacTrackpadConfiguration()]
        } else if let display = spec.display {
            // The framework's 2D GPU, which an accelerated GPU replaces where this Mac has one (ADR-0221).
            let graphics = VZVirtioGraphicsDeviceConfiguration()
            graphics.scanouts = [
                VZVirtioGraphicsScanoutConfiguration(widthInPixels: display.width, heightInPixels: display.height)
            ]
            configuration.graphicsDevices = [graphics]
            configuration.keyboards = [VZUSBKeyboardConfiguration()]
            configuration.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        }

        configuration.directorySharingDevices = try directorySharingDevices(for: spec)

        configuration.audioDevices = audioDevices(for: spec)

        // The channel to the guest agent (ADR-0016).
        configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        if let console {
            let port = VZVirtioConsoleDeviceSerialPortConfiguration()
            port.attachment = VZFileHandleSerialPortAttachment(
                fileHandleForReading: consoleInput, fileHandleForWriting: console)
            configuration.serialPorts = [port]
        }
        return configuration
    }

    // Cold starts include discs in the xHCI controller. Restores attach them before the guest runs because the
    // framework refuses a saved device in the configuration after a run detached one (ADR-0152). Passthrough devices
    // always go on once the machine runs, as they come and go with the Mac's (ADR-0191).
    func usbControllers(for spec: VirtualMachineSpec, discs: [Int: URL]) throws -> [VZUSBControllerConfiguration] {
        guard spec.hasFrameworkUSBController else { return [] }
        let controller = VZXHCIControllerConfiguration()
        if spec.savedState == nil {
            controller.usbDevices = try discs.sorted { $0.key < $1.key }.map { index, clone in
                try Self.discDevice(clone, uuid: Self.discUUID(of: spec.id, drive: index))
            }
        }
        return [controller]
    }

    // Each drive's device keeps its UUID from run to run, named after the machine as the engine names its devices.
    static func discUUID(of machine: VirtualMachineID, drive index: Int) -> UUID {
        MachineIdentity(machine: machine).uuid(of: "optical/\(index)")
    }

    // Use the same caching and synchronization for discs as for read-only disks to protect guest memory (ADR-0073).
    static func discAttachment(_ clone: URL) throws -> VZDiskImageStorageDeviceAttachment {
        do {
            return try VZDiskImageStorageDeviceAttachment(
                url: clone, readOnly: true, cachingMode: .cached, synchronizationMode: .full)
        } catch {
            throw VirtualizationError.diskUnavailable(clone.path, error.localizedDescription)
        }
    }

    static func discDevice(_ clone: URL, uuid: UUID) throws -> VZUSBMassStorageDeviceConfiguration {
        let device = VZUSBMassStorageDeviceConfiguration(attachment: try discAttachment(clone))
        device.uuid = uuid
        return device
    }

    // The framework puts a USB keyboard or pointer on a USB controller of its own, and fails to restore, with "invalid
    // argument", the saved memory of a Linux guest that left a controller without a driver (ADR-0079), the discs' one
    // too (ADR-0152).
    static func savedMemoryNeedsUSBDriver(_ configuration: VZVirtualMachineConfiguration) -> Bool {
        guard configuration.platform is VZGenericPlatformConfiguration else { return false }
        return !configuration.usbControllers.isEmpty
            || configuration.keyboards.contains { $0 is VZUSBKeyboardConfiguration }
            || configuration.pointingDevices.contains { $0 is VZUSBScreenCoordinatePointingDeviceConfiguration }
    }

    // A macOS guest's tools, while its agent has yet to answer (ADR-0093 point 13), the shares' device, whose shares
    // the worker sets on the running machine so that the configuration never depends on them (ADR-0082), and last, so
    // that the others keep their PCI slots, Rosetta for Linux without caching options (ADR-0134).
    func directorySharingDevices(for spec: VirtualMachineSpec) throws -> [VZDirectorySharingDeviceConfiguration] {
        var devices: [VZDirectorySharingDeviceConfiguration] = []
        if spec.display != nil, case .macOS = spec.boot, spec.guestTools != false, let macGuestTools {
            // macOS mounts a share with this tag at /Volumes/My Shared Files by itself.
            let tools = VZVirtioFileSystemDeviceConfiguration(
                tag: VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
            tools.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: macGuestTools, readOnly: true))
            devices.append(tools)
        }
        let shares = VZVirtioFileSystemDeviceConfiguration(tag: SharedFolder.tag)
        shares.share = VZMultipleDirectoryShare()
        devices.append(shares)
        if spec.rosetta == true {
            let rosetta = VZVirtioFileSystemDeviceConfiguration(tag: RosettaShare.tag)
            do {
                rosetta.share = try rosettaShare()
            } catch {
                throw VirtualizationError.rosettaUnavailable(error.localizedDescription)
            }
            devices.append(rosetta)
        }
        return devices
    }

    // Linux sound servers open a card's first PCM only, so each stream gets its own device there (ADR-0144).
    func audioDevices(for spec: VirtualMachineSpec) -> [VZAudioDeviceConfiguration] {
        guard spec.takesSound else { return [] }
        let sound = spec.frameworkSound ?? .silent
        guard spec.guestSystem == .linux else {
            return [Self.device([Self.inputStream(for: sound), Self.outputStream(for: sound)])]
        }
        return [Self.device([Self.outputStream(for: sound)]), Self.device([Self.inputStream(for: sound)])]
    }

    private static func device(_ streams: [VZVirtioSoundDeviceStreamConfiguration]) -> VZVirtioSoundDeviceConfiguration
    {
        let device = VZVirtioSoundDeviceConfiguration()
        device.streams = streams
        return device
    }

    private static func inputStream(for sound: FrameworkSound) -> VZVirtioSoundDeviceInputStreamConfiguration {
        let input = VZVirtioSoundDeviceInputStreamConfiguration()
        if sound.source == true {
            input.source = VZHostAudioInputStreamSource()
        }
        return input
    }

    private static func outputStream(for sound: FrameworkSound) -> VZVirtioSoundDeviceOutputStreamConfiguration {
        let output = VZVirtioSoundDeviceOutputStreamConfiguration()
        if sound.plays {
            output.sink = VZHostAudioOutputStreamSink()
        }
        return output
    }

    // What a suspend keeps of the platform's identifier, which only a spec without an identifier file needs (ADR-0064
    // point 16).
    static func identifierToKeep(for spec: VirtualMachineSpec, in configuration: VZVirtualMachineConfiguration)
        -> Data?
    {
        guard spec.machineIdentifierFile == nil else { return nil }
        switch configuration.platform {
        case let platform as VZGenericPlatformConfiguration: return platform.machineIdentifier.dataRepresentation
        case let platform as VZMacPlatformConfiguration: return platform.machineIdentifier.dataRepresentation
        default: return nil
        }
    }

    // The identifier a resume of a spec without an identifier file takes from its saved state, read and never written.
    private static func savedIdentifier(of spec: VirtualMachineSpec) throws -> (file: URL, data: Data)? {
        guard spec.machineIdentifierFile == nil, let file = spec.savedStateFiles?.machineIdentifier,
            FileManager.default.fileExists(atPath: file.path)
        else { return nil }
        do {
            return (file, try Data(contentsOf: file))
        } catch {
            throw VirtualizationError.machineIdentifierUnavailable(file.path, error.localizedDescription)
        }
    }

    private func makeMacPlatform(_ boot: MacOSBoot, for spec: VirtualMachineSpec) throws -> VZMacPlatformConfiguration {
        let platform = VZMacPlatformConfiguration()
        do {
            guard let model = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: boot.hardwareModel)) else {
                throw VirtualizationError.macPlatformUnavailable("\(boot.hardwareModel.path) is not a hardware model")
            }
            // osmatesd words it with the Mac's macOS then and now (ADR-0132).
            guard model.isSupported else { throw StartFailure.hardwareModelUnsupported }
            platform.hardwareModel = model
            platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: boot.auxiliaryStorage)
            if let saved = try Self.savedIdentifier(of: spec) {
                guard let identifier = VZMacMachineIdentifier(dataRepresentation: saved.data) else {
                    throw VirtualizationError.machineIdentifierUnavailable(
                        saved.file.path, "the file is not an identifier")
                }
                platform.machineIdentifier = identifier
            } else if let file = spec.machineIdentifierFile {
                if FileManager.default.fileExists(atPath: file.path) {
                    guard let identifier = VZMacMachineIdentifier(dataRepresentation: try Data(contentsOf: file)) else {
                        throw VirtualizationError.machineIdentifierUnavailable(
                            file.path, "the file is not an identifier")
                    }
                    platform.machineIdentifier = identifier
                } else {
                    try platform.machineIdentifier.dataRepresentation.write(to: file, options: .atomic)
                }
            }
        } catch let error as VirtualizationError {
            throw error
        } catch let error as StartFailure {
            throw error
        } catch {
            throw VirtualizationError.macPlatformUnavailable(error.localizedDescription)
        }
        return platform
    }

    private func makePlatform(for spec: VirtualMachineSpec) throws -> VZGenericPlatformConfiguration {
        let platform = VZGenericPlatformConfiguration()
        if spec.nestedVirtualization == true {
            guard nestedVirtualization.isSupported else { throw VirtualizationError.nestedVirtualizationUnsupported }
            platform.isNestedVirtualizationEnabled = true
        }
        if let saved = try Self.savedIdentifier(of: spec) {
            guard let identifier = VZGenericMachineIdentifier(dataRepresentation: saved.data) else {
                throw VirtualizationError.machineIdentifierUnavailable(saved.file.path, "the file is not an identifier")
            }
            platform.machineIdentifier = identifier
            return platform
        }
        guard let file = spec.machineIdentifierFile else { return platform }
        do {
            if FileManager.default.fileExists(atPath: file.path) {
                guard let identifier = VZGenericMachineIdentifier(dataRepresentation: try Data(contentsOf: file)) else {
                    throw VirtualizationError.machineIdentifierUnavailable(file.path, "the file is not an identifier")
                }
                platform.machineIdentifier = identifier
            } else {
                try platform.machineIdentifier.dataRepresentation.write(to: file, options: .atomic)
            }
        } catch let error as VirtualizationError {
            throw error
        } catch {
            throw VirtualizationError.machineIdentifierUnavailable(file.path, error.localizedDescription)
        }
        return platform
    }

    private func makeVariableStore(at url: URL) throws -> VZEFIVariableStore {
        if FileManager.default.fileExists(atPath: url.path) {
            return VZEFIVariableStore(url: url)
        }
        do {
            return try VZEFIVariableStore(creatingVariableStoreAt: url)
        } catch {
            throw VirtualizationError.variableStoreUnavailable(url.path, error.localizedDescription)
        }
    }

    // Linux guests need host caching to keep ext4 intact; `.full` flushes when the guest does. A read-only disk is
    // cached too: one the framework attaches by default, `automatic`, can lose a 4 KiB-page guest's memory when the Mac
    // compresses or swaps it (ADR-0073).
    private func makeDisk(_ disk: DiskSpec, caching: VZDiskImageCachingMode, image: URL?) throws
        -> VZStorageDeviceConfiguration
    {
        // A Debug build's measurement alone, on DiskImageKit, which is macOS 27's (ADR-0124, ADR-0221).
        if let image, #unavailable(macOS 27.0) {
            throw VirtualizationError.diskUnavailable(
                image.path, "an ASIF root disk for a measurement needs macOS 27 or later")
        }
        do {
            let attachment: VZDiskImageStorageDeviceAttachment
            if let image, #available(macOS 27.0, *) {
                attachment = try VZDiskImageStorageDeviceAttachment(
                    diskImage: DiskImage(opening: .open(url: image, mode: .readWrite)), cachingMode: caching,
                    synchronizationMode: .full)
            } else {
                attachment = try VZDiskImageStorageDeviceAttachment(
                    url: disk.image, readOnly: disk.readOnly, cachingMode: caching, synchronizationMode: .full)
            }
            // An imported Linux machine's disks stay on NVMe when they were there (ADR-0147 point 2).
            if disk.bus == .nvme {
                return VZNVMExpressControllerDeviceConfiguration(attachment: attachment)
            }
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        } catch {
            throw VirtualizationError.diskUnavailable((image ?? disk.image).path, error.localizedDescription)
        }
    }
}
