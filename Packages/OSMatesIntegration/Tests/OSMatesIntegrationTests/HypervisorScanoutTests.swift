import Foundation
import OSMatesDomain
import Testing

// Ubuntu on the engine with two displays: its virtio_gpu driver finds two connected outputs with their own EDIDs, its
// console moves from the ramfb to the GPU (ADR-0057), and the host reads each display by its index (ADR-0188).
extension IntegrationTests.HypervisorEngine {
    static let scanoutProbe = #"""
        systemctl is-system-running --wait > /dev/null 2>&1
        modprobe virtio_gpu 2> /dev/null
        for _ in $(seq 60); do
          second=$(ls -d /sys/class/drm/card*-Virtual-2 2> /dev/null | head -1)
          [ -n "$second" ] && [ "$(cat "$second/status")" = connected ] && break
          sleep 1
        done
        first=$(ls -d /sys/class/drm/card*-Virtual-1 2> /dev/null | head -1)
        for output in "$first" "$second"; do
          line="OSMATES-OUTPUT $(basename "$output") $(cat "$output/status")"
          echo "$line $(head -1 "$output/modes") $(wc -c < "$output/edid")" > /dev/ttyAMA0
        done
        others=$(ls -d /sys/class/drm/card*-* 2> /dev/null | grep -v -- '-Virtual-' | xargs -r -n 1 basename)
        echo "OSMATES-OTHERS $(echo $others)." > /dev/ttyAMA0
        echo "OSMATES-CONSOLE $(cat /sys/class/graphics/fb*/name | tr '\n' ' ')." > /dev/ttyAMA0
        sleep 2
        echo "OSMATES-OUTPUTS-DONE" > /dev/ttyAMA0
        """#

    @Test(.timeLimit(.minutes(15)))
    func ubuntuDrivesTwoScanouts() async throws {
        let environment = try #require(environment)
        let (spec, files) = try await environment.startEngineLinux(
            named: "engine-scanouts", display: DisplaySpec(width: 1280, height: 800), running: Self.scanoutProbe,
            network: nil, displayCount: 2)
        defer { remove(files) }
        defer { environment.stop(spec) }
        try #require(
            try await environment.eventually(timeout: .seconds(300)) {
                Self.text(of: environment.console(of: spec)).contains("OSMATES-OUTPUTS-DONE")
            }, "\(Self.text(of: environment.console(of: spec)).suffix(3000))")
        let console = Self.text(of: environment.console(of: spec))
        Attachment.record(console, named: "\(spec.name)-console.txt")
        let outputs = console.matches(of: /OSMATES-OUTPUT (\S+) (\S+) (\S+) (\d+)/).map {
            (name: String($0.1), status: String($0.2), mode: String($0.3), edid: Int($0.4) ?? 0)
        }
        #expect(outputs.count == 2, "\(console.suffix(2000))")
        #expect(outputs.allSatisfy { $0.status == "connected" && $0.mode == "1280x800" && $0.edid >= 128 })
        let others = console.firstMatch(of: /OSMATES-OTHERS ([^.\r\n]*)\./).map { String($0.1) } ?? "no line"
        #expect(others.isEmpty, "outputs beside the GPU's: \(others)")
        let framebuffers = console.firstMatch(of: /OSMATES-CONSOLE ([^.\r\n]*)\./).map { String($0.1) } ?? "no line"
        #expect(
            framebuffers.contains("virtio") && !framebuffers.contains("simpledrm"),
            "the console's framebuffers: \(framebuffers)")

        let folder = FileManager.default.temporaryDirectory.appending(path: "scanouts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for display in 0..<2 {
            let file = folder.appending(path: "display-\(display).png")
            let said = try environment.run(
                environment.cli, "vm", "screenshot", spec.id.description, "--display", "\(display)", "--output",
                file.path)
            #expect(said.contains("1280 x 800"), "display \(display): \(said)")
            if display == 1 {
                #expect(said.contains("display 1 of"), "\(said)")
            }
        }
        #expect(throws: (any Error).self, "the machine has no display 2") {
            try environment.run(environment.cli, "vm", "screenshot", spec.id.description, "--display", "2")
        }
    }
}
