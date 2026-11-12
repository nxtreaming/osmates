import Foundation
import OSMatesDomain
import Testing

// Ubuntu on the engine reads the EDID through the virtio GPU's GET_EDID: at 1920 x 1200 the base block prefers 60 Hz
// and a CTA-861 extension adds 120 Hz, which Linux lists as a second mode of the size (ADR-0189).
extension IntegrationTests.HypervisorEngine {
    static let refreshProbe = #"""
        systemctl is-system-running --wait > /dev/null 2>&1
        modprobe virtio_gpu 2> /dev/null
        for _ in $(seq 60); do
          edid=$(ls /sys/class/drm/card*-Virtual-1/edid 2> /dev/null | head -1)
          [ -n "$edid" ] && [ -s "$edid" ] && break
          sleep 1
        done
        echo "OSMATES-EDID $(base64 -w0 "$edid")" > /dev/ttyAMA0
        echo "OSMATES-MODES $(tr '\n' ' ' < "$(dirname "$edid")/modes")" > /dev/ttyAMA0
        """#

    @Test(.timeLimit(.minutes(15)))
    func ubuntuListsTheSizeAt120Hz() async throws {
        let environment = try #require(environment)
        let (spec, files) = try await environment.startEngineLinux(
            named: "engine-refresh", display: DisplaySpec(width: 1920, height: 1200), running: Self.refreshProbe,
            network: nil)
        defer { remove(files) }
        defer { environment.stop(spec) }
        try #require(
            try await environment.eventually(timeout: .seconds(300)) {
                Self.text(of: environment.console(of: spec)).contains("OSMATES-MODES")
            }, "\(Self.text(of: environment.console(of: spec)).suffix(3000))")
        let console = Self.text(of: environment.console(of: spec))
        Attachment.record(console, named: "\(spec.name)-console.txt")
        let encoded = try #require(console.firstMatch(of: /OSMATES-EDID ([A-Za-z0-9+\/=]+)/), "\(console.suffix(3000))")
        let edid = [UInt8](try #require(Data(base64Encoded: String(encoded.1))))
        #expect(edid.count == 256 && edid[126] == 1, "two blocks: \(edid.count) bytes")
        #expect(edid.prefix(128).reduce(0, &+) == 0 && edid.dropFirst(128).reduce(0, &+) == 0, "both checksums")
        #expect(Array(edid.dropFirst(128).prefix(4)) == [0x02, 0x03, 0x04, 0x02], "CTA-861 version 3, no data blocks")
        // The extension's timing: 317.00 MHz over 2080 by 1271, 119.91 Hz.
        #expect(Array(edid.dropFirst(132).prefix(2)) == [0xD4, 0x7B])
        let modes = try #require(console.firstMatch(of: /OSMATES-MODES ([^\n]*)/))
        let sized = modes.1.split(separator: " ").filter { $0 == "1920x1200" }
        #expect(sized.count == 2, "the size at 60 and at 120 Hz: \(modes.1)")
    }
}
