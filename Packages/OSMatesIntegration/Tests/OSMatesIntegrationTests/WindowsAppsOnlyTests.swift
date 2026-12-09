import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// The apps-only view of ADR-0249 on the run's machine, through a Debug worker's check channel: Notepad and File
// Explorer opened with apps/open, each in Mac windows of its own, typed into, clicked, minimised and restored
// (point 16).
extension IntegrationTests.Windows {
    static let appsOnlyDefaults = (domain: "com.osmates.OSMates.Worker", key: "AppsOnlyCheck")
    static let notepadApp = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"
    static let explorerApp = "Microsoft.Windows.Explorer"

    // The worker's check channel, driven through its default; each command waits for its answer line.
    final class AppsOnlyDriver {
        let environment: IntegrationEnvironment
        let machine: VirtualMachineID
        let results: URL
        private var sequence = Int(Date().timeIntervalSince1970) % 100_000 * 100

        init(environment: IntegrationEnvironment, machine: VirtualMachineID, results: URL) {
            self.environment = environment
            self.machine = machine
            self.results = results
        }

        var lines: [[String: Any]] {
            guard let data = try? Data(contentsOf: results) else { return [] }
            return data.split(separator: 0x0A).compactMap {
                try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
            }
        }

        @discardableResult
        func send(_ command: String, timeout: Duration = .seconds(60)) async throws -> [String: Any] {
            sequence += 1
            let sequence = sequence
            let defaults = IntegrationTests.Windows.appsOnlyDefaults
            try environment.run(
                URL(filePath: "/usr/bin/defaults"), "write", defaults.domain, defaults.key, "-dict-add",
                machine.description, "\(sequence) \(command)")
            var answer: [String: Any]?
            _ = try await environment.eventually(timeout: timeout, every: .milliseconds(200)) {
                answer = lines.last { $0["sequence"] as? Int == sequence }
                return answer != nil
            }
            let line = try #require(answer, "the check's answer to \(command)")
            #expect(line["ok"] as? Bool == true, "\(command): \(line)")
            return line
        }

        // The app windows once `condition` holds for them, at most `timeout` after the first look.
        func windows(
            timeout: Duration = .seconds(90), until condition: ([[String: Any]]) -> Bool
        ) async throws -> [[String: Any]] {
            let deadline = ContinuousClock.now + timeout
            while true {
                let windows = try await send("state")["windows"] as? [[String: Any]] ?? []
                if condition(windows) || ContinuousClock.now >= deadline {
                    return windows
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    static func shown(_ windows: [[String: Any]], of app: String) -> [String: Any]? {
        windows.first { $0["app"] as? String == app && $0["minimized"] as? Bool == false }
    }

    func showsAppsInWindowsOfTheirOwn(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let machine = try #require(run.machine)
        let folder = FileManager.default.temporaryDirectory.appending(path: "apps-only-\(run.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let check = AppsOnlyDriver(
            environment: environment, machine: machine.id, results: folder.appending(path: "results.jsonl"))
        defer {
            _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
            _ = try? environment.run(environment.cli, "vm", "apps-only", name, "off")
            environment.deleteDefault(Self.appsOnlyDefaults.domain, Self.appsOnlyDefaults.key)
            print("Apps-only check results: \(check.results.path)")
        }
        _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
        try await check.send("open \(check.results.path)")
        let on = try JSONDecoder().decode(
            SeamlessState.self,
            from: Data(try environment.run(environment.cli, "vm", "apps-only", name, "on", "--json").utf8))
        #expect(on.on, "the view came on: \(on.reason ?? "no reason")")

        try await check.send("launch \(Self.notepadApp)")
        try await check.send("launch \(Self.explorerApp)")
        // Each app's windows go to its launcher once osmatesd wrote it and the launcher answered.
        let windows = try await check.windows { windows in
            [Self.notepadApp, Self.explorerApp].allSatisfy { app in
                (Self.shown(windows, of: app)?["host"] as? String)?.hasPrefix("launcher ") == true
            }
        }
        let notepad = try #require(Self.shown(windows, of: Self.notepadApp), "Notepad's app window in \(windows)")
        let explorer = try #require(Self.shown(windows, of: Self.explorerApp), "File Explorer's in \(windows)")
        let notepadHost = notepad["host"] as? String
        let explorerHost = explorer["host"] as? String
        print("Notepad shows in \(notepadHost ?? "-"), File Explorer in \(explorerHost ?? "-").")
        #expect(notepadHost == "launcher \(Self.notepadApp)", "Notepad has a Dock tile of its own")
        #expect(explorerHost == "launcher \(Self.explorerApp)", "File Explorer has a Dock tile of its own")
        let handle = try #require(notepad["handle"] as? Int)

        // Keys and a click through Notepad's host reach Notepad, the click opening its File menu at once.
        let document = try await notepadsDocument(name, in: environment)
        _ = try environment.act(name, document.ref, "set-value", "")
        let text = "appsonly typed 42"
        try await check.send("type \(handle) \(text)", timeout: .seconds(120))
        #expect(try await settledText(of: document, in: name, environment: environment) == text)
        for _ in 0..<3 {
            let menu = try #require(
                try environment.elements(of: name).tree.window(of: "Notepad.exe")?.first {
                    $0.role == .menuitem && $0.name == "File"
                }, "Notepad's File menu")
            let box = try #require(menu.box)
            let before = try environment.elements(of: name).tree.elements.filter { $0.role == .menuitem }.count
            try await check.send("click \(handle) \(box.x + box.width / 2) \(box.y + box.height / 2)")
            let opens = try await environment.eventually(timeout: .seconds(5)) {
                try environment.elements(of: name).tree.elements.filter { $0.role == .menuitem }.count > before
            }
            #expect(opens, "one click opened the File menu")
            try environment.run(environment.cli, "vm", "key", name, "escape")
        }

        // A minimise and a restore show no black frame.
        for _ in 0..<3 {
            try await check.send("minimise \(handle)")
            _ = try await check.windows(timeout: .seconds(10)) { windows in
                windows.contains { $0["handle"] as? Int == handle && $0["minimized"] as? Bool == true }
            }
            try await check.send("restore \(handle)")
            _ = try await check.windows(timeout: .seconds(10)) { windows in
                windows.contains { $0["handle"] as? Int == handle && $0["minimized"] as? Bool == false }
            }
            try await Task.sleep(for: .seconds(1))
        }

        let report = try await check.send("report")
        print(report["report"] as? String ?? "no report")
        for window in report["windows"] as? [[String: Any]] ?? [] {
            #expect(window["black"] as? Int == 0, "window \(window["handle"] ?? "-") showed a black frame")
        }
        let restores = report["restores"] as? [[String: Any]] ?? []
        #expect(!restores.isEmpty, "the restores showed frames")
        for restore in restores {
            #expect(restore["black"] as? Bool == false, "a restore showed a black frame")
        }
        let latency = report["latency"] as? [String: Any] ?? [:]
        #expect((latency["count"] as? Int ?? 0) > 0, "inputs showed in frames: \(latency)")

        if let explorerHandle = explorer["handle"] as? Int {
            try await check.send("close \(explorerHandle)")
        }
        let off = try JSONDecoder().decode(
            SeamlessState.self,
            from: Data(try environment.run(environment.cli, "vm", "apps-only", name, "off", "--json").utf8))
        #expect(!off.on)
    }
}
