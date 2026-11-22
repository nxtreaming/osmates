import Foundation
import OSMatesDomain
import Testing

// ADR-0198: Ubuntu's uvcvideo streams OSMates Camera, with a Debug worker's TestCamera pattern in place of the Mac's
// camera, so the frames are known and macOS is never asked. The probe installs v4l-utils, and the kernel's extra
// modules where uvcvideo is one of them, over the machine's network.
extension IntegrationTests.HypervisorEngine {
    static let testCamera = (domain: "com.osmates.OSMates.Worker", key: "TestCamera")

    @Test(.timeLimit(.minutes(20)))
    func streamsTheCamera() async throws {
        let environment = try #require(environment)
        let probe = #"""
            systemctl mask --runtime --now serial-getty@ttyAMA0.service
            say() { printf '%s\n' "$*" > /dev/ttyAMA0; }
            for d in /sys/bus/usb/devices/*; do
              [ "$(cat "$d/idProduct" 2>/dev/null)" = 0007 ] && say "CAMERA usb $(cat "$d/idVendor"):0007 $(cat "$d/product")"
            done
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -q > /tmp/apt.log 2>&1
            apt-get install -y -q v4l-utils >> /tmp/apt.log 2>&1
            apt=$?
            # The extra modules are a package of their own only on some of Ubuntu's kernels.
            if [ "$apt" = 0 ] && ! modinfo uvcvideo > /dev/null 2>&1; then
              apt-get install -y -q "linux-modules-extra-$(uname -r)" >> /tmp/apt.log 2>&1
              apt=$?
            fi
            [ "$apt" = 0 ] || tail -n 20 /tmp/apt.log | while IFS= read -r line; do say "CAMERA apt: $line"; done
            say "CAMERA apt $apt"
            modprobe uvcvideo
            sleep 3
            say "CAMERA name $(cat /sys/class/video4linux/video0/name)"
            v4l2-ctl -d /dev/video0 --list-formats-ext | while IFS= read -r line; do say "FORMATS $line"; done
            v4l2-ctl -d /dev/video0 --set-fmt-video=width=640,height=480,pixelformat=YUYV \
              --stream-mmap --stream-count=30 --stream-to=/tmp/yuyv.raw
            say "CAMERA yuyv $? $(stat -c %s /tmp/yuyv.raw)"
            python3 - <<'PY'
            data = open('/tmp/yuyv.raw', 'rb').read()[-640 * 480 * 2:]
            row = 240 * 640 * 2
            left = sum(data[row + x * 2] for x in range(0, 320)) / 320
            right = sum(data[row + x * 2] for x in range(320, 640)) / 320
            print(f'CAMERA halves left={left:.0f} right={right:.0f}', file=open('/dev/ttyAMA0', 'w'))
            PY
            v4l2-ctl -d /dev/video0 --set-fmt-video=width=1280,height=720,pixelformat=MJPG \
              --stream-mmap --stream-count=5 --stream-to=/tmp/mjpeg.raw
            say "CAMERA mjpeg $? $(head -c 2 /tmp/mjpeg.raw | od -An -tx1 | tr -d ' ')"
            say CAMERA-STREAMED
            while [ -e /sys/class/video4linux/video0 ]; do sleep 1; done
            say "CAMERA gone"
            """#
        let id = VirtualMachineID()
        let defaults = URL(filePath: "/usr/bin/defaults")
        try environment.run(
            defaults, "write", Self.testCamera.domain, Self.testCamera.key, "-array-add", id.description)
        defer { _ = try? environment.run(defaults, "delete", Self.testCamera.domain, Self.testCamera.key) }
        let (spec, files) = try await environment.startEngineLinux(
            named: "uefi-camera", running: probe, network: .nat(macAddress: .randomLocallyAdministered()),
            memorySize: 2 << 30, machine: id, camera: CameraSettings(on: true))
        defer { remove(files) }
        defer { environment.stop(spec) }

        func lines() -> [String] {
            Self.text(of: environment.console(of: spec)).split(separator: "\n").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
        }
        #expect(
            try await environment.eventually(timeout: .seconds(900)) { lines().contains("CAMERA-STREAMED") },
            "\(lines().suffix(40))")
        let report = lines()
        #expect(report.contains("CAMERA usb 1209:0007 OSMates Camera"), "\(report)")
        #expect(report.contains("CAMERA apt 0"), "\(report)")
        #expect(report.contains("CAMERA name OSMates Camera"), "\(report)")
        #expect(report.contains { $0.contains("'MJPG' (Motion-JPEG") }, "\(report)")
        #expect(report.contains { $0.contains("'YUYV' (YUYV 4:2:2)") }, "\(report)")
        #expect(report.contains { $0.contains("Size: Discrete 1920x1080") }, "\(report)")
        #expect(report.contains("CAMERA yuyv 0 \(30 * 640 * 480 * 2)"), "\(report)")
        let halves = try #require(report.first { $0.hasPrefix("CAMERA halves") })
        let measured = try #require(halves.firstMatch(of: /left=([0-9]+) right=([0-9]+)/), "\(halves)")
        #expect((Int(measured.1) ?? 0) > 200 && (Int(measured.2) ?? 255) < 40, "\(halves)")
        #expect(report.contains("CAMERA mjpeg 0 ffd8"), "\(report)")

        let info = try environment.info(of: spec.name)
        #expect(
            info.camera?.settings.on == true && (info.camera?.frames ?? 0) >= 35, "\(String(describing: info.camera))")

        // Turned off, the camera leaves the guest at once.
        try environment.run(environment.cli, "vm", "set", spec.name, "--no-camera")
        #expect(
            try await environment.eventually(timeout: .seconds(30)) { lines().contains("CAMERA gone") },
            "\(lines().suffix(10))")
    }
}
