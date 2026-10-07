import Foundation
import OSMatesDomain
import Virtualization

/// Builds a `VZVirtualMachineConfiguration` from a `VirtualMachineSpec`.
struct VirtualMachineConfigurationBuilder {
    func makeConfiguration(
        for spec: VirtualMachineSpec,
        networkAttachment: VZNetworkDeviceAttachment?
    ) throws -> VZVirtualMachineConfiguration {
        let configuration = VZVirtualMachineConfiguration()
        configuration.label = spec.name
        configuration.cpuCount = spec.cpuCount
        configuration.memorySize = spec.memorySize
        configuration.platform = try makePlatform(identifiedBy: spec.machineIdentifierFile)
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        switch spec.boot {
        case .linuxKernel(let boot):
            let bootLoader = VZLinuxBootLoader(kernelURL: boot.kernel)
            bootLoader.initialRamdiskURL = boot.initialRamdisk
            bootLoader.commandLine = boot.commandLine
            configuration.bootLoader = bootLoader
        case .uefi(let boot):
            let bootLoader = VZEFIBootLoader()
            bootLoader.variableStore = try makeVariableStore(at: boot.variableStore)
            configuration.bootLoader = bootLoader
        }
        configuration.storageDevices = try spec.disks.map(makeDisk)

        if let network = spec.network, let networkAttachment {
            guard let macAddress = VZMACAddress(string: network.macAddress.description) else {
                throw VirtualizationError.invalidMACAddress(network.macAddress)
            }
            let device = VZVirtioNetworkDeviceConfiguration()
            device.macAddress = macAddress
            device.attachment = networkAttachment
            configuration.networkDevices = [device]
        }

        if let display = spec.display {
            // A Linux guest drives a virtio-gpu display and USB input devices with in-kernel drivers.
            let graphics = VZVirtioGraphicsDeviceConfiguration()
            graphics.scanouts = [
                VZVirtioGraphicsScanoutConfiguration(widthInPixels: display.width, heightInPixels: display.height)
            ]
            configuration.graphicsDevices = [graphics]
            configuration.keyboards = [VZUSBKeyboardConfiguration()]
            configuration.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        }

        if let log = spec.serialConsoleLog {
            configuration.serialPorts = [try makeConsole(writingTo: log)]
        }

        do {
            try configuration.validate()
        } catch {
            throw VirtualizationError.configurationRejected(error.localizedDescription)
        }
        return configuration
    }

    /// A generic platform with the identity kept in `file`, created there the first time (ADR-0014).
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

    /// The EFI variable store at `url`, created there the first time.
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

    /// A virtio block device. A writable disk uses host caching, which Linux guests need to keep ext4 intact,
    /// and flushes to storage whenever the guest does (ADR-0013).
    private func makeDisk(_ disk: DiskSpec) throws -> VZStorageDeviceConfiguration {
        do {
            let attachment =
                disk.readOnly
                ? try VZDiskImageStorageDeviceAttachment(url: disk.image, readOnly: true)
                : try VZDiskImageStorageDeviceAttachment(
                    url: disk.image, readOnly: false, cachingMode: .cached, synchronizationMode: .full)
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        } catch {
            throw VirtualizationError.diskUnavailable(disk.image.path, error.localizedDescription)
        }
    }

    private func makeConsole(writingTo url: URL) throws -> VZSerialPortConfiguration {
        let handle: FileHandle
        do {
            try Data().write(to: url)
            handle = try FileHandle(forWritingTo: url)
        } catch {
            throw VirtualizationError.consoleLogUnavailable(url.path, error.localizedDescription)
        }
        let console = VZVirtioConsoleDeviceSerialPortConfiguration()
        console.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: handle)
        return console
    }
}
