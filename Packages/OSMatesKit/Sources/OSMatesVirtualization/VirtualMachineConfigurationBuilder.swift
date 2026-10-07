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
        configuration.platform = VZGenericPlatformConfiguration()
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        switch spec.boot {
        case .linuxKernel(let boot):
            let bootLoader = VZLinuxBootLoader(kernelURL: boot.kernel)
            bootLoader.initialRamdiskURL = boot.initialRamdisk
            bootLoader.commandLine = boot.commandLine
            configuration.bootLoader = bootLoader
        }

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
