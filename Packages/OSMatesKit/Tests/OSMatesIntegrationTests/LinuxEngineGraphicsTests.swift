import Foundation
import ImageIO
import OSMatesDomain
import Testing

// 3D acceleration on the engine with Debian 13's stock drivers (ADR-0193): OpenGL ES through virgl on ANGLE; the first
// start on the Mac's 16 KiB pages, where the driver without blob alignment gets no Venus and the machine records that
// it needs 4 KiB pages, and Vulkan through Venus from the next start; kmscube and glmark2 on the GPU's scanout, a
// screenshot at the display's size, no suspend and no memory snapshot; and a renderer that does not start leaves the
// run on the 2D GPU.
extension IntegrationTests.LinuxOnTheEngine {
    static let failingRenderers = (domain: "com.osmates.OSMates.Worker", key: "TestFailingGPURenderers")

    // The card of the virtio GPU, beside the firmware's framebuffer, which Linux keeps as a card of its own.
    static let virtioCard =
        "for card in /sys/class/drm/card[0-9]; do readlink \"$card/device/driver\" | grep -q virtio "
        + "&& echo /dev/dri/${card##*/}; done"

    // glmark2's whole run, cut at 9 minutes: a command of these tests ends at 10.
    static let benchmark = "timeout 540"

    @Test(.timeLimit(.minutes(50)))
    func drawsWithTheMacsGPU() async throws {
        let environment = try #require(environment)
        let name = "it-engine-3d-\(UUID().uuidString.prefix(6).lowercased())"
        try environment.run(
            environment.cli, "vm", "create", name, "--image", "debian-13", "--engine", "hypervisor", "--display",
            "1600x900", "--3d", "--memory", "4G", "--disk", "8G", "--user", "osmates", timeout: .seconds(2700))
        defer { environment.remove(name) }
        #expect(try environment.stored(name).acceleratedGraphics == true)
        let facts = try #require(try environment.info(of: name).engine)
        #expect(facts.engine == .hypervisor && !facts.has.contains(.memorySnapshots), "\(facts)")

        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let features = try environment.guestOutput(name, "sh", "-c", "dmesg | grep -F '[drm] features'")
        #expect(features.contains("+virgl") && features.contains("+resource_blob"), "\(features)")
        #expect(features.contains("+host_visible") && features.contains("+context_init"), "\(features)")
        #expect(!features.contains("+blob_alignment"), "Linux 6.12 has no blob alignment: \(features)")
        #expect(try environment.stored(name).fourKiBPages == true, "recorded once the driver started")
        let told = try environment.run(environment.cli, "vm", "events", name)
        #expect(told.contains("Vulkan on the Mac's GPU"), "\(told)")
        _ = try environment.guestOutput(
            name, "sh", "-c",
            "apt-get update -q >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -q mesa-utils "
                + "mesa-utils-bin mesa-vulkan-drivers vulkan-tools kmscube glmark2-es2-drm libdrm-tests >/dev/null")
        let first = try environment.guestOutput(name, "sh", "-c", "vulkaninfo --summary 2>&1 || true")
        #expect(!first.contains("Venus"), "16 KiB pages need blob alignment: \(first)")

        // The next start maps the guest's addresses in 4 KiB pages, where Venus runs for this driver.
        try await environment.stopsAndWaits(name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        // eglinfo exits with the number of platforms it could not open, and a console has no Wayland or X11 display;
        // the surfaceless platform renders on the virtio GPU's render node.
        let egl = try environment.guestOutput(name, "eglinfo", "-B", "-p", "surfaceless")
        #expect(egl.contains("virgl (ANGLE"), "\(egl)")
        let vulkan = try environment.guestOutput(name, "sh", "-c", "vulkaninfo --summary 2>&1")
        #expect(vulkan.contains("Venus") && vulkan.contains("Apple"), "\(vulkan)")
        #expect(try environment.stored(name).fourKiBPages == true)

        // kmscube draws 300 frames on the virtio GPU's scanout and ends; it stops early on readable input.
        let card = try environment.guestOutput(name, "sh", "-c", Self.virtioCard)
        let cube = try environment.exec(
            name, ["sh", "-c", "mkfifo /tmp/kms && timeout -s INT 60 kmscube -D \(card) -c 300 <> /tmp/kms 2>&1"])
        let drawn = String(decoding: cube.standardOutput, as: UTF8.self)
        #expect(cube.exitCode == 0 && drawn.contains("virgl"), "\(drawn)")
        // glmark2 asks for alpha by default, so its surface is ARGB8888, which the virtio GPU's primary plane does not
        // list: each frame's mode set then fails with -22, and those lines fill the output's 256 KiB before the score.
        let marks = try environment.exec(
            name,
            [
                "sh", "-c",
                "\(Self.benchmark) glmark2-es2-drm --visual-config alpha=0 --winsys-options drm-device=\(card) 2>&1",
            ])
        let scores = String(decoding: marks.standardOutput, as: UTF8.self)
        let benchmarked = marks.exitCode == 0 && scores.contains("virgl (ANGLE") && scores.contains("glmark2 Score:")
        let ends =
            "exit \(marks.exitCode.map(String.init) ?? "-"), \(scores.utf8.count) bytes; the first 2000 characters: "
            + "\(scores.prefix(2000))\n...\nthe last 3000: \(scores.suffix(3000))"
        #expect(benchmarked, "\(ends)")
        if !benchmarked || scores.contains("Failed to set crtc") {
            // The kernel's view of one short run's mode set (drm.debug 0x4 is KMS), and the primary plane's formats.
            let debug = "/sys/module/drm/parameters/debug"
            let drm = try? environment.guestOutput(
                name, "sh", "-c",
                "echo 0x4 > \(debug); timeout 30 glmark2-es2-drm --visual-config alpha=0 --winsys-options "
                    + "drm-device=\(card) -b build:duration=1.0 >/dev/null 2>&1; echo 0 > \(debug); "
                    + "dmesg | grep -i drm | tail -n 150; echo; modetest -M virtio_gpu -p 2>&1 | head -n 120; true")
            Attachment.record(drm ?? "dmesg and modetest did not run", named: "\(name)-drm.txt")
        }

        let file = environment.workDirectory.appending(path: "\(name).png")
        try environment.run(environment.cli, "vm", "screenshot", name, "--output", file.path)
        let image = try #require(
            CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.width == 1600 && image.height == 900, "the scanout's own size")

        // The GPU's state is the renderer's: no suspend, no memory snapshot, and the machine runs on.
        let suspend = environment.failure(["vm", "suspend", name])
        #expect(suspend?.contains(AcceleratedGraphics.memoryNotSaved) == true, "\(suspend ?? "it suspended")")
        #expect(try environment.info(of: name).status.state == .running)
        let memory = environment.failure(["snapshot", "create", name, "--name", "with-memory", "--memory"])
        #expect(memory?.contains(AcceleratedGraphics.memoryNotSaved) == true, "\(memory ?? "it saved memory")")
        try environment.run(environment.cli, "snapshot", "create", name, "--name", "disks")

        // A renderer that does not start leaves the next run on the 2D GPU, which suspends.
        try await environment.stopsAndWaits(name)
        let id = try environment.stored(name).id
        try environment.run(
            URL(filePath: "/usr/bin/defaults"), "write", Self.failingRenderers.domain, Self.failingRenderers.key,
            "-array", id.description)
        defer {
            _ = try? environment.run(
                URL(filePath: "/usr/bin/defaults"), "delete", Self.failingRenderers.domain, Self.failingRenderers.key)
        }
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let fallback = try environment.guestOutput(name, "sh", "-c", "dmesg | grep -F '[drm] features' || true")
        #expect(!fallback.contains("+virgl"), "\(fallback)")
        try environment.run(environment.cli, "vm", "suspend", name)
        #expect(try environment.info(of: name).status.state == .suspended)
        try environment.run(environment.cli, "vm", "stop", name, "--discard")
        try environment.run(environment.cli, "vm", "delete", name)
    }
}

