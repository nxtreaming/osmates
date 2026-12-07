import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct WindowsDriverSetTests {
    let set = WindowsDriverSet.current

    @Test func hasAStableIDOfItsFilesAndServiceSettings() {
        #expect(set.id.count == 16 && set.id.allSatisfy(\.isHexDigit))
        #expect(WindowsDriverSet.current.id == set.id)
        var changed = set
        changed.drivers[0].files["viogpudo.sys"] = String(repeating: "0", count: 64)
        #expect(changed.id != set.id, "one digest")
        var service = set
        service.service.failureActions = "restart/1000"
        #expect(service.id != set.id, "one service setting")
        var renamed = set
        renamed.name = "another name"
        #expect(renamed.id == set.id, "the name is not part of it")
    }

    // The first logon's order, which the answer disc keeps (ADR-0114).
    @Test func keepsTheFirstLogonsOrder() {
        #expect(
            set.steps == [
                .driver(.display), .driver(.network), .driver(.fileSystem), .installer(.winFsp), .serviceProgram,
                .serviceSettings(.standard),
            ])
        #expect(set.folders == ["viogpudo", "netkvm", "viofs", "winfsp"])
        #expect(set.files.count == 13 && set.files.first?.description == "viogpudo/viogpudo.cat")
    }

    // A newer release of either project in ThirdParty is a new set, under its versions.
    @Test func isNamedByThirdPartysVersions() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func version(_ component: String) throws -> String {
            let data = try Data(contentsOf: repository.appending(path: "ThirdParty/\(component)/component.json"))
            let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try #require(manifest["version"] as? String)
        }
        let winFsp = try version("winfsp").split(separator: ".").prefix(2).joined(separator: ".")
        #expect(set.name == "virtio-win \(try version("virtio-win")) and WinFsp \(winFsp)")
    }

    @Test(
        arguments: [
            (nil, nil, false, false, true),
            (WindowsDriverRecord.setup(), nil, false, false, false),
            (WindowsDriverRecord(set: "0123456789abcdef", name: "older"), nil, false, false, true),
            (
                WindowsDriverRecord(set: "0123456789abcdef", name: "older"), WindowsDriverSet.current.id, false, false,
                false
            ),
            (nil, WindowsDriverSet.current.id, false, false, false),
            (nil, WindowsDriverSet.current.id, true, false, true),
            (WindowsDriverRecord.setup(), nil, true, false, true),
            (nil, nil, false, true, false),
            (nil, nil, true, true, false),
        ] as [(WindowsDriverRecord?, String?, Bool, Bool, Bool)])
    func isDueOnceASetUnlessUndoneOrOnTheBasicDisplay(
        _ record: WindowsDriverRecord?, _ undone: String?, _ forced: Bool, _ basicDisplay: Bool, _ due: Bool
    ) {
        #expect(set.isDue(record: record, undone: undone, forced: forced, basicDisplay: basicDisplay) == due)
    }

    // Microsoft's return values: one INF a call for pnputil, and Windows Installer's (ADR-0114).
    @Test func judgesTheToolsExitCodes() {
        func pnputil(_ code: Int32, device: Bool = true) -> WindowsDriverResult.Outcome {
            WindowsDriverResult(item: .viogpudo, pnputil: code, hasDevice: device).outcome
        }
        #expect(pnputil(0) == .installed)
        #expect(pnputil(259) == .kept && pnputil(259, device: false) == .staged)
        #expect(pnputil(3010) == .installedAtRestart && pnputil(1641) == .installedAtRestart)
        #expect(pnputil(1) == .failed)
        #expect(WindowsDriverResult(item: .viogpudo, pnputil: nil, hasDevice: true).outcome == .failed)
        func msiexec(_ code: Int32) -> WindowsDriverResult.Outcome { WindowsDriverResult(msiexec: code).outcome }
        #expect(msiexec(0) == .done && msiexec(1638) == .kept && msiexec(3010) == .doneAtRestart)
        #expect(msiexec(1618) == .notRun && msiexec(1603) == .failed)
        #expect(WindowsDriverResult(msiexec: 1603).spoken == "WinFsp failed with 1603")
    }

    // A bare name searches PATH first as LocalSystem; the environment is the system's only (ADR-0114).
    @Test func runsEveryToolByItsFullSystemPath() {
        for tool in WindowsGuestTool.allCases {
            #expect(tool.path.hasPrefix("C:\\Windows\\System32\\") && tool.path.hasSuffix(".exe"), "\(tool)")
            let request = tool.request(["/?"])
            #expect(request.arguments == [tool.path, "/?"])
            #expect(
                request.environment == [
                    "SystemRoot": "C:\\Windows", "windir": "C:\\Windows", "PATH": "C:\\Windows\\System32",
                ])
            #expect(request.timeout == .seconds(300) && !request.runsOnDesktop && request.user == nil)
            #expect(throws: Never.self) { try request.validate() }
        }
        #expect(WindowsGuestTool.powerShell.path == "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe")
    }

    // Through -EncodedCommand by PowerShell's full path, with the reason written as UTF-8 (ADR-0114).
    @Test func waitsForTheSharesServiceThroughAnEncodedScript() throws {
        for (request, state) in [
            (WindowsGuestTool.stopService("VirtioFsSvc"), "Stopped"),
            (WindowsGuestTool.startService("VirtioFsSvc"), "Running"),
        ] {
            #expect(
                Array(request.arguments.dropLast()) == [
                    WindowsGuestTool.powerShell.path, "-NoProfile", "-NonInteractive", "-EncodedCommand",
                ])
            #expect(request.environment == WindowsGuestTool.environment && request.timeout == .seconds(300))
            let argument = try #require(request.arguments.last)
            let encoded = try #require(Data(base64Encoded: argument))
            let script = String(
                decoding: stride(from: 0, to: encoded.count, by: 2).map {
                    UInt16(encoded[$0]) | UInt16(encoded[$0 + 1]) << 8
                }, as: UTF16.self)
            #expect(script.contains("Get-Service -Name 'VirtioFsSvc'"), "\(script)")
            #expect(script.contains("WaitForStatus('\(state)', [TimeSpan]::FromSeconds(30))"), "\(script)")
            #expect(script.contains("[Text.Encoding]::UTF8.GetBytes($_.Exception.Message)"), "\(script)")
            #expect(!script.contains("[Console]::Out.Write"))
        }
    }

    // A Mount Manager drive, which Run as administrator needs, written by the same encoded script as the waits; the
    // set's id takes it, so a machine on the previous set gets it at its next driver pass (ADR-0043).
    @Test func givesTheSharesAMountManagerDrive() throws {
        let request = WindowsGuestTool.setSharesMountPoint
        #expect(Array(request.arguments.prefix(1)) == [WindowsGuestTool.powerShell.path])
        let argument = try #require(request.arguments.last)
        let encoded = try #require(Data(base64Encoded: argument))
        let script = String(
            decoding: stride(from: 0, to: encoded.count, by: 2).map {
                UInt16(encoded[$0]) | UInt16(encoded[$0 + 1]) << 8
            }, as: UTF16.self)
        #expect(script.contains("'ZYXWVUTSRQPONMLKJIHGFED'"), "\(script)")
        #expect(
            script.contains(
                "New-ItemProperty -Path $k -Name MountPoint -PropertyType String -Value ('\\\\.\\' + $free + ':')"),
            "\(script)")
        #expect(script.contains("[Text.Encoding]::UTF8.GetBytes($_.Exception.Message)"))
        for statement in ShareServiceSettings.mountPointStatements {
            #expect(!["\"", "^", "!", "%"].contains { statement.contains($0) }, "\(statement)")
        }
        #expect(ShareServiceSettings.standard.lines.contains { $0.hasPrefix("mount point $k = 'HKLM:") })
    }

    // Only Administrators, SYSTEM and TrustedInstaller write there (ADR-0114).
    @Test func stagesBesideTheAgent() {
        #expect(set.stagingFolder == "C:\\Program Files\\OSMates\\Drivers\\\(set.id)")
        #expect(set.stagedFolder("viofs") == "C:\\Program Files\\OSMates\\Drivers\\\(set.id)\\viofs")
        #expect(
            ShareServiceSettings.standard.serviceArguments(creating: false) == [
                "config", "VirtioFsSvc", "binPath=", "\"C:\\Program Files\\OSMates\\virtiofs.exe\"", "start=", "auto",
                "depend=", "VirtioFsDrv", "DisplayName=", "VirtIO-FS Service",
            ])
    }

    @Test func recordsNoGuestWords() throws {
        let pass = WindowsDriverPass(set: set.id, name: set.name, snapshot: UUID(), snapshotName: "Before")
        let report = WindowsDriverReport(
            pass, results: [WindowsDriverResult(item: .netkvm, outcome: .failed, exitCode: 5, output: "Access denied")])
        let record = WindowsDriverRecord(report)
        #expect(record.results == [WindowsDriverResult(item: .netkvm, outcome: .failed, exitCode: 5)])
        #expect(record.snapshot == pass.snapshot && record.snapshotName == "Before" && !record.isSetup)
    }
}
