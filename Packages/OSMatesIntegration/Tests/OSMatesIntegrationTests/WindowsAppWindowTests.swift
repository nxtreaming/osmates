import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// The app window spike of ADR-0202 on the run's machine; a real event on the Mac voids the trial it reaches.
extension IntegrationTests.Windows {
    static let spikeDefaults = (domain: "com.osmates.OSMates.Worker", key: "SpikeAppWindow")

    // The worker's spike, driven through its default; each command waits for its result line.
    final class AppWindowSpikeDriver {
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
            try environment.run(
                URL(filePath: "/usr/bin/defaults"), "write", IntegrationTests.Windows.spikeDefaults.domain,
                IntegrationTests.Windows.spikeDefaults.key, "-dict-add", machine.description, "\(sequence) \(command)")
            var result: [String: Any]?
            _ = try await environment.eventually(timeout: timeout, every: .milliseconds(200)) {
                result = lines.last { $0["sequence"] as? Int == sequence }
                return result != nil
            }
            let answer = try #require(result, "the spike's answer to \(command)")
            #expect(answer["ok"] as? Bool == true, "\(command): \(answer)")
            return answer
        }

        var crop: DisplayRect? {
            guard let values = lines.last(where: { $0["crop"] != nil })?["crop"] as? [Int], values.count == 4 else {
                return nil
            }
            return DisplayRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }

