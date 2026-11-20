import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

final class WindowsNetworkEvidence {
    let environment: IntegrationEnvironment
    let machine: String
    let began = Date.now
    let guestTrace = #"C:\Users\Public\osmates-network-"# + UUID().uuidString + ".etl"
    private var tracing = false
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
        record("trace-start") {
            let result = try environment.guestOutput(
                machine, "netsh.exe", "trace", "start", "scenario=NetConnection", "capture=yes",
                "provider=Microsoft-Windows-Dhcp-Client", "level=5",
                "provider=Microsoft-Windows-NDIS", "level=5", "report=no", "persistent=no",
                "maxsize=128", "tracefile=\(guestTrace)")
            tracing = true
            return result
        }
    }

    func finish(keeping: Bool) {
        if tracing {
            record("trace-stop") { try environment.guestOutput(machine, "netsh.exe", "trace", "stop") }
            tracing = false
        }
        guard keeping else {
            record("trace-delete") {
                try environment.guestOutput(machine, "cmd.exe", "/c", "del", guestTrace)
            }
            return
        }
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
        record("trace-copy") {
            let local = environment.workDirectory.appending(path: "\(machine)-host-sleep.etl")
            try environment.run(environment.cli, "vm", "copy", "\(machine):\(guestTrace)", local.path)
            Attachment.record(try Data(contentsOf: local), named: "\(machine)-host-sleep.etl")
            return "Trace kept at \(local.path) and \(guestTrace)"
        }
        // The trace's packets as pcapng, which tcpdump reads on the Mac: each DHCP message Windows sent and took.
        let guestCapture = guestTrace.replacingOccurrences(of: ".etl", with: ".pcapng")
        record("trace-pcapng") {
            try environment.guestOutput(machine, "pktmon.exe", "etl2pcap", guestTrace, "--out", guestCapture)
        }
        record("dhcp-packets") {
            let local = environment.workDirectory.appending(path: "\(machine)-host-sleep.pcapng")
            try environment.run(environment.cli, "vm", "copy", "\(machine):\(guestCapture)", local.path)
            Attachment.record(try Data(contentsOf: local), named: "\(machine)-host-sleep.pcapng")
            return try environment.run(
                URL(filePath: "/usr/sbin/tcpdump"), "-n", "-v", "-r", local.path, "udp port 67 or udp port 68")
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
