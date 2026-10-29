// Idle sleep assertions as `pmset -g assertions` lists them by owning process: an owner line, `pid N(name): [...]
// Type named: "..."`, then its details on lines that start with a tab. coreaudiod owns the assertions of Core Audio's
// clients, and a detail line names the client as `Created for PID: N.` (ADR-0099).
public enum PowerAssertions {
    static let idleSleep = ["PreventUserIdleSystemSleep", "PreventUserIdleSleep"]

    // The assertions that keep the Mac from idle sleep for `pid`: its own, and coreaudiod's created for it.
    public static func idleSleep(in listing: String, for pid: Int32) -> [String] {
        var blocks: [[Substring]] = []
        var inBlock = false
        for line in listing.split(separator: "\n") {
            if line.drop(while: { $0 == " " }).hasPrefix("pid ") {
                blocks.append([line])
                inBlock = true
            } else if inBlock, line.hasPrefix("\t") {
                blocks[blocks.count - 1].append(line)
            } else {
                inBlock = false
            }
        }
        return blocks.filter { block in
            let owner = block[0]
            guard idleSleep.contains(where: { owner.contains("\($0) named:") }) else { return false }
            return owner.contains("pid \(pid)(")
                || owner.contains("(coreaudiod):")
                    && block.dropFirst().contains { $0.contains("Created for PID: \(pid).") }
        }.map { $0.joined(separator: "\n") }
    }

    // The worker's own assertion for a machine that keeps the Mac awake (ADR-0109).
    public static func workerKeepsAwake(in listing: String, for pid: Int32) -> [String] {
        idleSleep(in: listing, for: pid).filter {
            $0.contains("pid \(pid)(") && $0.contains("PreventUserIdleSystemSleep named: \"OSMates keeps the Mac awake")
        }
    }
}
