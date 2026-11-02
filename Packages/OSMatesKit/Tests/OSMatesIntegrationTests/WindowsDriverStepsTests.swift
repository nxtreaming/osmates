import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// WG-09, WG-10 and WG-12 (ADR-0114): the app's driver set after a snapshot, the firmware framebuffer as the display's
// way back and a start without the GPU, Direct3D and OpenGL on WARP, and Windows' own license row, read and never
// changed.
extension IntegrationTests.Windows {
    static let fellBack = "the display fell back to the firmware framebuffer"
    static let graphicsFolder = #"C:\Users\Public\osmates-graphics"#
    // Microsoft's OpenCL, OpenGL and Vulkan Compatibility Pack, as the Store names it.
    static let compatibilityPack = "9NQPSL29BFFF"

    // MARK: - Licensing (WG-12)

    // Windows' own row of SoftwareLicensingProduct and the KMS client machine ID; nothing is activated or changed.
    struct Licensing: Decodable, Equatable {
        var rows: Int
        var licenseStatus: Int?
        var description: String?
        var clientMachineID: String
    }

    static let licensingScript = """
        $f = "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL"; \
        $r = @(Get-CimInstance SoftwareLicensingProduct -Filter $f); \
        [pscustomobject]@{rows=$r.Count;licenseStatus=$r[0].LicenseStatus;description=$r[0].Description;\
        clientMachineID=(Get-CimInstance SoftwareLicensingService).ClientMachineID} | ConvertTo-Json -Compress
        """

    // A clone of the base as day 0 read it: Notification, the same client machine ID as its source (ADR-0114).
    static let cloneLicenseStatus = 5

    func licensing(of machine: String, in environment: IntegrationEnvironment) throws -> Licensing {
        let output = try environment.guestOutput(
            machine, "powershell.exe", "-NoProfile", "-Command", Self.licensingScript)
        print("The license row \(machine) has: \(output)")
        let licensing = try JSONDecoder().decode(Licensing.self, from: Data(output.utf8))
        #expect(licensing.rows == 1, "\(output)")
        return licensing
    }

    // MARK: - Shared

    func noFallBack(of name: String, after mark: UInt64, in environment: IntegrationEnvironment, _ what: String) throws
    {
        let fell = try environment.events(of: name, after: mark).filter { $0.contains(Self.fellBack) }
        #expect(fell.isEmpty, "\(what): \(fell)")
    }

