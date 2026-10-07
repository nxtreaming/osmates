import Foundation
import Virtualization
import vmnet
let guest = URL(filePath: "/Users/ngoquocdat/Workspaces/vm/.cache/guest-images/test-guest")
func base() -> VZVirtualMachineConfiguration {
    let c = VZVirtualMachineConfiguration()
    c.cpuCount = 2; c.memorySize = 2 << 30
    c.platform = VZGenericPlatformConfiguration()
    let boot = VZLinuxBootLoader(kernelURL: guest.appending(path: "Image")); boot.initialRamdiskURL = guest.appending(path: "initramfs.cpio.gz")
    c.bootLoader = boot
    return c
}
func check(_ name: String, _ change: (VZVirtualMachineConfiguration) throws -> Void) {
    let c = base()
    do { try change(c); try c.validate(); try c.validateSaveRestoreSupport(); print("save/restore OK   \(name)") }
    catch { print("save/restore FAIL \(name): \(error.localizedDescription)") }
}
let disk = FileManager.default.temporaryDirectory.appending(path: "s4-check.img")
FileManager.default.createFile(atPath: disk.path, contents: nil); try! FileHandle(forWritingTo: disk).truncate(atOffset: 1 << 30)
check("bare") { _ in }
check("virtio console on a file handle") { c in
    let s = VZVirtioConsoleDeviceSerialPortConfiguration(); s.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: try FileHandle(forWritingTo: { let u = FileManager.default.temporaryDirectory.appending(path: "s4-handle.log"); FileManager.default.createFile(atPath: u.path, contents: nil); return u }())); c.serialPorts = [s] }
check("virtio console on a file") { c in
    let s = VZVirtioConsoleDeviceSerialPortConfiguration(); s.attachment = try VZFileSerialPortAttachment(url: FileManager.default.temporaryDirectory.appending(path: "s4.log"), append: false); c.serialPorts = [s] }
check("NAT network") { c in let n = VZVirtioNetworkDeviceConfiguration(); n.attachment = VZNATNetworkDeviceAttachment(); c.networkDevices = [n] }
check("vmnet network") { c in var st = vmnet_return_t.VMNET_SUCCESS; let cfg = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &st)!; let net = vmnet_network_create(cfg, &st)!; let n = VZVirtioNetworkDeviceConfiguration(); n.attachment = VZVmnetNetworkDeviceAttachment(network: net); c.networkDevices = [n] }
check("virtio block disk") { c in c.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: disk, readOnly: false))] }
check("virtio-gpu display") { c in let g = VZVirtioGraphicsDeviceConfiguration(); g.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: 1024, heightInPixels: 768)]; c.graphicsDevices = [g] }
check("USB keyboard and pointer") { c in c.keyboards = [VZUSBKeyboardConfiguration()]; c.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()] }
check("entropy") { c in c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()] }
