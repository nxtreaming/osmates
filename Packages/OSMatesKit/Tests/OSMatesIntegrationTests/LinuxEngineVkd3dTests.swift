import Foundation
import OSMatesDomain
import Testing

// Venus passes what the Direct3D 12 driver needs only as a whole, which no host run shows.
extension IntegrationTests.LinuxOnTheEngine {
    static let vkd3dVersion = "v3.1"
    static let mingwVersion = "v14.0.0"
    static let vkd3dFolder = "/opt/vkd3d-proton"
    static let d3d12Tests = "\(vkd3dFolder)/build/tests/d3d12"

    @Test(.timeLimit(.minutes(200)), .enabled(if: desktopDisk != nil))
    func runsVkd3dProtonsD3D12TestsThroughVenus() async throws {
        let environment = try #require(environment)
        let source = try #require(Self.desktopDisk)
        let user = ProcessInfo.processInfo.environment["OSMATES_ENGINE_DESKTOP_USER"] ?? "osmates"
        let work = environment.workDirectory.appending(
            path: "engine-vkd3d-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let disk = work.appending(path: "disk.img")
        try FileManager.default.copyItem(at: source, to: disk)
        // A disk image's machine takes no engine choice (ADR-0187).
        var (spec, _) = try await environment.makeFirmwareMachine(
            named: "it-engine-vkd3d", disks: [DiskSpec(image: disk)],
            network: .nat(macAddress: .randomLocallyAdministered()),
            display: DisplaySpec(width: 1280, height: 800), cpuCount: 4, memorySize: 8 << 30, directory: work)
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
        #expect(features.contains("+virgl"), "\(features)")
        let vulkan = try environment.guestOutput(
            spec.name, options: ["--user", user], "sh", "-c", "vulkaninfo --summary 2>&1")
        #expect(vulkan.contains("Venus") && vulkan.contains("Apple"), "\(vulkan)")

        try await buildsTheTests(in: spec.name, environment: environment)
        let results = try d3d12Results(in: spec.name, user: user, environment: environment)

        // What the driver gives Direct3D 12 through Venus: feature level 12_0 and tiled resources tier 2 (ADR-0193).
        let capabilities = results["capabilities", default: ""]
        #expect(capabilities.contains("Max feature level: 0xc000."), "\(capabilities)")
        #expect(capabilities.contains("Tiled resources tier 0x2."), "\(capabilities)")
        for line in capabilities.split(separator: "\n") {
            #expect(!line.contains("Lacking support for") && !line.contains("err:"), "\(line)")
        }
        for (test, output) in results.sorted(by: { $0.key < $1.key }) where test != "capabilities" {
            let ran = output.firstMatch(of: /d3d12: (\d+) tests executed \((\d+) failures/)
            #expect(ran != nil && ran?.output.2 == "0", "\(test): \(output.suffix(2000))")
            #expect(!output.contains("Failed to create"), "\(test): \(output.suffix(2000))")
            // A skip for a tier below 2 means vkd3d-proton saw no sparse residency; tier 3 and 4 skips are expected.
            #expect(
                !output.contains(/Tiled resources (Tier 2|TIER_2|not supported|are not supported)/),
                "\(test): \(output.suffix(2000))")
        }
        let kernel = try environment.guestOutput(
            spec.name, "sh", "-c", "dmesg | grep -E 'GPU hang|virtio_gpu.*ERROR' | tail -n 20 || true")
        #expect(kernel.isEmpty, "\(kernel)")
    }

    // Detached jobs, as a lost connection leaves them running; widl is mingw-w64's, as Arch Linux ARM has no Wine.
    private func buildsTheTests(in name: String, environment: IntegrationEnvironment) async throws {
        try await finishes(
            """
            exec 2>&1
            pacman -Sy --noconfirm --needed base-devel git meson ninja glslang || exit 1
            command -v widl > /dev/null || {
                cd /root && rm -rf mingw-w64 \
                    && git clone --depth 1 --branch \(Self.mingwVersion) https://github.com/mingw-w64/mingw-w64.git \
                    && cd mingw-w64/mingw-w64-tools/widl || exit 1
                ./configure --target=x86_64-w64-mingw32 --prefix=/usr/local > /root/widl-configure.log 2>&1 \
                    || { tail -30 /root/widl-configure.log; exit 1; }
                make -j4 > /root/widl.log 2>&1 || { tail -30 /root/widl.log; exit 1; }
                make install && ln -sf x86_64-w64-mingw32-widl /usr/local/bin/widl || exit 1
            }
            widl -V
            """, named: "packages", in: name, within: .seconds(2400), environment: environment)
        try await finishes(
            """
            exec 2>&1
            cd /opt && rm -rf vkd3d-proton \
                && git clone --recursive --depth 1 --branch \(Self.vkd3dVersion) \
                    https://github.com/HansKristian-Work/vkd3d-proton.git \
                && cd vkd3d-proton || exit 1
            meson setup build --buildtype release -Denable_tests=true -Denable_trace=true > setup.log 2>&1 \
                || { tail -30 setup.log; exit 1; }
            ninja -C build tests/d3d12 > build.log 2>&1 || { tail -30 build.log; exit 1; }
            """, named: "vkd3d-proton", in: name, within: .seconds(4800), environment: environment)
    }

    // A detached command that ends with exit 0. The test stops on any other end: every later step needs what it made.
    private func finishes(
        _ script: String, named title: String, in name: String, within limit: Duration,
        environment: IntegrationEnvironment
    ) async throws {
        let job = try environment.detach(name, ["sh", "-c", script])
        func status() throws -> JobStatus {
            try PublishedJSON.decoder().decode(
                JobStatus.self, from: Data(environment.run(environment.cli, "job", "status", job, "--json").utf8))
        }
        let ended = try await environment.eventually(timeout: limit, every: .seconds(15)) {
            try status().state.isFinal
        }
        let output = (try? environment.run(environment.cli, "job", "output", job)) ?? "no output"
        Attachment.record(output, named: "\(name)-\(title).txt")
        try #require(ended, "\(title) ended in \(limit): \(output.suffix(2000))")
        let process = try #require(
            try status().result.flatMap { result -> GuestProcessState? in
                guard case .process(let state) = result else { return nil }
                return state
            }, "\(title): \(output.suffix(2000))")
        try #require(process.exitCode == 0, "\(title): \(output.suffix(2000))")
    }

