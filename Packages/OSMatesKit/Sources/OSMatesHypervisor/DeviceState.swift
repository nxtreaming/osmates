import Foundation

// What a device holds that a restored machine needs (ADR-0064). The protocols of the engine's devices require it
// without a default, so a device a later change adds does not build without its state. The machine holds its guest,
// and has its devices quiesced, while they capture; a restore goes into a machine whose vCPUs have not run, and
// checks every value as if the guest had written it, as a saved state can be damaged or edited.
protocol StatefulDevice: AnyObject {
    func capture() throws -> DeviceState
    func restore(_ state: DeviceState) throws
}

// One case for each kind of device, each with its own fields, so that the saved state stays explicit.
indirect enum DeviceState: Codable, Equatable, Sendable {
    case stateless
    case flash(Flash.SavedState)
    case uart(PL011.SavedState)
    case clock(PL031.SavedState)
    case firmwareConfiguration(FirmwareConfiguration.SavedState)
    case genericEvents(GenericEventDevice.SavedState)
    case powerSupply(PowerSupply.SavedState)
    case tpm(TPMInterface.SavedState)
    case tpmCRB(TPMCommandResponseBuffer.SavedState)
    case physicalPresence(PhysicalPresence.SavedState)
    case pciHost(PCIHost.SavedState)
    case hostBridge(PCIFunction.SavedState)
    case rootPort(PCIRootPort.SavedState)
    case xhci(XHCIController.SavedState)
    case nvme(NVMeController.SavedState)
    case gpu(VirtioGPU.SavedState)
    case acceleratedGPU(AcceleratedVirtioGPU.SavedState)
    case network(VirtioNet.SavedState)
    case fileSystem(VirtioFileSystem.SavedState)
    case socket(VirtioSocket.SavedState)
    case console(VirtioConsole.SavedState)
    case entropy(VirtioEntropy.SavedState)
    case hid(USBHIDDevice.SavedState)
    case serialPort(USBSerialPort.SavedState)
    case massStorage(USBMassStorage.SavedState)
    case audio(USBAudioDevice.SavedState)
    case camera(USBVideoDevice.SavedState)
    case securityKey(USBSecurityKey.SavedState)

    var kind: String {
        switch self {
        case .stateless: "a device without state"
        case .flash: "a flash bank"
        case .uart: "the UART"
        case .clock: "the real-time clock"
        case .firmwareConfiguration: "fw_cfg"
        case .genericEvents: "the generic event device"
        case .powerSupply: "the battery and the AC adapter"
        case .tpm: "the TPM's FIFO"
        case .tpmCRB: "the TPM's CRB"
        case .physicalPresence: "the TPM's physical presence interface"
        case .pciHost: "the PCI host"
        case .hostBridge: "the PCI host bridge"
        case .rootPort: "the PCI Express root port"
        case .xhci: "the USB controller"
        case .nvme: "an NVMe controller"
        case .gpu: "the virtio GPU"
        case .acceleratedGPU: "the virtio GPU with 3D acceleration"
        case .network: "the virtio network device"
        case .fileSystem: "the virtio file system"
        case .socket: "the virtio socket device"
        case .console: "the virtio console"
        case .entropy: "the virtio entropy device"
        case .hid: "a USB HID device"
        case .serialPort: "the USB serial port"
        case .massStorage: "a USB DVD-ROM drive"
        case .audio: "the USB audio device"
        case .camera: "the USB camera"
        case .securityKey: "the security key"
        }
    }

    // `device` names the device that was given another's state.
    static func mismatch(_ device: String, _ state: DeviceState) -> HypervisorError {
        .savedStateUnusable("\(device) was given the state of \(state.kind)")
    }

    static func invalid(_ device: String, _ problem: String) -> HypervisorError {
        .savedStateUnusable("\(device) \(problem)")
    }
}
