// This Mac as its account knows it. The hardware UUID the ID is derived from never leaves the Mac.
public protocol HostIdentity: Sendable {
    // 64 lowercase hex, the same for every user of this Mac and across installs.
    var machineID: String { get throws }
    // Read again each time, since the person may rename the Mac; nil when macOS has none.
    var computerName: String? { get }
}