    // Each group's output, cut to its end, under the group's name. `capabilities` is the trace's lines that name what
    // vkd3d-proton picked.
    private func d3d12Results(
        in name: String, user: String, environment: IntegrationEnvironment
    ) throws -> [String: String] {
        let venus = """
            export VK_DRIVER_FILES=$(ls /usr/share/vulkan/icd.d/virtio_icd*.json | head -1)
            unset VKD3D_FEATURE_LEVEL
            cd \(Self.vkd3dFolder)
            """
        func ran(_ environmentVariables: String, _ filter: String) throws -> String {
            let script = "\(venus)\nexport \(environmentVariables)\ntimeout 540 \(Self.d3d12Tests) 2>&1 \(filter)"
            let result = try environment.exec(name, ["sh", "-c", script], options: ["--user", user])
            return String(decoding: result.standardOutput, as: UTF8.self)
        }
        var results = [
            "capabilities": try ran(
                "VKD3D_DEBUG=trace VKD3D_TEST_MATCH=test_get_resource_tiling",
                "| grep -E 'Max feature level|Tiled resources tier|Lacking support for|err:|tests executed'"),
            "create-device": try ran("VKD3D_DEBUG=warn VKD3D_TEST_MATCH=test_create_device", "| tail -n 40"),
            "tiling": try ran("VKD3D_DEBUG=warn VKD3D_TEST_MATCH=test_get_resource_tiling", "| tail -n 40"),
            "texel-buffer": try ran("VKD3D_DEBUG=warn VKD3D_TEST_FILTER=texel_buffer", "| tail -n 40"),
            "typed-buffer": try ran("VKD3D_DEBUG=warn VKD3D_TEST_FILTER=typed_buffer", "| tail -n 40"),
            "sampler": try ran("VKD3D_DEBUG=warn VKD3D_TEST_MATCH=test_create_sampler", "| tail -n 40"),
        ]
        for filter in ["tile", "reserved", "sparse", "feedback_instructions"] {
            results[filter] = try ran("VKD3D_DEBUG=warn VKD3D_TEST_FILTER=\(filter)", "| tail -n 40")
        }
        for (test, output) in results {
            Attachment.record(output, named: "d3d12-\(test).txt")
        }
        return results
    }
}