// Venus for a driver with blob alignment, Linux 7.2 and Mesa 26.2.4, on the Mac's 16 KiB pages and a Hyprland desktop:
// an Omarchy disk prepared on Virtualization.framework, with `nvme` in its initramfs, Mesa's Venus driver and the
// programs below installed (kmscube built from its source, which Omarchy does not package), has both (ADR-0166,
// ADR-0193).
// OSMATES_ENGINE_DESKTOP_DISK names that disk, OSMATES_ENGINE_DESKTOP_USER its desktop's user.
extension IntegrationTests.LinuxOnTheEngine {
    static var desktopDisk: URL? {
        ProcessInfo.processInfo.environment["OSMATES_ENGINE_DESKTOP_DISK"].map { URL(filePath: $0) }
    }

    @Test(.timeLimit(.minutes(40)), .enabled(if: desktopDisk != nil))
    func runsVulkanThroughVenusOnADesktop() async throws {
        let environment = try #require(environment)
        let source = try #require(Self.desktopDisk)
        let user = ProcessInfo.processInfo.environment["OSMATES_ENGINE_DESKTOP_USER"] ?? "osmates"
        let work = environment.workDirectory.appending(
            path: "engine-desktop-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let disk = work.appending(path: "disk.img")
        try FileManager.default.copyItem(at: source, to: disk)
        // With a place for its memory, so that the suspend's refusal below is the GPU's, not the spec file's.
        var (spec, _) = try await environment.makeFirmwareMachine(
            named: "it-engine-desktop", disks: [DiskSpec(image: disk)],
            network: .nat(macAddress: .randomLocallyAdministered()),
            display: DisplaySpec(width: 2880, height: 1800, scale: 2), cpuCount: 4, memorySize: 8 << 30,
            directory: work, suspension: work.appending(path: "suspension", directoryHint: .isDirectory))
        spec.guestSystem = .linux
        spec.acceleratedGraphics = true
        try JSONEncoder().encode(spec).write(to: work.appending(path: "spec.json"))
        defer { environment.stop(spec) }
        try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
        #expect(
            try await environment.eventually(timeout: .seconds(300), every: .seconds(5)) {
                (try? environment.exec(spec.name, ["true"]).exitCode) == 0
            }, "the agent answers on the engine: \(environment.console(of: spec).suffix(2000))")

        let features = try environment.guestOutput(spec.name, "sh", "-c", "dmesg | grep -F '[drm] features'")
        #expect(features.contains("+virgl") && features.contains("+blob_alignment"), "\(features)")
        let vulkan = try environment.guestOutput(
            spec.name, options: ["--user", user], "sh", "-c", "vulkaninfo --summary 2>&1")
        #expect(vulkan.contains("Venus") && vulkan.contains("Apple"), "\(vulkan)")
        // What DXVK and vkd3d-proton need of the host's KosmicKrisp, which Venus passes on (ADR-0193). Another
        // driver, such as llvmpipe, lists its own device after a `GPU<n>:` line of its own.
        let devices = try environment.guestOutput(
            spec.name, options: ["--user", user], "sh", "-c", "vulkaninfo 2>/dev/null")
        Attachment.record(devices, named: "vulkaninfo.txt")
        let venus =
            devices.split(separator: /(?m)^GPU\d+:$/).dropFirst().first { $0.contains(/deviceName += .*Venus/) } ?? ""
        #expect(!venus.isEmpty, "no Venus device")
        for feature in [
            "geometryShader", "fillModeNonSolid", "transformFeedback", "geometryStreams",
            "storageTexelBufferOffsetSingleTexelAlignment", "uniformTexelBufferOffsetSingleTexelAlignment",
        ] {
            #expect(venus.contains(try Regex("\\b\(feature) += true")), "\(feature) on the Venus device")
        }

        // The agent answers before Hyprland has opened its Wayland display.
        let display = ["sh", "-c", "ls /run/user/$(id -u)/wayland-?"]
        #expect(
            try await environment.eventually(timeout: .seconds(120), every: .seconds(2)) {
                (try? environment.exec(spec.name, display, options: ["--user", user]).exitCode) == 0
            }, "the desktop's Wayland display")

