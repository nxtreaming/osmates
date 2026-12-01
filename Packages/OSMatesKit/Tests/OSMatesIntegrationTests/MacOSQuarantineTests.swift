import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// The Mac's own Gatekeeper is a manual check; this one runs in the guest.
extension IntegrationTests.MacOS {
    // Made.app and tool.command touch /private/tmp/<marker>-app and -command when they run.
    static func makesItems(in folder: String, marker: String) -> String {
        let plist = "\(folder)/Made.app/Contents/Info.plist"
        return """
            set -e
            rm -rf \(folder) /private/tmp/\(marker)-app /private/tmp/\(marker)-command
            mkdir -p \(folder)/Made.app/Contents/MacOS
            plutil -create xml1 \(plist)
            plutil -insert CFBundleExecutable -string Made \(plist)
            plutil -insert CFBundlePackageType -string APPL \(plist)
            plutil -insert CFBundleIdentifier -string com.example.guest.\(marker) \(plist)
            printf '#!/bin/sh\\ntouch /private/tmp/\(marker)-app\\n' > \(folder)/Made.app/Contents/MacOS/Made
            chmod 0755 \(folder)/Made.app/Contents/MacOS/Made
            printf '#!/bin/sh\\ntouch /private/tmp/\(marker)-command\\n' > \(folder)/tool.command
            chmod 0755 \(folder)/tool.command
            cp /bin/echo \(folder)/hello
            codesign -s - -f \(folder)/hello 2>/dev/null
            """
    }

    // macOS 27 says '"Made" Not Opened' with Done and Move to Trash; earlier ones that it cannot be opened.
    static func isGatekeepersRefusal(_ text: String) -> Bool {
        ["Not Opened", "could not verify", "cannot be opened", "can’t be opened"].contains { text.contains($0) }
    }

    func quarantinesWhatComesFromTheGuest(_ screen: MacScreen, user: String) async throws {
        let environment = screen.environment
        let name = screen.machine
        let home = "/Users/\(user)"
        let work = environment.workDirectory.appending(path: "\(name)-marked", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        defer {
            _ = try? environment.osmatesSSH(
                name,
                "rm -rf ~/marked ~/plain ~/Back /private/tmp/marked-* /private/tmp/plain-* /private/tmp/marked.tar")
        }
        for marker in ["marked", "plain"] {
            _ = try environment.osmatesSSH(name, Self.makesItems(in: "\(home)/\(marker)", marker: marker))
        }
        for item in ["Made.app", "tool.command"] {
            _ = try environment.osmatesSSH(
                name,
                "xattr -w com.example.guest guest ~/marked/\(item) "
                    + "&& xattr -w com.apple.quarantine '01c2;00000000;Guest;' ~/marked/\(item)")
        }

        try environment.run(environment.cli, "vm", "copy", "\(name):\(home)/marked", work.path)
        let copied = work.appending(path: "marked")
        #expect(Quarantine.expectFromAGuest(copied) == 8, "marked, Made.app with its 5 items, tool.command, hello")
        for path in try FileManager.default.subpathsOfDirectory(atPath: copied.path(percentEncoded: false)) {
            #expect(!URL(filePath: path).lastPathComponent.hasPrefix("._"), "\(path)")
            #expect(
                !QuarantineReading.attributeNames(of: copied.appending(path: path)).contains("com.example.guest"),
                "\(path)")
        }

        // bsdtar on the Mac keeps the quarantine in AppleDouble entries, which the guest's restores as its user.
        let archive = work.appending(path: "marked.tar")
        try IntegrationEnvironment.run(
            URL(filePath: "/usr/bin/tar"),
            ["-c", "-f", archive.path(percentEncoded: false), "-C", work.path(percentEncoded: false), "marked"])
        try environment.run(environment.cli, "vm", "copy", archive.path, "\(name):/private/tmp/marked.tar")
        _ = try environment.osmatesSSH(
            name, "rm -rf ~/Back && mkdir ~/Back && tar -x --mac-metadata -f /private/tmp/marked.tar -C ~/Back")
        for item in ["Made.app", "tool.command", "hello"] {
            let attribute = try environment.osmatesSSH(
                name, "xattr -p com.apple.quarantine ~/Back/marked/\(item) 2>&1; true")
            print("Quarantine: in the guest, ~/Back/marked/\(item) has com.apple.quarantine \(attribute)")
            #expect(attribute.contains(";"), "\(item): \(attribute)")
        }

        for (folder, marker, refused) in [("\(home)/Back/marked", "marked", true), ("\(home)/plain", "plain", false)] {
            for (item, kind) in [("Made.app", "app"), ("tool.command", "command")] {
                _ = try environment.osmatesSSH(name, "open \(folder)/\(item)")
                try await Task.sleep(for: .seconds(15))
                let ran = try environment.exec(name, ["test", "-e", "/private/tmp/\(marker)-\(kind)"]).exitCode == 0
                guard refused else {
                    #expect(ran, "\(folder)/\(item) without quarantine did not run")
                    if kind == "command" {
                        try await screen.key("cmd+w", to: "Terminal")
                    }
                    continue
                }
                #expect(!ran, "\(folder)/\(item) ran with OSMates' quarantine")
                #expect(
                    try await screen.shows(timeout: .seconds(30)) { lines in
                        lines.contains { Self.isGatekeepersRefusal($0.text) }
                    }, "Gatekeeper's refusal of \(item): \(screen.textOrError())")
                try screen.clicks("Done")
                print("Quarantine: Gatekeeper refused \(item) carrying OSMates' quarantine.")
            }
        }
        for folder in ["\(home)/Back/marked", "\(home)/plain"] {
            let hello = try environment.osmatesSSH(name, "\(folder)/hello hi 2>&1; echo \"exit $?\"")
            print("Quarantine: \(folder)/hello from a shell: \(hello)")
            if folder.hasSuffix("plain") {
                #expect(
                    hello.contains("hi") && hello.contains("exit 0"), "\(folder)/hello without quarantine: \(hello)")
            }
        }
        try await bringsTerminalBack(screen)
    }
}
