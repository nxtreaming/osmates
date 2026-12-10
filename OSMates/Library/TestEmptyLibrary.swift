#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain

    // The library of a person without machines, whatever this Mac holds.
    nonisolated struct TestEmptyLibrary: VirtualMachineService {
        static let key = "TestEmptyLibrary"

        let service: any VirtualMachineService

        func library(includingSpace: Bool) async throws -> LibraryListing {
            LibraryListing(networks: try await service.library(includingSpace: includingSpace).networks)
        }

        func virtualMachines() async throws -> [VirtualMachineStatus] {
            []
        }

        func status() async throws -> ServiceStatus {
            try await service.status()
        }

        func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus {
            try await service.start(spec)
        }

        func stop(_ id: VirtualMachineID, force: Bool, workspace: WorkspaceAtStop, discardingMemory: Bool)
            async throws -> String?
        {
            try await service.stop(id, force: force, workspace: workspace, discardingMemory: discardingMemory)
        }

        func suspendMachine(named name: String) async throws -> VirtualMachineStatus {
            try await service.suspendMachine(named: name)
        }

        func pause(_ id: VirtualMachineID) async throws {
            try await service.pause(id)
        }

        func resume(_ id: VirtualMachineID) async throws {
            try await service.resume(id)
        }

        func info(of machine: String, includingSpace: Bool) async throws -> MachineInfo {
            try await service.info(of: machine, includingSpace: includingSpace)
        }

        func change(_ change: MachineSettingChange, of machine: String) async throws -> MachineInfo {
            try await service.change(change, of: machine)
        }

        func remountShares(of machine: String) async throws -> ShareMount {
            try await service.remountShares(of: machine)
        }

        func isolate(_ machine: String, network: IsolationNetwork) async throws -> IsolationReport {
            try await service.isolate(machine, network: network)
        }

        func usbDevices(of machine: String) async throws -> USBDeviceListing {
            try await service.usbDevices(of: machine)
        }

        func attachUSB(_ device: USBDeviceSelector, to machine: String) async throws -> USBDeviceChange {
            try await service.attachUSB(device, to: machine)
        }

        func detachUSB(_ device: USBDeviceSelector, from machine: String) async throws -> USBDeviceChange {
            try await service.detachUSB(device, from: machine)
        }

        func screenshot(of id: VirtualMachineID, display: Int) async throws -> Screenshot {
            try await service.screenshot(of: id, display: display)
        }

        func displayState(of id: VirtualMachineID, display: Int) async throws -> DisplayState {
            try await service.displayState(of: id, display: display)
        }

        func waitForDisplay(
            of id: VirtualMachineID, display: Int, until condition: DisplayCondition, timeout: Duration
        ) async throws -> DisplayWait {
            try await service.waitForDisplay(of: id, display: display, until: condition, timeout: timeout)
        }

        func perform(_ actions: [InputAction], on id: VirtualMachineID, frame: FrameID?) async throws {
            try await service.perform(actions, on: id, frame: frame)
        }

        func showWindow(of id: VirtualMachineID) async throws {
            try await service.showWindow(of: id)
        }

        func resizeDisplay(of machine: String, display: Int, width: Int, height: Int, scale: Int?) async throws
            -> DisplayResizeResult
        {
            try await service.resizeDisplay(of: machine, display: display, width: width, height: height, scale: scale)
        }

        func setSeamless(machine: String, on: Bool) async throws -> SeamlessState {
            try await service.setSeamless(machine: machine, on: on)
        }

        func guest(_ request: GuestRequest, in id: VirtualMachineID) async throws -> GuestReply {
            try await service.guest(request, in: id)
        }

        func waitForGuestAgent(of id: VirtualMachineID, upTo wait: Duration) async throws -> GuestAgentWait {
            try await service.waitForGuestAgent(of: id, upTo: wait)
        }

        func signIn(_ machine: String, assumingLocked: Bool) async throws -> Verification {
            try await service.signIn(machine, assumingLocked: assumingLocked)
        }

        func setPassword(_ password: String, of machine: String) async throws {
            try await service.setPassword(password, of: machine)
        }

        func sshEndpoint(of machine: String, user: String?, renewHostKey: Bool) async throws -> SSHEndpoint {
            try await service.sshEndpoint(of: machine, user: user, renewHostKey: renewHostKey)
        }

        func openGuestStream(of machine: String, port: UInt16) async throws -> FileHandle {
            try await service.openGuestStream(of: machine, port: port)
        }

        func changeForwards(of machine: String, adding: [PortForward], removing: [PortForward.Key]) async throws
            -> [ForwardStatus]
        {
            try await service.changeForwards(of: machine, adding: adding, removing: removing)
        }

        func templates() async throws -> [MachineTemplate] {
            try await service.templates()
        }

        func latestRestoreImage() async throws -> RestoreImage {
            try await service.latestRestoreImage()
        }

        func thumbnail(of machine: VirtualMachineID) async throws -> MachineThumbnail? {
            try await service.thumbnail(of: machine)
        }

        func inspectInstallationFile(_ file: HandedFile, for template: String) async throws -> InstallationFileInfo {
            try await service.inspectInstallationFile(file, for: template)
        }

        func inspectDiskImage(_ file: HandedFile) async throws -> DiskImageInfo {
            try await service.inspectDiskImage(file)
        }

        func offeredChecksum(for url: URL) async throws -> URL? {
            try await service.offeredChecksum(for: url)
        }

        func surveyImport(_ source: HandedSource) async throws -> ImportSurvey {
            try await service.surveyImport(source)
        }

        func writePreparationDisc(into file: FileHandle) async throws {
            try await service.writePreparationDisc(into: file)
        }

        func storageEstimate(
            template: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL?, image: DiskImageInfo?,
            volume: String?
        ) async throws -> StorageEstimate {
            try await service.storageEstimate(
                template: template, diskSize: diskSize, file: file, imageURL: imageURL, image: image, volume: volume)
        }

        func cloneMachine(_ request: CloneRequest) async throws -> MachineDetails {
            try await service.cloneMachine(request)
        }

        func makeTemplate(of machine: String) async throws -> MachineDetails {
            try await service.makeTemplate(of: machine)
        }

        func removeTemplate(of machine: String) async throws -> MachineDetails {
            try await service.removeTemplate(of: machine)
        }

        func startMachine(named name: String, options: StartOptions) async throws -> VirtualMachineStatus {
            try await service.startMachine(named: name, options: options)
        }

        func restartMachine(named name: String) async throws -> VirtualMachineStatus {
            try await service.restartMachine(named: name)
        }

        func deleteMachine(named name: String) async throws {
            try await service.deleteMachine(named: name)
        }

        func setMachineBackups(included: Bool) async throws {
            try await service.setMachineBackups(included: included)
        }

        func createSnapshot(of machine: String, named name: String?, includingMemory: Bool, force: Bool)
            async throws -> SnapshotRecord
        {
            try await service.createSnapshot(of: machine, named: name, includingMemory: includingMemory, force: force)
        }

        func snapshotCodeSession(of machine: String, agent: CodingAgent) async throws -> SnapshotRecord {
            try await service.snapshotCodeSession(of: machine, agent: agent)
        }

        func snapshots(of machine: String, includingReclaimableBytes: Bool) async throws -> [SnapshotDetails] {
            try await service.snapshots(of: machine, includingReclaimableBytes: includingReclaimableBytes)
        }

        func revert(_ machine: String, to snapshot: String) async throws -> RevertResult {
            try await service.revert(machine, to: snapshot)
        }

        func deleteSnapshot(_ snapshot: String, of machine: String, force: Bool) async throws {
            try await service.deleteSnapshot(snapshot, of: machine, force: force)
        }

        func editSnapshot(_ snapshot: String, of machine: String, _ edit: SnapshotEdit) async throws
            -> SnapshotRecord
        {
            try await service.editSnapshot(snapshot, of: machine, edit)
        }

        func snapshotScreen(_ snapshot: String, of machine: String) async throws -> Data? {
            try await service.snapshotScreen(snapshot, of: machine)
        }

        func resourceLimits(of machine: String) async throws -> ResourceLimits {
            try await service.resourceLimits(of: machine)
        }

        func log(_ source: MachineLogSource, of machine: String, limit: Int) async throws -> String {
            try await service.log(source, of: machine, limit: limit)
        }

        func events(after sequence: UInt64?, of machine: String?, waiting wait: Duration) async throws
            -> [VirtualMachineEvent]
        {
            try await service.events(after: sequence, of: machine, waiting: wait)
        }

        func acquireControl(of machine: String, minutes: Int?, waiting wait: Duration) async throws -> MachineLease {
            try await service.acquireControl(of: machine, minutes: minutes, waiting: wait)
        }

        func releaseControl(of machine: String) async throws {
            try await service.releaseControl(of: machine)
        }

        func control(_ change: PersonControl, of machine: String) async throws -> MachineLease? {
            try await service.control(change, of: machine)
        }

        func undoAgentSession(of machine: String, expecting snapshot: SnapshotRecord.ID) async throws -> RevertResult {
            try await service.undoAgentSession(of: machine, expecting: snapshot)
        }
    }
#endif
