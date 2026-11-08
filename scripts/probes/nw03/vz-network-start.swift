// Network startup probe: does Virtualization.framework's NAT start where a vmnet network of the process's own does not,
// in the same failure of macOS's network sharing service? It boots the test guest twice, on VZNATNetworkDeviceAttachment
// and on VZVmnetNetworkDeviceAttachment over a shared network it creates, each within 30 s, and prints how long each
// step took and the address the guest's console reports within 20 s (ADR-0078 decision 2).
//
// Usage: vz-network-start <test guest> <work dir> <row name>
//        vz-network-start --hold    keeps a shared network, and so InternetSharing, until it is killed
//        vz-network-start --check   exits 0 once vmnet answers a shared network's creation, 1 after 10 s without
import Darwin
import Foundation
import Virtualization
import vmnet

setvbuf(stdout, nil, _IONBF, 0)

let arguments = CommandLine.arguments
if arguments.count == 2, arguments[1] == "--hold" {
    var status = vmnet_return_t.VMNET_SUCCESS
    guard let configuration = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &status),
        let network = vmnet_network_create(configuration, &status)
    else {
        print("hold: no network (\(status.rawValue))")
        exit(1)
    }
    // An interface on it brings up the bridge InternetSharing serves.
    let queue = DispatchQueue(label: "hold")
    let description = xpc_dictionary_create(nil, nil, 0)
    xpc_dictionary_set_bool(description, vmnet_allocate_mac_address_key, true)
    let interface = vmnet_interface_start_with_network(network, description, queue) { status, _ in
        print("hold: interface started with \(status.rawValue)")
    }
    print("hold: holding a shared network")
    withExtendedLifetime((network, interface)) { dispatchMain() }
}
if arguments.count == 2, arguments[1] == "--check" {
    let start = Date()
    let answered = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        var status = vmnet_return_t.VMNET_SUCCESS
        if let configuration = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &status) {
            _ = vmnet_network_create(configuration, &status)
        }
        print(String(format: "check: vmnet answered %u in %.2f s", status.rawValue, Date().timeIntervalSince(start)))
        answered.signal()
    }
    guard answered.wait(timeout: .now() + 10) == .success else {
        print("check: vmnet did not answer in 10 s")
        exit(1)
    }
    exit(0)
}
guard arguments.count == 4 else {
    print("usage: vz-network-start <test guest> <work dir> <row name>")
    exit(2)
}
let guest = URL(filePath: arguments[1])
let work = URL(filePath: arguments[2])
let row = arguments[3]
let limit = 30.0

func seconds(since start: Date) -> String { String(format: "%.2f s", Date().timeIntervalSince(start)) }

// vmnet_network_create on a thread of its own, so that a call that never returns leaves the probe running.
func createNetwork() -> (network: vmnet_network_ref?, detail: String) {
    let start = Date()
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var result: (vmnet_network_ref?, String) = (nil, "no answer in \(Int(limit)) s")
    Thread.detachNewThread {
        var status = vmnet_return_t.VMNET_SUCCESS
        guard let configuration = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &status) else {
            result = (nil, "configuration failed with \(status.rawValue)")
            done.signal()
            return
        }
        let network = vmnet_network_create(configuration, &status)
        result = (network, network == nil ? "create failed with \(status.rawValue)" : "created in \(seconds(since: start))")
        done.signal()
    }
    _ = done.wait(timeout: .now() + limit)
    return result
}

@MainActor
func configuration(_ attachment: VZNetworkDeviceAttachment, log: URL) throws -> VZVirtualMachineConfiguration {
    let configuration = VZVirtualMachineConfiguration()
    configuration.cpuCount = 1
    configuration.memorySize = 512 << 20
    configuration.platform = VZGenericPlatformConfiguration()
    let boot = VZLinuxBootLoader(kernelURL: guest.appending(path: "Image"))
    boot.initialRamdiskURL = guest.appending(path: "initramfs.cpio.gz")
    boot.commandLine = "console=hvc0"
    configuration.bootLoader = boot
    FileManager.default.createFile(atPath: log.path, contents: nil)
    let console = VZVirtioConsoleDeviceSerialPortConfiguration()
    console.attachment = VZFileHandleSerialPortAttachment(
        fileHandleForReading: nil, fileHandleForWriting: try FileHandle(forWritingTo: log))
    configuration.serialPorts = [console]
    let network = VZVirtioNetworkDeviceConfiguration()
    network.attachment = attachment
    configuration.networkDevices = [network]
    try configuration.validate()
    return configuration
}

func address(in log: URL) -> String? {
    let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    return text.components(separatedBy: .newlines).last { $0.contains("OSMATES-TEST-GUEST ready address=") }?
        .components(separatedBy: "=").last
}

@MainActor
func boot(_ label: String, attachment: () -> (VZNetworkDeviceAttachment?, String)) async {
    let log = work.appending(path: "\(row)-\(label).console.log")
    let made = attachment()
    print("\(row) \(label): network \(made.1)")
    guard let attachment = made.0 else {
        print("\(row) \(label): result failed (no network)")
        return
    }
    let machine: VZVirtualMachine
    do {
        machine = VZVirtualMachine(configuration: try configuration(attachment, log: log))
    } catch {
        print("\(row) \(label): configuration rejected: \(error)")
        return
    }
    let start = Date()
    let answer = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
        nonisolated(unsafe) var resumed = false
        machine.start { result in
            guard !resumed else { return }
            resumed = true
            switch result {
            case .success: continuation.resume(returning: "started in \(seconds(since: start))")
            case .failure(let error): continuation.resume(returning: "failed: \(error.localizedDescription)")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) {
            guard !resumed else { return }
            resumed = true
            continuation.resume(returning: "no answer in \(Int(limit)) s")
        }
    }
    print("\(row) \(label): start \(answer)")
    guard answer.hasPrefix("started") else { return }
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline, address(in: log) == nil {
        try? await Task.sleep(for: .milliseconds(250))
    }
    print("\(row) \(label): address \(address(in: log) ?? "none in 20 s") after \(seconds(since: start))")
    if machine.canStop {
        try? await machine.stop()
    }
}

try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
Task { @MainActor in
    await boot("vz-nat") { (VZNATNetworkDeviceAttachment(), "framework NAT") }
    await boot("vmnet") {
        let (network, detail) = createNetwork()
        return (network.map { VZVmnetNetworkDeviceAttachment(network: $0) }, detail)
    }
    exit(0)
}
RunLoop.main.run()
