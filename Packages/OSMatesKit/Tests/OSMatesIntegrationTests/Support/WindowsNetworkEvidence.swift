import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

// PktMon's own capture of the guest's DHCP and ARP frames on its network adapter: `pktmon etl2pcap` reads only PktMon's
// events, so a netsh trace converts to an empty pcapng.
struct PacketCapture {
    // In the guest, as LocalSystem writes it.
    let trace: String

    init(trace: String = #"C:\Users\Public\osmates-dhcp-"# + UUID().uuidString + ".etl") {
        self.trace = trace
    }

    var capture: String { String(trace.dropLast(".etl".count)) + ".pcapng" }

    // A packet that one filter matches is kept: DHCP's server and client ports, and ARP, which shows whether the
    // adapter answers on the link at all.
    static let filters = [
        ["pktmon.exe", "filter", "add", "OSMatesDHCPServer", "-t", "UDP", "-p", "67"],
        ["pktmon.exe", "filter", "add", "OSMatesDHCPClient", "-t", "UDP", "-p", "68"],
        ["pktmon.exe", "filter", "add", "OSMatesARP", "-d", "ARP"],
    ]
    static let removeFilters = ["pktmon.exe", "filter", "remove"]

    // Whole packets, on the network adapters only, so each frame shows once.
    var start: [[String]] {
        [Self.removeFilters] + Self.filters + [
            ["pktmon.exe", "start", "--capture", "--comp", "nics", "--pkt-size", "0", "--file-name", trace]
        ]
    }

    static let stop = ["pktmon.exe", "stop"]

    var conversion: [String] { ["pktmon.exe", "etl2pcap", trace, "--out", capture] }

    // tcpdump's words for each frame of the pcapng on the Mac, its addresses and DHCP options among them.
    static func reading(_ file: String) -> [String] {
        ["-n", "-e", "-v", "-r", file, "udp port 67 or udp port 68 or arp"]
    }

    static func packets(in file: URL) throws -> String {
        try IntegrationEnvironment.run(URL(filePath: "/usr/sbin/tcpdump"), reading(file.path(percentEncoded: false)))
    }
}

final class WindowsNetworkEvidence {
    let environment: IntegrationEnvironment
    let machine: String
    let began = Date.now
    let capture = PacketCapture()
    private var capturing = false
    private var records: [(String, String)] = []

    init(machine: String, environment: IntegrationEnvironment) {
        self.machine = machine
        self.environment = environment
    }

    func record(_ label: String, _ read: () throws -> String) {
        do { records.append((label, try read())) } catch { records.append((label, "\(error)")) }
    }

    func snapshot(_ label: String) {
        record(label) {
            try environment.guestOutput(
                machine, "powershell.exe", "-NoProfile", "-Command",
                "Get-Date -Format o; Get-NetAdapter | Format-List *; "
                    + "Get-NetIPConfiguration -Detailed | Format-List *; "
                    + "Get-NetRoute | Sort-Object InterfaceIndex,DestinationPrefix | Format-List *; "
                    + "ipconfig.exe /all; route.exe print")
        }
    }

    // DHCP-Client's Operational log is off by default; on, it names each renew's step.
    func start() {
        record("dhcp-log-on") {
            try environment.guestOutput(
                machine, "wevtutil.exe", "set-log", "Microsoft-Windows-Dhcp-Client/Operational", "/enabled:true")
        }
        snapshot("before-route-deletion")
        record("capture-start") {
            let said = try capture.start.map { try environment.guestOutput(machine, $0) }
            capturing = true
            return said.joined(separator: "\n")
        }
    }

    // Kept on every run: the capture holds DHCP and ARP alone, a few kilobytes.
    func finish() {
        if capturing {
            record("capture-stop") { try environment.guestOutput(machine, PacketCapture.stop) }
            capturing = false
        }
        record("capture-filters-removed") { try environment.guestOutput(machine, PacketCapture.removeFilters) }
        snapshot("after-rebind")
        record("network-events") {
            try environment.guestOutput(
                machine, "powershell.exe", "-NoProfile", "-Command",
                """
                $since = [DateTime]::Parse('\(began.ISO8601Format())');
                foreach ($log in @('System','Microsoft-Windows-Dhcp-Client/Admin','Microsoft-Windows-Dhcp-Client/Operational')) {
                    "Log: $log";
                    try {
                        Get-WinEvent -FilterHashtable @{LogName=$log;StartTime=$since} -ErrorAction Stop |
                            Select-Object TimeCreated,ProviderName,Id,Message | Format-List
                    } catch {
                        "  $($_.Exception.Message)"
                    }
                }
                exit 0
                """)
        }
        for source in ["worker", "egress"] {
            record("\(source)-log") {
                try environment.run(
                    environment.cli, "vm", "logs", machine, "--source", source, "--bytes",
                    "\(VirtualMachineSupervisor.maximumLog)")
            }
        }
        record("machine-info") { try environment.run(environment.cli, "vm", "info", machine, "--json") }
        record("capture-copy") {
            let local = environment.workDirectory.appending(path: "\(machine)-host-sleep.etl")
            try environment.run(environment.cli, "vm", "copy", "\(machine):\(capture.trace)", local.path)
            Attachment.record(try Data(contentsOf: local), named: "\(machine)-host-sleep.etl")
            return "Capture kept at \(local.path) and \(capture.trace)"
        }
        // Each DHCP message and ARP frame Windows sent and took, which tcpdump reads on the Mac.
        record("capture-pcapng") { try environment.guestOutput(machine, capture.conversion) }
        record("dhcp-packets") {
            let local = environment.workDirectory.appending(path: "\(machine)-host-sleep.pcapng")
            try environment.run(environment.cli, "vm", "copy", "\(machine):\(capture.capture)", local.path)
            Attachment.record(try Data(contentsOf: local), named: "\(machine)-host-sleep.pcapng")
            return try PacketCapture.packets(in: local)
        }
        hostDHCP()
        for (label, text) in records {
            Attachment.record(text, named: "\(machine)-\(label).txt")
        }
    }

    // Whether the guest's DHCP messages reached bootpd and where its answers went, read without an administrator.
    private func hostDHCP() {
        record("host-bootpd-log") {
            try environment.run(
                URL(filePath: "/usr/bin/log"), "show", "--start", "@\(Int(began.timeIntervalSince1970.rounded(.down)))",
                "--info", "--debug", "--style", "compact", "--predicate", "process == \"bootpd\"")
        }
        record("host-dhcpd-lease") {
            let leases = try String(contentsOf: URL(filePath: "/var/db/dhcpd_leases"), encoding: .utf8)
            guard let mac = try environment.info(of: machine).configuration?.network?.macAddress else { return leases }
            // bootpd writes each byte without its leading zero.
            let hardware = "hw_address=1," + mac.bytes.map { String($0, radix: 16) }.joined(separator: ":")
            let blocks = leases.components(separatedBy: "}").filter { $0.contains(hardware + "\n") }
            return blocks.isEmpty ? "no lease has \(hardware)" : blocks.joined(separator: "}") + "}"
        }
        record("host-interfaces") { try environment.run(URL(filePath: "/sbin/ifconfig"), "-a") }
        record("host-arp") { try environment.run(URL(filePath: "/usr/sbin/arp"), "-a", "-n") }
    }
}
