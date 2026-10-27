import Foundation
import OSMatesDomain
import Virtualization

struct VirtualMachineConfigurationBuilder {
    var macGuestTools: URL?

    // `console` is the write end of the pipe the worker drains into the console log (ADR-0073); nil makes no console.
    // A test's control row attaches the disks with `diskCaching`; nil caches them (FX-20).
    func makeConfiguration(
        for spec: VirtualMachineSpec,
        networkAttachment: VZNetworkDeviceAttachment?,
        console: FileHandle?,
        diskCaching: VZDiskImageCachingMode? = nil
    ) throws -> VZVirtualMachineConfiguration {
        let configuration = try assemble(
            for: spec, networkAttachment: networkAttachment, console: console, diskCaching: diskCaching)
        do {
            try configuration.validate()
        } catch {
            throw VirtualizationError.configurationRejected(error.localizedDescription)
        }
        return configuration
    }

    // The configuration before the framework checks it, which needs the virtualization entitlement.
    func assemble(
        for spec: VirtualMachineSpec,
        networkAttachment: VZNetworkDeviceAttachment?,
        console: FileHandle? = nil,
        diskCaching: VZDiskImageCachingMode? = nil
    ) throws -> VZVirtualMachineConfiguration {
        let configuration = VZVirtualMachineConfiguration()
        configuration.label = spec.name
        configuration.cpuCount = spec.cpuCount
        configuration.memorySize = spec.memorySize
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        switch spec.boot {
        case .linuxKernel(let boot):
            configuration.platform = try makePlatform(identifiedBy: spec.machineIdentifierFile)
            let bootLoader = VZLinuxBootLoader(kernelURL: boot.kernel)
            bootLoader.initialRamdiskURL = boot.initialRamdisk
            bootLoader.commandLine = boot.commandLine
            configuration.bootLoader = bootLoader
        case .uefi(let boot):
            configuration.platform = try makePlatform(identifiedBy: spec.machineIdentifierFile)
            let bootLoader = VZEFIBootLoader()
            bootLoader.variableStore = try makeVariableStore(at: boot.variableStore)
            configuration.bootLoader = bootLoader
        case .macOS(let boot):
            configuration.platform = try makeMacPlatform(boot, identifiedBy: spec.machineIdentifierFile)
            configuration.bootLoader = VZMacOSBootLoader()
        case .firmware:
            throw VirtualizationError.configurationRejected("firmware machines run on the Hypervisor engine")
        }
        configuration.storageDevices = try spec.disks.map { try makeDisk($0, caching: diskCaching ?? .cached) }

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
            // A Linux guest drives a virtio-gpu display and USB input devices with in-kernel drivers.
            let graphics = VZVirtioGraphicsDeviceConfiguration()
            graphics.scanouts = [
                VZVirtioGraphicsScanoutConfiguration(widthInPixels: display.width, heightInPixels: display.height)
            ]
            configuration.graphicsDevices = [graphics]
            configuration.keyboards = [VZUSBKeyboardConfiguration()]
            configuration.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        }

        configuration.directorySharingDevices = directorySharingDevices(for: spec)

        // The channel to the guest agent (ADR-0016).
        configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        if let console {
            let port = VZVirtioConsoleDeviceSerialPortConfiguration()
            port.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: console)
            configuration.serialPorts = [port]
        }
        return configuration
    }

    // The framework puts any USB device on a USB controller of its own, and fails to restore, with "invalid argument",
    // the saved memory of a Linux guest that left that controller without a driver (ADR-0079).
    static func savedMemoryNeedsUSBDriver(_ configuration: VZVirtualMachineConfiguration) -> Bool {
        guard configuration.platform is VZGenericPlatformConfiguration else { return false }
        return !configuration.usbControllers.isEmpty
            || configuration.keyboards.contains { $0 is VZUSBKeyboardConfiguration }
            || configuration.pointingDevices.contains { $0 is VZUSBScreenCoordinatePointingDeviceConfiguration }
            || configuration.storageDevices.contains { $0 is VZUSBMassStorageDeviceConfiguration }
    }

    // A macOS guest's tools, while its agent has yet to answer (ADR-0093 point 13), and the shares' device, whose shares
    // the worker sets on the running machine so that the configuration never depends on them (ADR-0082).
    func directorySharingDevices(for spec: VirtualMachineSpec) -> [VZDirectorySharingDeviceConfiguration] {
        var devices: [VZDirectorySharingDeviceConfiguration] = []
        if spec.display != nil, case .macOS = spec.boot, spec.macGuestTools != false, let macGuestTools {
            // macOS mounts a share with this tag at /Volumes/My Shared Files by itself.
            let tools = VZVirtioFileSystemDeviceConfiguration(
                tag: VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
            tools.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: macGuestTools, readOnly: true))
            devices.append(tools)
        }
        let shares = VZVirtioFileSystemDeviceConfiguration(tag: SharedFolder.tag)
        shares.share = VZMultipleDirectoryShare()
        devices.append(shares)
        return devices
    }

    private func makeMacPlatform(_ boot: MacOSBoot, identifiedBy file: URL?) throws -> VZMacPlatformConfiguration {
        let platform = VZMacPlatformConfiguration()
        do {
            guard let model = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: boot.hardwareModel)) else {
                throw VirtualizationError.macPlatformUnavailable("\(boot.hardwareModel.path) is not a hardware model")
            }
            guard model.isSupported else {
                throw VirtualizationError.macPlatformUnavailable("this Mac cannot run the guest's hardware model")
            }
            platform.hardwareModel = model
            platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: boot.auxiliaryStorage)
            if let file {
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
        } catch {
            throw VirtualizationError.macPlatformUnavailable(error.localizedDescription)
        }
        return platform
    }

    private func makePlatform(identifiedBy file: URL?) throws -> VZGenericPlatformConfiguration {
        let platform = VZGenericPlatformConfiguration()
        guard let file else { return platform }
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
    // compresses or swaps it (FX-20, ADR-0073).
    private func makeDisk(_ disk: DiskSpec, caching: VZDiskImageCachingMode) throws -> VZStorageDeviceConfiguration {
        do {
            let attachment = try VZDiskImageStorageDeviceAttachment(
                url: disk.image, readOnly: disk.readOnly, cachingMode: caching, synchronizationMode: .full)
            switch disk.media {
            case .disk: return VZVirtioBlockDeviceConfiguration(attachment: attachment)
            // Virtualization has no optical drive; an installer's image goes on a USB disk, as Apple's samples do.
            case .opticalDisc: return VZUSBMassStorageDeviceConfiguration(attachment: attachment)
            }
        } catch {
            throw VirtualizationError.diskUnavailable(disk.image.path, error.localizedDescription)
        }
    }
}
