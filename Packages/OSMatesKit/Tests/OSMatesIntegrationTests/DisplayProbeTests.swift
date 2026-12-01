import Darwin
import Foundation
import OSMatesDomain
import Testing

// Display capture: what OSMates sees of a Virtualization.framework machine's display with its window shown and never
// shown, while the guest is still and while it scrolls, and whether the disk image's modification time follows a
// guest's write (ADR-0071). It logs and asserts only that each state ran; OSMATES_DISPLAY_PROBE=1 runs it.
extension IntegrationTests {
    @Suite(.serialized) struct DisplayProbe {
        let environment = IntegrationEnvironment.current

        func sample(_ name: String, for seconds: Int, in environment: IntegrationEnvironment) async throws -> String {
            var frames: [FrameID] = []
            var undrawn = 0
            for _ in 0..<seconds {
                let display = try environment.info(of: name).display
                if let frame = display?.frame { frames.append(frame) }
                if display?.undrawn != nil { undrawn += 1 }
                try await Task.sleep(for: .seconds(1))
            }
            let changes = zip(frames, frames.dropFirst()).filter { $0 != $1 }.count
            return "\(seconds) looks, frames \(frames.first.map(String.init(describing:)) ?? "none") to "
                + "\(frames.last.map(String.init(describing:)) ?? "none"), \(changes) changes, \(undrawn) undrawn"
        }

        func modified(_ file: URL) -> timespec? {
            var status = stat()
            return stat(file.path, &status) == 0 ? status.st_mtimespec : nil
        }

        @Test(
            .enabled(
                if: IntegrationEnvironment.setting("OSMATES_DISPLAY_PROBE") == "1", "Set OSMATES_DISPLAY_PROBE=1."),
            .timeLimit(.minutes(20)))
        func logsWhatItSeesOfTheDisplay() async throws {
            let environment = try #require(environment)
            let name = "display-probe-\(UUID().uuidString.prefix(6).lowercased())"
            // Ubuntu: Debian's cloud kernel leaves the EFI stub's screen and has no USB keyboard or pointer.
            try environment.run(
                environment.cli, "vm", "create", name, "--image", "ubuntu-26.04", "--memory", "2G", "--display",
                "1280x800",
                "--user", "osmates")
            defer { environment.remove(name) }
            let scroll = "for i in $(seq 1 400); do echo PROBE-$i > /dev/tty1; sleep 0.05; done"

            for window in [["--no-window"], []] {
                _ = try? environment.run(environment.cli, "vm", "stop", name)
                _ = try await environment.eventually(timeout: .seconds(120)) {
                    try environment.info(of: name).status.state.isFinal
                }
                try IntegrationEnvironment.run(environment.cli, ["vm", "start", name, "--wait", "agent"] + window)
                let state = window.isEmpty ? "shown" : "never shown"
                print("Unattended probe, \(state), still: \(try await sample(name, for: 30, in: environment))")
                try IntegrationEnvironment.run(
                    environment.cli, ["vm", "exec", "--detach", name, "--", "sh", "-c", scroll])
                print("Unattended probe, \(state), scrolling: \(try await sample(name, for: 20, in: environment))")
            }

            let id = try environment.info(of: name).status.id
            let disk = MachineBundle(library: IntegrationTests.CloudImages.library, id: id).rootDisk
            let before = modified(disk)
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "dd", "if=/dev/zero", "of=/var/tmp/p", "bs=1M", "count=8",
                "conv=fsync")
            try await Task.sleep(for: .seconds(2))
            let after = modified(disk)
            print(
                "Unattended probe, disk.img modified \(before.map { "\($0.tv_sec).\($0.tv_nsec)" } ?? "-") before and "
                    + "\(after.map { "\($0.tv_sec).\($0.tv_nsec)" } ?? "-") 2 s after dd conv=fsync")
            #expect(before != nil && after != nil)
        }
    }
}
