import Foundation
import Testing

// A Windows guest's build and its cumulative update, staged with DISM, which the Windows suite's servicing-stop and the
// release soak install (ADR-0060, ADR-0118).
enum WindowsServicing {
    // The build Windows runs, as "26300.9711".
    static func build(of name: String, in environment: IntegrationEnvironment) throws -> String {
        try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "$v = Get-ItemProperty 'HKLM:\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion'; "
                + "\"$($v.CurrentBuild).$($v.UBR)\"")
    }

    static func isOlder(_ build: String, than pin: String) -> Bool {
        let (have, want) = (
            build.split(separator: ".").compactMap { Int($0) }, pin.split(separator: ".").compactMap { Int($0) }
        )
        return have.lexicographicallyPrecedes(want)
    }

    // One of Microsoft's pending-restart checks, which says a staged update waits for the restart.
    static func rebootPending(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
        try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "Test-Path 'HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Component Based Servicing\\RebootPending'"
        )
            == "True"
    }

    // The System log's events of these ids since a time of the guest's clock, as a FILETIME.
    static func systemEvents(ids: [Int], since: String, of name: String, in environment: IntegrationEnvironment) throws
        -> Int
    {
        let list = ids.map(String.init).joined(separator: ",")
        return Int(
            try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "@(Get-WinEvent -FilterHashtable @{LogName='System';Id=\(list);"
                    + "StartTime=[DateTime]::FromFileTimeUtc(\(since))} -ErrorAction SilentlyContinue).Count"))
            ?? -1
    }

    static let dismResult = "C:\\Users\\Public\\osmates-dism.txt"

    // Copies the update's packages into the guest and runs DISM on them in the background.
    static func stage(_ packages: [URL], on name: String, in environment: IntegrationEnvironment) throws {
        _ = try? environment.exec(name, ["cmd.exe", "/c", "mkdir C:\\osmates-update & del /q \(Self.dismResult)"])
        for package in packages {
            try environment.run(
                environment.cli, "vm", "copy", package.path, "\(name):C:\\osmates-update\\", timeout: .seconds(1800)
            )
        }
        // DISM's exit code; 3010 asks for the restart that applies the update.
        let install =
            packages.map { "C:\\osmates-update\\\($0.lastPathComponent)" }.map {
                "& DISM.exe /Online /Add-Package /PackagePath:\($0) /NoRestart /Quiet; "
                    + "if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 3010) { Set-Content \(Self.dismResult) $LASTEXITCODE; exit }; "
            }.joined() + "Set-Content \(Self.dismResult) 0"
        _ = try environment.detach(name, ["powershell.exe", "-NoProfile", "-Command", install])
    }

    static func waitForTheStaging(on name: String, in environment: IntegrationEnvironment) async throws {
        var code = ""
        #expect(
            try await environment.eventually(timeout: .seconds(3600)) {
                code = (try? environment.guestOutput(name, "cmd.exe", "/c", "type \(Self.dismResult)")) ?? ""
                return !code.isEmpty
            }, "DISM did not end within an hour on \(name)")
        try #require(code == "0", "DISM answered \(code) on \(name)")
        try #require(try rebootPending(name, in: environment), "DISM staged nothing for the restart on \(name)")
    }
}
