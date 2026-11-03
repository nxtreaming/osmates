import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// The canary reads tccd's log as `log show --style compact` prints it, from lines in the form this Mac logged.
struct PrivacyLogTests {
    static let header = "2026-10-12 05:29:26.642 Df tccd[6642:72c0940] [com.apple.TCC:access]"

    static func request(
        _ id: String, service: String, accessing: String, binary: String, preflight: Bool = false
    ) -> String {
        """
        \(header) AUTHREQ_CTX: msgID=\(id), function=TCCAccessRequest, service=\(service), \
        preflight=\(preflight ? "yes" : "no"), query=1, \
        client_dict=(null), daemon_dict=<private>
        \(header) AUTHREQ_ATTRIBUTION: msgID=\(id), attribution={accessing={TCCDProcess: identifier=\(accessing), \
        pid=20424, auid=501, euid=501, binary_path=\(binary)}, requesting={TCCDProcess: \
        identifier=com.apple.sandboxd, pid=87390, auid=0, euid=0, binary_path=/usr/libexec/sandboxd}, },
        \(header) AUTHREQ_SUBJECT: msgID=\(id), subject=\(accessing),
        """
    }

    @Test func findsARequestOfOsmatesdByItsMessage() {
        let log = Self.request(
            "14326.3168", service: "kTCCServiceSystemPolicyDownloadsFolder", accessing: "com.osmates.OSMates.Daemon",
            binary: "/Applications/OSMates.app/Contents/Helpers/osmatesd")

        let found = PrivacyLog.requests(in: log)

        #expect(found.count == 2)
        #expect(found.allSatisfy { $0.contains("msgID=14326.3168") })
    }

    // osmatesd cloning a handed file in Downloads, on macOS 27: the request for the folder never reached the log.
    @Test func findsTheFullDiskAccessCheckBeforeAFolderRequest() {
        let log = """
            \(Self.header) AUTHREQ_CTX: msgID=87390.184720, function=TCCAccessRequest, \
            service=kTCCServiceSystemPolicyAllFiles, preflight=yes, query=1, client_dict=(null), daemon_dict=<private>
            \(Self.header) AUTHREQ_ATTRIBUTION: msgID=87390.184720, attribution={accessing={TCCDProcess: \
            identifier=com.osmates.OSMates.Daemon, pid=60471, auid=501, euid=501, \
            binary_path=/Applications/OSMates.app/Contents/Helpers/osmatesd}, requesting={TCCDProcess: \
            identifier=com.apple.sandboxd, pid=87390, auid=0, euid=0, binary_path=/usr/libexec/sandboxd}, },
            \(Self.header) AUTHREQ_SUBJECT: msgID=87390.184720, subject=com.osmates.OSMates,
            """

        let found = PrivacyLog.requests(in: log)

        #expect(found.count == 1 && found[0].contains("AUTHREQ_ATTRIBUTION"))
    }

    @Test func findsAWorkerByItsExecutableOnARemovableVolume() {
        let log = Self.request(
            "1.2", service: "kTCCServiceSystemPolicyRemovableVolumes", accessing: "com.osmates.OSMates.Worker",
            binary: "/Applications/OSMates.app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker")

        #expect(PrivacyLog.requests(in: log).count == 2)
    }

    // A worker that reads macOS's answer for the microphone, as `vm info` does, asks the person nothing: without
    // preflights it is left out, and a request that can prompt is found.
    @Test func leavesOutPreflightsWhenAsked() {
        let worker = "/Applications/OSMates.app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker"
        let read = Self.request(
            "74123.1", service: "kTCCServiceMicrophone", accessing: "com.osmates.OSMates.Worker", binary: worker,
            preflight: true)
        let asked = Self.request(
            "74123.2", service: "kTCCServiceMicrophone", accessing: "com.osmates.OSMates.Worker", binary: worker)

        #expect(PrivacyLog.requests(in: read, for: ["kTCCServiceMicrophone"], preflights: false).isEmpty)
        #expect(PrivacyLog.requests(in: read, for: ["kTCCServiceMicrophone"]).count == 2)
        #expect(PrivacyLog.requests(in: asked, for: ["kTCCServiceMicrophone"], preflights: false).count == 2)
    }

    // Group run 6's W1 (w1-tcc-194709.txt): tccd's policy line names the worker and the service without a msgID, on the
    // thread of the preflight before it; a forwarded preflight comes back on the first thread.
    static let workerPath =
        "/Applications/OSMates.app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker"

    static func microphone(_ id: String, thread: String, preflight: Bool) -> String {
        """
        2026-10-29 19:47:09.772 Df tccd[59929:\(thread)] [com.apple.TCC:access] AUTHREQ_CTX: msgID=\(id), \
        function=TCCAccessRequest, service=kTCCServiceMicrophone, preflight=\(preflight ? "yes" : "no"), query=1, \
        client_dict=(null), daemon_dict=<private>
        2026-10-29 19:47:09.787 E  tccd[59929:\(thread)] [com.apple.TCC:access] Prompting policy for hardened runtime; \
        service: kTCCServiceMicrophone requires entitlement com.apple.security.device.audio-input but it is missing \
        for requesting={TCCDProcess: identifier=com.osmates.OSMates.Worker, pid=77825, auid=501, euid=501, \
        binary_path=\(workerPath)},
        """
    }