    func gpuInstance(of name: String, in environment: IntegrationEnvironment) throws -> String {
        try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-PnpDevice -Class Display | ? InstanceId -like 'PCI\\VEN_1AF4&DEV_1050*' | Select-Object -First 1)"
                + ".InstanceId")
    }

    func snapshotRecords(of name: String, in run: WindowsRun) throws -> [SnapshotRecord] {
        try run.decoder.decode(
            [SnapshotDetails].self,
            from: Data(run.environment.run(run.environment.cli, "snapshot", "list", name, "--json").utf8)
        ).map(\.record)
    }

    // A restart through the guest, until its agent answers in the new boot.
    func restartsWindows(_ name: String, in environment: IntegrationEnvironment) async throws {
        let mark = try environment.lastEvent(of: name)
        _ = try? environment.exec(name, ["shutdown.exe", "/r", "/t", "0"])
        #expect(
            try await environment.eventually(timeout: .seconds(300)) {
                try environment.event("the guest restarted", of: name, after: mark) != nil
                    && (try? environment.guestOutput(name, "cmd.exe", "/c", "ver"))?.contains("Windows") == true
            }, "Windows did not come back after shutdown /r")
    }

    // MARK: - windows-drivers (WG-09)

    // The record removed, a cold start snapshots the stopped machine before the worker installs the set and the agent
    // serves; `--install-drivers` does it again whatever the record says, a share added before it reads after it, and a
    // restart brings no third pass.
    func installsTheDriverSet(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let set = WindowsDriverSet.current
        try await run.stops()
        var configuration = try run.configuration()
        configuration.windowsDrivers = nil
        configuration.windowsDriversUndone = nil
        try configuration.encoded().write(to: try run.bundle.configuration, options: .atomic)
        let before = Set(try snapshotRecords(of: name, in: run).map(\.id))

        var mark = try environment.lastEvent(of: name)
        try await run.startsAlone(name, ["--wait", "agent"] + run.windowOptions)
        let events = try environment.events(of: name, after: mark)
        let installing = events.firstIndex { $0.contains("installing Windows drivers \(set.name) after snapshot") }
        let installed = events.firstIndex { $0.contains("Windows drivers \(set.name): ") }
        let connected = events.firstIndex { $0.contains("guest agent") && $0.contains(" connected") }
        #expect(installing != nil && installed != nil && connected != nil, "\(events)")
        if let installing, let installed, let connected {
            #expect(installing < installed && installed < connected, "\(events)")
        }
        let record = try #require(try run.configuration().windowsDrivers)
        #expect(record.set == set.id && record.results.count == 6, "\(record)")
        let first = try #require(try snapshotRecords(of: name, in: run).first { $0.id == record.snapshot })
        #expect(!before.contains(first.id))
        #expect(first.name.hasPrefix("Before Windows drivers ") || first.name.hasPrefix("Before OSMates "))

        try await run.stops()
        let shared = environment.workDirectory.appending(
            path: "\(name)-drivers-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: shared) }
        try Data("after the pass".utf8).write(to: shared.appending(path: "drivers.txt"))
        try environment.run(
            environment.cli, "vm", "set", name, "--share", "drivers=\(shared.path(percentEncoded: false))")
        // A share left in place would make later MCP input ask for host_transfer (ADR-0077).
        defer { _ = try? environment.run(environment.cli, "vm", "set", name, "--unshare", "drivers") }
        mark = try environment.lastEvent(of: name)
        try await run.keepsOneGuest(starting: name)
        let started = try IntegrationEnvironment.finished(
            environment.cli, ["vm", "start", name, "--install-drivers", "--wait", "agent"] + run.windowOptions,
            timeout: .seconds(1200))
        #expect(started.status == 0, "\(started.errors)")
        #expect(started.errors.contains("Installing Windows drivers \(set.name) after snapshot"), "\(started.errors)")
        let again = try #require(try run.configuration().windowsDrivers)
        #expect(again.snapshot != record.snapshot && again.snapshot != nil)
        let outcomes = Dictionary(uniqueKeysWithValues: again.results.map { ($0.item, $0.outcome) })
        #expect(
            outcomes[.viogpudo] == .kept && outcomes[.netkvm] == .kept && outcomes[.viofs] == .kept
                && outcomes[.winFsp] == .done && outcomes[.virtiofs] == .kept && outcomes[.service] == .started,
            "\(again.results.spoken)")
        run.note("a pass on a machine that has the set: \(again.results.spoken)")
        let service = try environment.guestOutput(name, "sc.exe", "query", "VirtioFsSvc")
        #expect(service.contains("RUNNING"), "\(service)")
        let root = try await sharesDrive(of: name, in: environment)
        #expect(
            try readsTheShare(name, ["cmd.exe", "/c", "type", "\(root)drivers\\drivers.txt"], in: environment)
                == "after the pass")
        try environment.run(environment.cli, "vm", "set", name, "--unshare", "drivers")
        #expect(
            try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "Test-Path -LiteralPath '\(WindowsDriverSet.stagingParent)'") == "False")
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                try environment.info(of: name).display?.source == .gpu
            }, "the GPU after the pass")
        try noFallBack(of: name, after: mark, in: environment, "the pass")

        mark = try environment.lastEvent(of: name)
        try await restartsWindows(name, in: environment)
        #expect(try environment.event("installing Windows drivers", of: name, after: mark) == nil, "a third pass")

        for snapshot in try snapshotRecords(of: name, in: run)
        where !before.contains(snapshot.id) && snapshot.origin.kind == .beforeDrivers {
            try environment.run(environment.cli, "snapshot", "delete", name, snapshot.id.uuidString)
        }
        try await environment.emptiesTheTrash(after: "deleting the driver snapshots")
    }

    // MARK: - display-fallback (WG-09)

    // The primary display's size in physical pixels, read in a per-monitor aware thread on the account's desktop.
    static let desktopSizeProbe = """
        Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class D { \
        [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr c); \
        [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i); }'
        [void][D]::SetThreadDpiAwarenessContext([IntPtr]-4); "$([D]::GetSystemMetrics(0)) $([D]::GetSystemMetrics(1))"
        """

    // A restart is no fall back; the GPU disabled in the guest is one, reported while no screenshot was taken, and
    // input and screenshots work at the firmware's size; enabled again, the GPU shows and resizes.
    func fallsBackToTheFirmwareFramebuffer(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let instance = try gpuInstance(of: name, in: environment)
        try #require(instance.hasPrefix("PCI\\VEN_1AF4&DEV_1050"), "\(instance)")
        _ = try? environment.exec(name, ["pnputil.exe", "/enable-device", instance])
        defer { _ = try? environment.exec(name, ["pnputil.exe", "/enable-device", instance]) }

        var mark = try environment.lastEvent(of: name)
        try await restartsWindows(name, in: environment)
        try await run.showsTheDesktop()
        try noFallBack(of: name, after: mark, in: environment, "a restart")

        mark = try environment.lastEvent(of: name)
        let disabled = try environment.exec(name, ["pnputil.exe", "/disable-device", instance])
        #expect(disabled.exitCode == 0, "\(String(decoding: disabled.standardOutput, as: UTF8.self))")
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                try environment.event(Self.fellBack, of: name, after: mark) != nil
            }, "no fall back within 10 s of the GPU's disable")
        let info = try environment.run(environment.cli, "vm", "info", name)
        #expect(info.contains("on the firmware framebuffer: Windows shows its basic display"), "\(info)")
        let shot = environment.workDirectory.appending(path: "\(name)-fallback.png")
        defer { try? FileManager.default.removeItem(at: shot) }
        let saved = try environment.run(environment.cli, "vm", "screenshot", name, "--output", shot.path)
        #expect(saved.contains("1024 x 768"), "\(saved)")
        let image = try TestPattern.image(fromPNG: Data(contentsOf: shot))
        #expect(try TestPattern.box(of: (0, 0, 0), in: image)?.size != CGSize(width: 1024, height: 768), "black")
        Attachment.record(try Data(contentsOf: shot), named: shot.lastPathComponent)
        let session = try MCPSession(environment: environment, machine: name)
        defer { session.close() }
        let captured = MCPSession.text(of: try session.call("screen_capture", ["vm": name]))
        let frame = try #require(captured.firstMatch(of: /frame_id ([0-9a-f]{8}-[0-9]+)/).map { String($0.output.1) })
        let moved = try session.call(
            "input_actions",
            ["vm": name, "frame_id": frame, "actions": [["action": "mouse_move", "coordinate": [300, 200]]]])
        #expect(moved["isError"] as? Bool != true, "\(MCPSession.text(of: moved))")
        let probe = try screenProbe(name, in: environment)
        let desktop = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command", Self.desktopSizeProbe)
        run.note("Basic Display after the disable: desktop \(desktop), \(probe)")
        // The tablet spans the frame, at each pixel's centre, and Windows maps it onto its desktop, which Basic Display
        // scales into the frame (day 0: 800 x 600 in 1024 x 768).
        let shown = try #require(try environment.info(of: name).display)
        let size = desktop.split(separator: " ").compactMap { Double($0) }
        let pointer = probe.split(separator: " ").last?.split(separator: ",").compactMap { Double($0) } ?? []
        try #require(size.count == 2 && pointer.count == 2, "desktop \(desktop), pointer \(probe)")
        let expected = (x: 300.5 * size[0] / Double(shown.width), y: 200.5 * size[1] / Double(shown.height))
        #expect(
            abs(pointer[0] - expected.x) <= 1 && abs(pointer[1] - expected.y) <= 1,
            "Windows' pointer on the firmware framebuffer: \(probe) on a \(desktop) desktop, not \(expected)")

        mark = try environment.lastEvent(of: name)
        _ = try environment.exec(name, ["pnputil.exe", "/enable-device", instance])
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                try environment.event("the display shows the virtio GPU again", of: name, after: mark) != nil
            }, "the GPU did not come back within 30 s")
        let resized = try environment.run(environment.cli, "vm", "resize", name, "2880x1800", "--scale", "2")
        #expect(resized.hasPrefix("Verified"), "\(resized)")

        try await run.stops()
        mark = try environment.lastEvent(of: name)
        try await run.start()
        try await run.showsTheDesktop()
        try noFallBack(of: name, after: mark, in: environment, "a stop and a start")
    }

    // MARK: - basic-display (WG-09)

    // A start without the virtio GPU: Basic Display at 1024 x 768, no resize, no suspend, no driver pass; the next start
    // has the GPU and the machine's size again.
    func startsOnTheBasicDisplay(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let display = try #require(try run.configuration().display)
        try await run.stops()
        let mark = try environment.lastEvent(of: name)
        try await run.startsAlone(name, ["--basic-display", "--wait", "agent"] + run.windowOptions)
        #expect(
            try await environment.eventually(timeout: .seconds(300)) {
                let shown = try environment.info(of: name).display
                return shown?.width == 1024 && shown?.height == 768 && shown?.source == .firmware
            }, "Basic Display's 1024 x 768")
        #expect(
            try environment.run(environment.cli, "vm", "info", name).contains(
                "Basic display: this run has no virtio GPU."))
        #expect(try environment.event("installing Windows drivers", of: name, after: mark) == nil)
        #expect(
            try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "@(Get-PnpDevice -PresentOnly | ? InstanceId -like 'PCI\\VEN_1AF4&DEV_1050*').Count") == "0")
        // The machine's own size passes the size rule, so only the basic display can refuse it.
        let resize = environment.failure(["vm", "resize", name, "\(display.width)x\(display.height)"])
        #expect(
            resize?.contains("runs on its basic display, which keeps the firmware's size") == true, "\(resize ?? "")")
        let suspend = environment.failure(["vm", "suspend", name])
        #expect(suspend?.contains("basic display") == true, "\(suspend ?? "suspended")")
        try await run.showsTheDesktop()
        if let probes = IntegrationEnvironment.graphicsProbes {
            let lines = try runsTheGraphicsProbe(probes, in: name, environment, hold: 0)
            #expect(lines.contains { $0.contains("\"api\":\"d3d11\",\"create\":\"0x00000000\"") }, "\(lines)")
            #expect(lines.contains { $0.contains("\"api\":\"d3d12\",\"create\":\"0x0\"") }, "\(lines)")
            run.note(
                "Direct3D 9Ex on the basic display: \(lines.first { $0.contains("\"api\":\"d3d9ex\"") } ?? "none")")
        }

        try await run.stops()
        try await run.start()
        try await run.showsTheDesktop()
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                let shown = try environment.info(of: name).display
                return shown?.source == .gpu && shown?.width == display.width && shown?.height == display.height
            }, "the GPU and \(display.width) x \(display.height) after the basic display")
    }

    // MARK: - graphics (WG-10)

    // The probes copied in, then run on the account's desktop. Returns graphics-probe's JSON lines.
    func runsTheGraphicsProbe(_ probes: URL, in name: String, _ environment: IntegrationEnvironment, hold: Int) throws
        -> [String]
    {
        let folder = Self.graphicsFolder
        _ = try environment.guestOutput(name, "cmd.exe", "/c", "if not exist \(folder) mkdir \(folder)")
        try environment.run(
            environment.cli, "vm", "copy", probes.appending(path: "graphics-probe.exe").path, "\(name):\(folder)\\")
        let output = try environment.guestOutput(
            name, options: ["--desktop", "--timeout", "120"], "\(folder)\\graphics-probe.exe", "--hold", String(hold))
        return output.split(whereSeparator: \.isNewline).map(String.init)
    }

    // What the pack's winget calls answer, removed before and after the readings without it.
    func removesTheCompatibilityPack(from name: String, in environment: IntegrationEnvironment) throws -> String {
        let listed = try environment.exec(
            name, ["cmd.exe", "/c", "winget list --id \(Self.compatibilityPack) --accept-source-agreements"],
            options: ["--desktop", "--timeout", "300"])
        guard listed.exitCode == 0 else { return "absent (\(listed.exitCode.map(String.init) ?? "-"))" }
        let removed = try environment.exec(
            name, ["cmd.exe", "/c", "winget uninstall --id \(Self.compatibilityPack) --silent"],
            options: ["--desktop", "--timeout", "300"])
        return "removed (\(removed.exitCode.map(String.init) ?? "-"))"
    }

    // gl-probe's JSON lines for one build.
    func readsOpenGL(_ build: String, in name: String, _ environment: IntegrationEnvironment) throws -> [String] {
        let result = try environment.exec(
            name, ["\(Self.graphicsFolder)\\gl-probe-\(build).exe"], options: ["--desktop", "--timeout", "60"])
        return String(decoding: result.standardOutput, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map(String.init)
    }

    // A browser script's JSON, once it wrote it.
    func browserReading(_ script: String, into file: String, in name: String, _ environment: IntegrationEnvironment)
        async throws -> [String: Any]
    {
        let folder = Self.graphicsFolder
        _ = try? environment.exec(name, ["cmd.exe", "/c", "del /q \(folder)\\\(file)"])
        _ = try environment.detach(
            name,
            [
                "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "\(folder)\\\(script)",
                "-Folder",
                folder,
            ], options: ["--desktop"])
        var text = ""
        _ = try await environment.eventually(timeout: .seconds(180)) {
            text = (try? environment.guestOutput(name, "cmd.exe", "/c", "type \(folder)\\\(file)")) ?? ""
            return !text.isEmpty
        }
        let json = Data(text.drop { $0 != "{" }.utf8)
        return (try? JSONSerialization.jsonObject(with: json) as? [String: Any]) ?? ["unread": text]
    }

    // Direct3D 9Ex, 11 and 12 with their windows in a screenshot, dxdiag, WPF with WebView2 and Edge read on the
    // DevTools browser target, and OpenGL of x64 and Arm64 programs before and after the Compatibility Pack. What the
    // web's GPU features, WebGL and WebGPU and WPF's tier are is recorded, not asserted: Edge updates itself.
    func measuresTheGraphics(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let probes = try #require(IntegrationEnvironment.graphicsProbes)
        let sdk = try #require(
            IntegrationEnvironment.webView2SDK, "Set OSMATES_WEBVIEW2_SDK, as make integration does.")
        let folder = Self.graphicsFolder
        try await run.showsTheDesktop()
        _ = try environment.guestOutput(
            name, "cmd.exe", "/c", "if not exist \(folder)\\webview2 mkdir \(folder)\\webview2")
        for file in [
            "gl-probe-x64.exe", "gl-probe-arm64.exe", "probe.html", "cdp.ps1", "webview2-wpf.ps1", "edge-gpu.ps1",
        ] {
            try environment.run(environment.cli, "vm", "copy", probes.appending(path: file).path, "\(name):\(folder)\\")
        }
        for file in ["Microsoft.Web.WebView2.Core.dll", "Microsoft.Web.WebView2.Wpf.dll", "WebView2Loader.dll"] {
            try environment.run(
                environment.cli, "vm", "copy", sdk.appending(path: file).path, "\(name):\(folder)\\webview2\\")
        }
        var findings: [String: Any] = [:]
        findings["packBefore"] = try removesTheCompatibilityPack(from: name, in: environment)

        // The windows stay up for the screenshot.
        let shot = environment.workDirectory.appending(path: "graphics-\(name).png")
        defer { try? FileManager.default.removeItem(at: shot) }
        _ = try environment.guestOutput(name, "cmd.exe", "/c", "if not exist \(folder) mkdir \(folder)")
        try environment.run(
            environment.cli, "vm", "copy", probes.appending(path: "graphics-probe.exe").path, "\(name):\(folder)\\")
        _ = try environment.detach(
            name, ["cmd.exe", "/c", "\(folder)\\graphics-probe.exe --hold 20 > \(folder)\\graphics.jsonl"],
            options: ["--desktop"])
        try await Task.sleep(for: .seconds(8))
        try environment.run(environment.cli, "vm", "screenshot", name, "--output", shot.path)
        Attachment.record(try Data(contentsOf: shot), named: shot.lastPathComponent)
        var lines: [String] = []
        _ = try await environment.eventually(timeout: .seconds(90)) {
            let text = (try? environment.guestOutput(name, "cmd.exe", "/c", "type \(folder)\\graphics.jsonl")) ?? ""
            lines = text.split(whereSeparator: \.isNewline).map(String.init)
            return text.contains("\"done\":true")
        }
        findings["graphicsProbe"] = lines
        #expect(
            lines.contains { $0.contains("\"api\":\"dxgi\"") && $0.contains("\"vendor\":\"1414\",\"device\":\"008C\"") }
        )
        let d3d11 = lines.contains { $0.contains("\"api\":\"d3d11\",\"create\":\"0x00000000\"") }
        let d3d12 = lines.contains {
            $0.contains("\"api\":\"d3d12\",\"create\":\"0x0\"") && $0.contains("\"failedAt\":\"none\"")
        }
        let d3d9 = lines.contains { $0.contains("\"api\":\"d3d9ex\"") && $0.contains("\"create\":\"0x00000000\"") }
        #expect(d3d11 && d3d12, "\(lines)")
        let image = try TestPattern.image(fromPNG: Data(contentsOf: shot))
        let green = try TestPattern.box(of: (0, 255, 0), in: image)
        let blue = try TestPattern.box(of: (0, 0, 255), in: image)
        #expect(
            (green?.width ?? 0) >= 200 && (blue?.width ?? 0) >= 200,
            "\(String(describing: green)) \(String(describing: blue))")
        let red = try TestPattern.box(of: (255, 0, 0), in: image)
        #expect(!d3d9 || (red?.width ?? 0) >= 200, "Direct3D 9Ex made a device; its window: \(String(describing: red))")
        findings["d3d9ex"] = d3d9 ? "created" : (lines.first { $0.contains("\"api\":\"d3d9ex\"") } ?? "none")

        // dxdiag writes the file from a process of its own after it returns.
        _ = try? environment.exec(name, ["cmd.exe", "/c", "del", "/q", "\(folder)\\dxdiag.xml"])
        _ = try environment.exec(
            name, ["dxdiag.exe", "/whql:off", "/x", "\(folder)\\dxdiag.xml"], options: ["--timeout", "300"])
        var dxdiag = ""
        _ = try await environment.eventually(timeout: .seconds(120)) {
            dxdiag = (try? environment.guestOutput(name, "cmd.exe", "/c", "type", "\(folder)\\dxdiag.xml")) ?? ""
            return dxdiag.contains("</DxDiag>")
        }
        #expect(dxdiag.contains("Red Hat VirtIO GPU DOD controller") && dxdiag.contains("viogpudo.sys"))
        findings["dxdiagDisplay"] = dxdiag.contains("Red Hat VirtIO GPU DOD controller")

        let webView2 = try await browserReading("webview2-wpf.ps1", into: "webview2.json", in: name, environment)
        findings["webView2"] = webView2
        #expect(webView2["page"] != nil, "the page did not load: \(webView2)")
        #expect((webView2["browser"] as? String)?.contains("\"vendorId\":5140,\"deviceId\":140") == true)
        let edge = try await browserReading("edge-gpu.ps1", into: "edge.json", in: name, environment)
        findings["edge"] = edge.filter { $0.key != "gpuPage" }
        findings["edgeGPUPage"] = (edge["gpuPage"] as? String).map { String($0.prefix(4000)) }
        #expect((edge["browser"] as? String)?.contains("\"vendorId\":5140,\"deviceId\":140") == true, "\(edge)")
        #expect(edge["page"] != nil, "Edge's page: \(edge)")

        for build in ["x64", "arm64"] {
            let before = try readsOpenGL(build, in: name, environment)
            findings["openGL-\(build)-before"] = before
            #expect(
                before.contains { $0.contains("\"context\":\"legacy\"") && $0.contains("\"version\"") }, "\(before)")
        }
        let install = try environment.exec(
            name,
            [
                "cmd.exe", "/c",
                "winget install --id \(Self.compatibilityPack) --source msstore --accept-package-agreements "
                    + "--accept-source-agreements --silent",
            ], options: ["--desktop", "--timeout", "900"])
        findings["packInstall"] = install.exitCode.map(Int.init) ?? -1
        if install.exitCode == 0 {
            for build in ["x64", "arm64"] {
                let with = try readsOpenGL(build, in: name, environment)
                findings["openGL-\(build)-pack"] = with
                #expect(with.contains { $0.contains("\"version\"") }, "\(with)")
            }
        } else {
            run.note("the Compatibility Pack did not install: winget \(install.exitCode.map(String.init) ?? "-")")
        }
        findings["packAfter"] = try removesTheCompatibilityPack(from: name, in: environment)
        let json = try JSONSerialization.data(withJSONObject: findings, options: [.prettyPrinted, .sortedKeys])
        Attachment.record(json, named: "graphics-\(name).json")
        print("Graphics in \(name): \(String(decoding: json, as: UTF8.self))")
    }
}
