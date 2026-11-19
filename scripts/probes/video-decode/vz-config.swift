import Foundation
import Virtualization

final class Delegate: NSObject, VZCustomVirtioDeviceConfigurationDelegate {}

let delegate = Delegate()

struct Region {
    let id: UInt8
    let size: UInt64
}

func device(
    id: UInt16, pciClass: UInt8, pciSubclass: UInt8, configurationBytes: Int, regions: [Region]
) -> VZCustomVirtioDeviceConfiguration {
    let device = VZCustomVirtioDeviceConfiguration()
    device.deviceID = id
    device.pciClassID = pciClass
    device.pciSubclassID = pciSubclass
    device.virtioQueueCount = 2
    device.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(
        configurationData: Data(count: configurationBytes))
    device.sharedMemoryRegions = regions.map { VZVirtioSharedMemoryRegionConfiguration(regionID: $0.id, size: $0.size) }
    device.provider = VZCustomVirtioDeviceDelegateProvider(
        deviceQueue: DispatchQueue(label: "device \(id)"), delegate: delegate)
    return device
}

// The GPU as AcceleratedGPU configures it: virtio-gpu, display class, host-visible region 1 of 4 GiB.
func gpu(region: Bool = true) -> VZCustomVirtioDeviceConfiguration {
    device(
        id: 16, pciClass: 0x03, pciSubclass: 0x80, configurationBytes: 20,
        regions: region ? [Region(id: 1, size: 4 << 30)] : [])
}

// virtio-media (VIRTIO 1.4, 5.22): device_caps, device_type and card make 40 bytes; MMAP buffers in region 0.
func media(regions: [Region] = [Region(id: 0, size: 512 << 20)]) -> VZCustomVirtioDeviceConfiguration {
    device(id: 48, pciClass: 0x04, pciSubclass: 0x00, configurationBytes: 40, regions: regions)
}

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vz-config-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }

func machine(_ devices: [VZCustomVirtioDeviceConfiguration]) throws -> VZVirtualMachineConfiguration {
    let configuration = VZVirtualMachineConfiguration()
    configuration.platform = VZGenericPlatformConfiguration()
    let loader = VZEFIBootLoader()
    loader.variableStore = try VZEFIVariableStore(
        creatingVariableStoreAt: folder.appendingPathComponent("vars-\(UUID().uuidString)"))
    configuration.bootLoader = loader
    configuration.cpuCount = 2
    configuration.memorySize = 2 << 30
    configuration.customVirtioDevices = devices
    return configuration
}

let regionCount = VZCustomVirtioDeviceConfiguration.maximumAllowedSharedMemoryRegionCount
print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
print("maximumAllowedSharedMemoryRegionCount: \(regionCount)")
let cases: [(String, [VZCustomVirtioDeviceConfiguration])] = [
    ("gpu with a 4 GiB region", [gpu()]),
    ("media with a 512 MiB region", [media()]),
    ("gpu and media, each with its region", [gpu(), media()]),
    ("gpu with its region, media without", [gpu(), media(regions: [])]),
    ("media with two regions", [media(regions: [Region(id: 0, size: 512 << 20), Region(id: 1, size: 64 << 20)])]),
]
for (name, devices) in cases {
    do {
        try machine(devices).validate()
        print("\(name): valid")
    } catch {
        print("\(name): invalid: \(error.localizedDescription)")
    }
}