        func crop(after date: Date) -> (rect: DisplayRect, at: Date)? {
            guard
                let line = lines.last(where: {
                    $0["crop"] != nil && ($0["at"] as? Double).map { $0 > date.timeIntervalSince1970 } == true
                }), let values = line["crop"] as? [Int], values.count == 4, let at = line["at"] as? Double
            else { return nil }
            return (
                DisplayRect(x: values[0], y: values[1], width: values[2], height: values[3]),
                Date(timeIntervalSince1970: at)
            )
        }
    }

    func showsNotepadInItsOwnWindow(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let machine = try #require(run.machine)
        let folder = FileManager.default.temporaryDirectory.appending(path: "app-window-\(run.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let spike = AppWindowSpikeDriver(
            environment: environment, machine: machine.id, results: folder.appending(path: "results.jsonl"))
        defer {
            _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
            environment.deleteDefault(Self.spikeDefaults.domain, Self.spikeDefaults.key)
            print("App window spike results: \(spike.results.path)")
        }
        _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
        _ = try environment.exec(
            name, ["explorer.exe", "shell:AppsFolder\\Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"],
            options: ["--desktop"])
        _ = try await notepadsDocument(name, in: environment)
        let spellCheck = try await turnsNotepadsSpellCheckOff(name, in: environment)
        let version = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-AppxPackage -AllUsers Microsoft.WindowsNotepad).Version")
        print("Notepad \(version), spell check \(spellCheck), host load \(Self.hostLoad()).")

        // Way one: the crop of Notepad's frame.
        try await spike.send("open Notepad.exe crop \(spike.results.path)")
        _ = try await environment.eventually(timeout: .seconds(30)) { spike.crop != nil }
        let crop = try #require(spike.crop, "a crop from the agent's frames")
        print("Notepad's frame on the display: \(crop)")
        try parkThePointer(away: crop, in: name, environment: environment)

        try await typeAndClick(trial: "machine", measures: "machine", keys: 20, clicks: 5, spike, run)
        try await spike.send("machine-window hide")
        try await typeAndClick(trial: "app", measures: "app", keys: 40, clicks: 5, spike, run)
        try await spike.send("machine-window show")
        try await typeAndClick(trial: "both", measures: "app", keys: 20, clicks: 0, spike, run)
        try await spike.send("machine-window hide")
        try await spike.send("trial moving app")
        try await spike.send("move 12 240")
        try await typeAndClick(trial: "moving", measures: "app", keys: 20, clicks: 0, spike, run, opened: true)

        try await minimisesAndRestores(spike, run)
        try await dragsNotepadInTheGuest(spike, run)
        // A click through the app window on Notepad's document takes the focus back, and keys follow it.
        let document = try await notepadsDocument(name, in: environment)
        let box = try #require(document.box, "the document's box")
        _ = try environment.act(name, document.ref, "set-value", "")
        try await spike.send("trial focus app")
        try await spike.send("click \(box.x + box.width / 2) \(box.y + box.height / 2)")
        let focused = "focusclick"
        try await spike.send("type \(focused)")
        #expect(try await settledText(of: document, in: name, environment: environment) == focused)

        // Way two: the whole display in a borderless window, the desktop's magenta taken out.
        try await spike.send("close")
        try setsTheDesktop(magenta: true, in: name, environment: environment)
        defer { try? setsTheDesktop(magenta: false, in: name, environment: environment) }
        let keyedAt = Date()
        try await spike.send("open Notepad.exe key \(spike.results.path)")
        _ = try await environment.eventually(timeout: .seconds(30)) { spike.crop(after: keyedAt) != nil }
        try await typeAndClick(trial: "key", measures: "key", keys: 20, clicks: 0, spike, run)
        let keyed = try #require(spike.crop)
        try await spike.send("trial key-hits key")
        let shown = try #require(try environment.info(of: name).display, "the machine's display")
        let notepad = try await spike.send("hit \(keyed.x + keyed.width / 2) \(keyed.y + keyed.height / 2)")
        let away = Self.desktopPoint(away: keyed, width: shown.width)
        let desktop = try await spike.send("hit \(away.x) \(away.y)")
        let taskbar = try await spike.send("hit \(shown.width / 2) \(shown.height - 20)")
        let hits = [("Notepad", notepad), ("desktop", desktop), ("taskbar", taskbar)].map { name, answer in
            "\(name) \(answer["hit"] ?? "-") at alpha \(answer["alpha"] ?? "-")"
        }
        print("Hit tests: \(hits.joined(separator: ", "))")
        #expect(notepad["hit"] as? String == "key", "Notepad's pixels take the click")
        #expect(notepad["alpha"] as? Int == 255, "Notepad's pixels are opaque in the keyed window")
        #expect(desktop["hit"] as? String == "through", "the desktop's magenta lets the click through")
        #expect(desktop["alpha"] as? Int == 0, "the desktop's magenta is clear in the keyed window")

        let report = try await spike.send("report")
        print(report["report"] as? String ?? "no report")
        let trials = report["trials"] as? [[String: Any]] ?? []
        for trial in trials {
            #expect(trial["voided"] as? Bool != true, "\(trial["trial"] ?? "-") was voided by input on the Mac")
            #expect(trial["black"] as? Int == 0, "\(trial["trial"] ?? "-") showed a black frame")
        }
        for restore in report["restores"] as? [[String: Any]] ?? [] {
            #expect(restore["black"] as? Bool == false, "a restore showed a black frame")
        }
        try await spike.send("close")
    }

    // On the desktop, away from Notepad and the taskbar, so a pointer hidden while typing flushes away from it.
    func parkThePointer(away crop: DisplayRect, in name: String, environment: IntegrationEnvironment) throws {
        let display = try environment.info(of: name).display
        let point = Self.desktopPoint(away: crop, width: display?.width ?? crop.maxX + 400)
        try environment.run(environment.cli, "vm", "move", name, String(point.x), String(point.y))
    }

    static func desktopPoint(away crop: DisplayRect, width: Int) -> DisplayPoint {
        crop.x > width - crop.maxX
            ? DisplayPoint(x: crop.x / 2, y: 100) : DisplayPoint(x: crop.maxX + (width - crop.maxX) / 2, y: 100)
    }

    func typeAndClick(
        trial: String, measures: String, keys: Int, clicks: Int, _ spike: AppWindowSpikeDriver, _ run: WindowsRun,
        opened: Bool = false
    ) async throws {
        let (environment, name) = (run.environment, run.name)
        let document = try await notepadsDocument(name, in: environment)
        _ = try environment.act(name, document.ref, "set-value", "")
        _ = try environment.act(name, document.ref, "focus")
        if !opened {
            try await spike.send("trial \(trial) \(measures)")
        }
        try await spike.send("front")
        let text = String(
            SeededText.printable(count: keys * 3, seed: UInt64(keys * 31 + trial.count)).lowercased()
                .filter { $0.isLetter && $0.isASCII || $0.isNumber && $0.isASCII }.prefix(keys))
        try await spike.send("type \(text)", timeout: .seconds(Double(keys) * 3 + 30))
        let typed = try await settledText(of: document, in: name, environment: environment)
        #expect(typed == text, "\(trial): \(Self.firstDifference(typed, text))")
        for _ in 0..<clicks {
            let menu = try #require(
                try environment.elements(of: name).tree.window(of: "Notepad.exe")?.first {
                    $0.role == .menuitem && $0.name == "File"
                }, "Notepad's File menu")
            let box = try #require(menu.box)
            let before = try environment.elements(of: name).tree.elements.filter { $0.role == .menuitem }.count
            try await spike.send("click \(box.x + box.width / 2) \(box.y + box.height / 2)")
            let opens = try await environment.eventually(timeout: .seconds(5)) {
                try environment.elements(of: name).tree.elements.filter { $0.role == .menuitem }.count > before
            }
            #expect(opens, "\(trial): the File menu opened")
            try environment.run(environment.cli, "vm", "key", name, "escape")
        }
    }

    func minimisesAndRestores(_ spike: AppWindowSpikeDriver, _ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let document = try await notepadsDocument(name, in: environment)
        _ = try environment.act(name, document.ref, "set-value", "")
        _ = try environment.act(name, document.ref, "focus")
        try await spike.send("trial minimised app")
        var expected = ""
        for cycle in 1...5 {
            try await spike.send("minimise")
            try await Task.sleep(for: .seconds(1))
            try await spike.send("type abc")
            expected += "abc"
            try await spike.send("restore")
            try await Task.sleep(for: .seconds(1))
            let capture = try await spike.send("capture")
            #expect(capture["black"] as? Bool == false, "restore \(cycle): \(capture)")
        }
        #expect(try await settledText(of: document, in: name, environment: environment) == expected)
    }

    func dragsNotepadInTheGuest(_ spike: AppWindowSpikeDriver, _ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        try await spike.send("trial drags app")
        var lags: [Double] = []
        for cycle in 1...10 {
            let minimize = try #require(
                try environment.elements(of: name).tree.window(of: "Notepad.exe")?.first {
                    $0.role == .button && $0.name == "Minimize"
                }, "Notepad's Minimize button")
            let box = try #require(minimize.box)
            let crop = try #require(spike.crop)
            let (x, y) = (box.x - 80, box.y + box.height / 2)
            let (dx, dy) = cycle.isMultiple(of: 2) ? (-300, -200) : (300, 200)
            try environment.run(
                environment.cli, "vm", "drag", name, String(x), String(y), String(x + dx), String(y + dy))
            let dropped = Date()
            var moved: (rect: DisplayRect, at: Date)?
            let follows = try await environment.eventually(timeout: .seconds(5), every: .milliseconds(100)) {
                moved = spike.crop(after: dropped.addingTimeInterval(-1))
                return moved.map { $0.rect.x == crop.x + dx && $0.rect.y == crop.y + dy } ?? false
            }
            #expect(follows, "drag \(cycle): the crop \(moved.map { "\($0.rect)" } ?? "stayed at \(crop)")")
            if let moved {
                lags.append(moved.at.timeIntervalSince(dropped) * 1000)
            }
        }
        print(
            "Crop after a guest-side drag's end, ms: \(lags.map { String(format: "%.0f", $0) }.joined(separator: ", "))"
        )
    }

    // Neither call writes the user's profile, so the desktop changes for this session only.
    func setsTheDesktop(magenta: Bool, in name: String, environment: IntegrationEnvironment) throws {
        let colour = magenta ? "0x00FF00FF" : "0x00000000"
        let wallpaper = magenta ? "''" : "(Get-ItemProperty 'HKCU:\\Control Panel\\Desktop').WallPaper"
        let script = """
            Add-Type -Name Desktop -Namespace Spike -MemberDefinition @'
            [DllImport("user32.dll")] public static extern bool SetSysColors(int n, int[] e, int[] c);
            [DllImport("user32.dll", CharSet = CharSet.Unicode)]
            public static extern bool SystemParametersInfo(int a, int u, string p, int f);
            '@
            [Spike.Desktop]::SetSysColors(1, @(1), @(\(colour))) | Out-Null
            [Spike.Desktop]::SystemParametersInfo(0x14, 0, \(wallpaper), 2) | Out-Null
            """
        _ = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command", script)
    }
}