        // vkcube on the desktop's Wayland display, 600 frames presented through Mesa's software path.
        let wayland =
            "export XDG_RUNTIME_DIR=/run/user/$(id -u); "
            + "export WAYLAND_DISPLAY=$(basename $(ls $XDG_RUNTIME_DIR/wayland-? | head -1)); "
        let cube = try environment.exec(
            spec.name, ["sh", "-c", wayland + "timeout 60 vkcube --wsi wayland --c 600"], options: ["--user", user])
        #expect(cube.exitCode == 0, "\(String(decoding: cube.standardError, as: UTF8.self))")

        // OpenGL ES on the desktop's own platform, as its user.
        let egl = try environment.guestOutput(
            spec.name, options: ["--user", user], "sh", "-c", wayland + "eglinfo -B -p wayland")
        #expect(egl.contains("Wayland platform") && egl.contains("virgl (ANGLE"), "\(egl)")
        let marks = try environment.exec(
            spec.name, ["sh", "-c", wayland + "\(Self.benchmark) glmark2-es2-wayland 2>&1"], options: ["--user", user])
        let scores = String(decoding: marks.standardOutput, as: UTF8.self)
        #expect(
            marks.exitCode == 0 && scores.contains("virgl (ANGLE") && scores.contains("glmark2 Score:"),
            "\(scores.suffix(3000))")

        let file = environment.workDirectory.appending(path: "it-engine-desktop.png")
        try environment.run(environment.cli, "vm", "screenshot", spec.name, "--output", file.path)
        let image = try #require(
            CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.width == 2880 && image.height == 1800, "the scanout in the guest's pixels at scale 2")

        // kmscube needs the DRM master, which Hyprland gives up while another console shows.
        let console =
            "vt=$(fgconsole) && chvt 3 && sleep 2 && card=$(\(Self.virtioCard)) && mkfifo /tmp/kms "
            + "&& timeout -s INT 60 kmscube -D $card -c 300 <> /tmp/kms 2>&1; drawn=$?; chvt $vt; exit $drawn"
        let kms = try environment.exec(spec.name, ["sh", "-c", console])
        let drawn = String(decoding: kms.standardOutput, as: UTF8.self)
        #expect(kms.exitCode == 0 && drawn.contains("virgl"), "\(drawn)")

        let suspend = environment.failure(["vm", "suspend", spec.name])
        #expect(suspend?.contains(AcceleratedGraphics.memoryNotSaved) == true, "\(suspend ?? "it suspended")")
    }
}
