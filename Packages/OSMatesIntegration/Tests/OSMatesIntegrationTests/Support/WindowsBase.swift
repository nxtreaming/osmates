import Foundation
import OSMatesDomain
import OSMatesImages
import OSMatesIntegrationSupport
import OSMatesTesting

typealias WindowsBase = LibraryBase<WindowsBaseManifest>
typealias WindowsLibrary = BaseLibrary<WindowsBaseManifest>

// What the Windows base adds to the shared one: its inputs and reasons, its devices and a run's mark (ADR-0055).
extension BaseLibrary where Manifest == WindowsBaseManifest {
    func reasons(
        _ base: WindowsBase, against inputs: WindowsBaseManifest.Inputs, in environment: IntegrationEnvironment
    )
        -> [String]
    {
        switch base.manifest {
        case nil:
            return ["\(base.name) is unfinished: make windows-base did not write its manifest"]
        case .failure(let error):
            return [String(describing: error)]
        case .success(let manifest):
            do {
                return manifest.staleness(
                    against: inputs, observed: try observed(base, manifest, environment), now: .now)
            } catch {
                return ["\(base.name)'s bundle cannot be read: \(error)"]
            }
        }
    }

    func candidates(against inputs: WindowsBaseManifest.Inputs, in environment: IntegrationEnvironment)
        -> [WindowsBaseManifest.Candidate]
    {
        bases.map {
            WindowsBaseManifest.Candidate(
                name: $0.name, inputs: $0.readableManifest?.inputs,
                reasons: reasons($0, against: inputs, in: environment), isRunning: $0.isRunning,
                runningClones: $0.runningClones)
        }
    }

    func observed(_ base: WindowsBase, _ manifest: WindowsBaseManifest, _ environment: IntegrationEnvironment) throws
        -> WindowsBaseManifest.Observed
    {
        let machine =
            base.listed?.configuration.map { WindowsBaseManifest.Machine($0) }
            ?? (try? MachineConfiguration.decode(Data(contentsOf: base.bundle.configuration))).map {
                WindowsBaseManifest.Machine($0)
            }
        return WindowsBaseManifest.Observed(
            isListed: base.listed != nil, firmwareCode: try Self.sha256(of: base.bundle.firmwareCode),
            machine: machine ?? manifest.inputs.machine,
            files: try Self.stamps(of: base.bundle), snapshots: try snapshots(of: base, in: environment))
    }

    // A clone that listed other devices marks its base, which the next make windows-base makes again.
    static func mark(_ base: WindowsBase, _ lines: [String]) throws {
        guard case .success(var manifest)? = manifest(in: base.bundle) else { return }
        manifest.hardwareChanged = WindowsBaseManifest.HardwareChange(seenAt: .now, tree: tree(), lines: lines)
        try write(manifest, to: base.bundle)
    }

    static func sha256(of file: URL) throws -> String {
        try IntegrationTests.Windows.digest(of: file).map { String(format: "%02x", $0) }.joined()
    }

    // The ISO read as osmatesd reads it, for the pinned setup its answer file installs (ADR-0115).
    static func inputs(iso: URL) async throws -> WindowsBaseManifest.Inputs {
        let media = try await WindowsMediaReader.inThisProcess.read(FileHandle(forReadingFrom: iso)).result()
        return try await inputs(
            iso: WindowsBaseManifest.Media(
                name: iso.lastPathComponent, sha256: sha256(of: iso), windows: WindowsSetup.pinned(in: media)))
    }

    // The ISO, the firmware a creation gets now, and the tree's variable store, answer disc and machine defaults.
    static func inputs(iso: WindowsBaseManifest.Media) async throws -> WindowsBaseManifest.Inputs {
        let firmware = try await ImageCache(unpacker: .inThisProcess).firmware(.edk2SecureBoot)
        let scale = MachineTemplate.windows.display?.scale ?? 1
        return WindowsBaseManifest.Inputs(
            iso: iso,
            firmware: WindowsBaseManifest.Firmware(version: firmware.version, sha256: try sha256(of: firmware.code)),
            variableStore: try WindowsBaseManifest.variableStoreDigest(template: Data(contentsOf: firmware.variables)),
            answerDisc: iso.windows.map {
                WindowsBaseManifest.AnswerDisc(password: IntegrationTests.Windows.password, scale: scale, windows: $0)
                    .digest
            } ?? "none: the base predates the answer file's choices",
            machine: .windows)
    }

    // The PCI, USB, ACPI, HID, SCSI and display devices Windows lists, by class, first hardware ID and location: no
    // instance ID and no serial, which a clone has its own of (ADR-0039).
    static var inventory: String {
        """
        $d = @(Get-PnpDevice -PresentOnly | ? { $_.InstanceId -match '^(ACPI|PCI|USB|HID|SCSI|DISPLAY)\\\\' }); \
        $l = @{}; $d | Get-PnpDeviceProperty -KeyName DEVPKEY_Device_LocationInfo -ErrorAction SilentlyContinue | \
        % { $l[$_.InstanceId] = $_.Data }; $d | % { $_.Class + '|' + @($_.HardwareID)[0] + '|' + $l[$_.InstanceId] }
        """
    }

    // Right after the first logon a device may still be installing, so the list counts once two reads 15 seconds
    // apart agree.
    static func devices(of name: String, in environment: IntegrationEnvironment) async throws -> [String] {
        let deadline = SuspendingClock.now + .seconds(180)
        var last: [String]?
        while true {
            let output = try? environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", inventory)
            let lines = output.map {
                $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter {
                    !$0.isEmpty
                }.sorted()
            }
            if let lines, !lines.isEmpty, lines == last { return lines }
            last = lines ?? last
            guard SuspendingClock.now + .seconds(15) < deadline else {
                throw CommandFailure(
                    command: "Get-PnpDevice", output: "\(name)'s devices did not settle in 180 s: \(last ?? [])")
            }
            try await Task.sleep(for: .seconds(15), clock: .suspending)
        }
    }
}