    @Test func leavesOutThePolicyLineOfAPreflight() {
        let log = [
            Self.microphone("77825.3", thread: "1e45b43", preflight: true),
            Self.microphone("77825.4", thread: "1e472fb", preflight: true),
            """
            2026-10-29 19:47:14.369 Df tccd[59922:1e45cbf] [com.apple.TCC:access] FORWARD: to=com.apple.tccd/501, \
            request: {
            \tservice="kTCCServiceMicrophone"
            \tpreflight=true
            \tTCCD_MSG_ID="797.2187"
            }
            """,
            Self.microphone("797.2187", thread: "1e45b43", preflight: true),
        ].joined(separator: "\n")

        #expect(PrivacyLog.requests(in: log, for: ["kTCCServiceMicrophone"], preflights: false).isEmpty)
        #expect(PrivacyLog.requests(in: log, for: ["kTCCServiceMicrophone"]).count == 3)
        let asked = Self.microphone("77825.5", thread: "1e45b43", preflight: false)
        #expect(
            PrivacyLog.requests(in: log + "\n" + asked, for: ["kTCCServiceMicrophone"], preflights: false).count == 1)
    }

    // MG-14's probe 2: the framework's service preflights the microphone at the start of a run whose output has a sink,
    // as the requesting process, with the process that configured the machine as the responsible one, here the
    // worker (ADR-0144).
    static func frameworkMicrophone(_ id: String, preflight: Bool) -> String {
        """
        2026-11-03 16:25:39.566 Df tccd[54576:48804b4] [com.apple.TCC:access] AUTHREQ_CTX: msgID=\(id), \
        function=<private>, service=kTCCServiceMicrophone, preflight=\(preflight ? "yes" : "no"), query=1, \
        client_dict=(null), daemon_dict=<private>
        2026-11-03 16:25:39.566 Df tccd[54576:48804b4] [com.apple.TCC:access] AUTHREQ_ATTRIBUTION: msgID=\(id), \
        attribution={responsible={TCCDProcess: identifier=com.osmates.OSMates.Worker, pid=95461, auid=501, euid=501, \
        binary_path=\(workerPath)}, requesting={TCCDProcess: identifier=com.apple.Virtualization.VirtualMachine, \
        pid=39040, auid=501, euid=501, binary_path=/System/Library/Frameworks/Virtualization.framework/Versions/A/\
        XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/\
        com.apple.Virtualization.VirtualMachine}, },
        """
    }

    @Test func findsTheFrameworksMicrophoneRequestOnlyWhenItCanPrompt() {
        let services = ["kTCCServiceMicrophone"]
        let processes = [PrivacyLog.frameworkService]
        let read = Self.frameworkMicrophone("39040.2", preflight: true)
        let asked = Self.frameworkMicrophone("39040.3", preflight: false)

        #expect(PrivacyLog.requests(in: read, by: processes, for: services, preflights: false).isEmpty)
        #expect(PrivacyLog.requests(in: read, by: processes, for: services).count == 1)
        #expect(PrivacyLog.requests(in: asked, by: processes, for: services, preflights: false).count == 1)
        #expect(PrivacyLog.osmatesdWorkersAndFramework.contains(PrivacyLog.frameworkService))
    }

    @Test func leavesOutOtherProcessesAndOtherServices() {
        let log = [
            Self.request(
                "1.1", service: "kTCCServiceSystemPolicyDownloadsFolder", accessing: "com.apple.GamePolicyAgent",
                binary: "/usr/libexec/GamePolicyAgent"),
            Self.request(
                "1.2", service: "kTCCServiceSystemPolicyAppDataDetailed", accessing: "com.osmates.OSMates.Daemon",
                binary: "/Applications/OSMates.app/Contents/Helpers/osmatesd"),
            // The app opens the file the person chose, and may be asked.
            Self.request(
                "1.3", service: "kTCCServiceSystemPolicyDownloadsFolder", accessing: "com.osmates.OSMates",
                binary: "/Applications/OSMates.app/Contents/MacOS/OSMates"),
        ].joined(separator: "\n")

        #expect(PrivacyLog.requests(in: log).isEmpty)
    }

    @Test func findsAPolicyLineThatNamesBoth() {
        let log =
            "\(Self.header) Policy disallows prompt for Sub:{com.osmates.OSMates.Daemon}Resp:{TCCDProcess: "
            + "identifier=com.osmates.OSMates.Daemon}; access to kTCCServiceSystemPolicyDownloadsFolder denied"

        #expect(PrivacyLog.requests(in: log) == [log])
    }

    @Test func namesOnlyRunningMachinesWithShares() {
        func machine(_ name: String, _ state: VirtualMachineState, shares: [SharedFolder]?) -> ListedMachine {
            let id = VirtualMachineID()
            return ListedMachine(
                status: VirtualMachineStatus(id: id, name: name, state: state),
                configuration: shares.map {
                    MachineConfiguration(
                        id: id, name: name, operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30,
                        diskSize: 64 << 30, network: nil, account: GuestAccount(user: "dat"), shares: $0)
                })
        }
        let work = [SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/Downloads/work"))]
        let listing = LibraryListing(machines: [
            machine("serving", .running, shares: work),
            machine("starting", .starting, shares: work),
            machine("stopped", .stopped, shares: work),
            machine("unshared", .running, shares: []),
            machine("from-a-file", .running, shares: nil),
        ])

        #expect(PrivacyLog.machinesServingShares(in: listing) == ["serving", "starting"])
    }
}
