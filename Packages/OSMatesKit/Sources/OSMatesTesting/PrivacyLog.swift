import Foundation
import OSMatesDomain

// Requests for protected folders and volumes in the privacy daemon's log, as `log show --style compact` prints its
// subsystem com.apple.TCC. tccd puts a request's service on its AUTHREQ_CTX line and the process on the
// AUTHREQ_ATTRIBUTION and AUTHREQ_SUBJECT lines with the same msgID; a few policy lines carry both (ADR-0047).
public enum PrivacyLog {
    // osmatesd and the workers, by identifier and by executable: neither may be asked for a person's files.
    public static let osmatesdAndWorkers = [
        "com.osmates.OSMates.Daemon", "com.osmates.OSMates.Worker", "/osmatesd", "/OSMatesWorker",
    ]

    // Virtualization.framework's service runs a machine's sound device, and asks for the microphone itself, with the
    // process that configured the machine as the responsible one (ADR-0144).
    public static let frameworkService = "com.apple.Virtualization.VirtualMachine"
    public static let osmatesdWorkersAndFramework = osmatesdAndWorkers + [frameworkService]

    // sandboxd asks about Full Disk Access first, in a line of its own, before it asks the person for a folder,
    // whose line can be missing.
    public static let fileServices = [
        "kTCCServiceSystemPolicyAllFiles", "kTCCServiceSystemPolicyDownloadsFolder",
        "kTCCServiceSystemPolicyDesktopFolder", "kTCCServiceSystemPolicyDocumentsFolder",
        "kTCCServiceSystemPolicyRemovableVolumes", "kTCCServiceSystemPolicyNetworkVolumes",
    ]

    // The lines that show one of `processes` asking for one of `services`. Without `preflights`, only requests that can
    // prompt count, not a read of the answer such as AVAudioApplication's `recordPermission`. tccd logs a policy line
    // of a request after its AUTHREQ_CTX, on the same thread, without the msgID.
    public static func requests(
        in log: String, by processes: [String] = osmatesdAndWorkers, for services: [String] = fileServices,
        preflights: Bool = true
    ) -> [String] {
        let lines = log.split(whereSeparator: \.isNewline).map(String.init)
        let asked = Set(
            lines.compactMap { line in
                line.contains("AUTHREQ_CTX:") && services.contains(where: line.contains)
                    && (preflights || line.contains("preflight=no")) ? messageID(of: line) : nil
            })
        var found: [String] = []
        var preflightOnThread: [String: Bool] = [:]
        for line in lines {
            if line.contains("AUTHREQ_CTX:"), let thread = thread(of: line) {
                preflightOnThread[thread] = line.contains("preflight=yes")
            }
            guard processes.contains(where: line.contains) else { continue }
            if line.contains("AUTHREQ_ATTRIBUTION:") || line.contains("AUTHREQ_SUBJECT:") {
                if messageID(of: line).map(asked.contains) == true { found.append(line) }
            } else if services.contains(where: line.contains),
                preflights || thread(of: line).flatMap({ preflightOnThread[$0] }) != true
            {
                found.append(line)
            }
        }
        return found
    }

    static func messageID(of line: String) -> String? {
        guard let start = line.range(of: "msgID=")?.upperBound else { return nil }
        return String(line[start...].prefix { $0 != "," && !$0.isWhitespace })
    }

    // The logging process and thread, as `tccd[59929:1e45b43]`.
    static func thread(of line: String) -> String? {
        line.firstMatch(of: /\S+\[[0-9]+:[0-9a-f]+\]/).map { String($0.output) }
    }

    // Once the canary resets the workers' decisions, a running machine's worker asks again for a share in a
    // protected folder or on another volume, which fails the canary (ADR-0043).
    public static func machinesServingShares(in listing: LibraryListing) -> [String] {
        listing.machines.filter { !$0.status.state.isFinal && $0.configuration?.shares.isEmpty == false }
            .map(\.status.name)
    }

    // The arguments of `/usr/bin/log` that print the privacy daemon's log since `start`, with a few seconds more for
    // the clocks.
    public static func showArguments(since start: Date) -> [String] {
        let seconds = Int(Date.now.timeIntervalSince(start).rounded(.up)) + 5
        return ["show", "--last", "\(seconds)s", "--style", "compact", "--predicate", "subsystem == \"com.apple.TCC\""]
    }
}
