import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import XPC
import os

// Uses the session the worker opened to the daemon, so the worker needs no listener of its own.
struct XPCMachineControl: MachineControl {
    let session: XPCSession
    // osmatesd's, which every request carries.
    let build: String
    // The serialisation of the network a lease names, which a join carries.
    var networkObject: DaemonListener.NetworkObjectProvider = { _ in nil }

    func screenshot(display: Int, maxPixelSize: Int?) async throws -> Screenshot {
        try await send(.screenshot(maxPixelSize: maxPixelSize, display: display)) {
            if case .screenshot(let image) = $0 { image } else { nil }
        }
    }

    func displayState(display: Int) async throws -> DisplayState {
        try await send(.displayState(display: display)) {
            if case .displayState(let state) = $0 { state } else { nil }
        }
    }

    func waitForDisplay(_ condition: DisplayCondition, timeout: Duration, display: Int) async throws -> DisplayWait {
        try await send(.waitForDisplay(condition, timeout: timeout, display: display)) {
            if case .displayWait(let wait) = $0 { wait } else { nil }
        }
    }

    func perform(_ actions: [InputAction], by caller: InputCaller, origin: InputOrigin, frame: FrameID?) async throws {
        try await send(.perform(actions, by: caller, origin: origin, frame: frame)) {
            if case .done = $0 { () } else { nil }
        }
    }

    func callerEnded(_ caller: InputCaller) async throws {
        try await send(.callerEnded(caller)) { if case .done = $0 { () } else { nil } }
    }

    func showWindow() async throws {
        try await send(.showWindow) { if case .done = $0 { () } else { nil } }
    }

    func beginControl(_ state: ControlState) async throws -> Bool {
        try await send(.beginControl(state)) {
            if case .controlBegan(let paused) = $0 { paused } else { nil }
        }
    }

    func showControl(_ state: ControlState?) async throws {
        try await send(.showControl(state)) { if case .done = $0 { () } else { nil } }
    }

    func resizeDisplay(_ display: DisplaySpec, on index: Int) async throws -> DisplayResizeResult {
        try await send(.resizeDisplay(display, display: index)) {
            if case .displayResize(let result) = $0 { result } else { nil }
        }
    }

    func snapshot(into directory: URL, includingMemory: Bool) async throws -> SnapshotTaken {
        try await send(.snapshot(into: directory, includingMemory: includingMemory)) {
            if case .snapshot(let taken) = $0 { taken } else { nil }
        }
    }

    func guest(_ request: GuestRequest) async throws -> GuestReply {
        try await send(.guest(request)) { if case .guest(let reply) = $0 { reply } else { nil } }
    }

    func waitForAgent(upTo wait: Duration) async throws -> GuestAgentWait {
        try await send(.waitForAgent(wait)) { if case .guestAgentWait(let wait) = $0 { wait } else { nil } }
    }

    func agentStatus() async -> GuestAgentStatus {
        do {
            return try await send(.agentStatus) { if case .agentStatus(let status) = $0 { status } else { nil } }
        } catch {
            return GuestAgentStatus(problem: ServiceError.text(of: error))
        }
    }

    func workerLog() async throws -> String {
        try await send(.workerLog) { if case .log(let text) = $0 { text } else { nil } }
    }

    func apply(_ change: MachineSettingChange) async throws {
        try await send(.apply(change)) { if case .done = $0 { () } else { nil } }
    }

    func applyEgress(_ policy: EgressPolicy, over revision: Int) async throws -> EgressApplied {
        try await send(.applyEgress(policy, over: revision)) {
            if case .egressApplied(let applied) = $0 { applied } else { nil }
        }
    }

    func settleEgress() async throws -> AppliedEgress {
        try await send(.settleEgress) { if case .egressSettled(let settled) = $0 { settled } else { nil } }
    }

    func egressStatus() async throws -> EgressStatus {
        try await send(.egressStatus) { if case .egressStatus(let status) = $0 { status } else { nil } }
    }

    func clipboardStatus() async throws -> ClipboardStatus {
        try await send(.clipboardStatus) { if case .clipboardStatus(let status) = $0 { status } else { nil } }
    }

    func soundStatus() async throws -> SoundStatus? {
        try await send(.soundStatus) { if case .soundStatus(let status) = $0 { .some(status) } else { nil } }
    }

    func cameraStatus() async throws -> CameraStatus? {
        try await send(.cameraStatus) { if case .cameraStatus(let status) = $0 { .some(status) } else { nil } }
    }

    func startVideo(into file: URL, session: AgentSessionID, limits: VideoLimits) async throws {
        try await send(.startVideo(into: file, session: session, limits: limits)) {
            if case .done = $0 { () } else { nil }
        }
    }

    func stopVideo(session: AgentSessionID) async throws -> VideoSummary? {
        try await send(.stopVideo(session: session)) { reply -> VideoSummary?? in
            if case .video(let summary) = reply { summary } else { nil }
        }
    }

    func shares() async throws -> [ShareStatus] {
        try await send(.shares) { if case .shares(let statuses) = $0 { statuses } else { nil } }
    }

    func discDrives() async throws -> [DiscDrive] {
        try await send(.discDrives) { if case .discDrives(let drives) = $0 { drives } else { nil } }
    }

    func usbDevices() async throws -> USBDeviceListing {
        try await send(.usbDevices) { if case .usbDevices(let listing) = $0 { listing } else { nil } }
    }

    func attachUSB(_ device: USBDeviceSelector) async throws -> USBDeviceChange {
        try await send(.attachUSB(device)) { if case .usbDeviceChange(let change) = $0 { change } else { nil } }
    }

    func detachUSB(_ device: USBDeviceSelector) async throws -> USBDeviceChange {
        try await send(.detachUSB(device)) { if case .usbDeviceChange(let change) = $0 { change } else { nil } }
    }

    // The worker's nil is an answer: the machine cannot tell.
    func activity() async throws -> MachineActivity? {
        try await send(.activity) { reply -> MachineActivity?? in
            if case .activity(let activity) = reply { activity } else { nil }
        }
    }

    func memory() async throws -> MachineMemory? {
        try await send(.memory) { reply -> MachineMemory?? in
            if case .memory(let memory) = reply { memory } else { nil }
        }
    }

    func machineDisplays() async throws -> MachineDisplays? {
        try await send(.displays) { reply -> MachineDisplays?? in
            if case .displays(let displays) = reply { displays } else { nil }
        }
    }

    func remountShares() async throws -> ShareMount {
        try await send(.remountShares) { if case .shareMount(let mount) = $0 { mount } else { nil } }
    }

    func pause() async throws {
        try await send(.pause) { if case .done = $0 { () } else { nil } }
    }

    func resume() async throws {
        try await send(.resume) { if case .done = $0 { () } else { nil } }
    }

    func powerOff() async throws {
        try await send(.powerOff) { if case .done = $0 { () } else { nil } }
    }

    func stop() async throws {
        try await send(.stop) { if case .done = $0 { () } else { nil } }
    }

    func suspend() async throws -> Suspension {
        try await send(.suspend) { if case .suspended(let suspension) = $0 { suspension } else { nil } }
    }

    func suspendRefusal() async throws -> SuspendRefusal? {
        try await send(.suspendRefusal) { reply -> SuspendRefusal?? in
            if case .suspendRefusal(let refusal) = reply { refusal } else { nil }
        }
    }

    func forwards() async throws -> [ForwardStatus] {
        try await send(.forwards) { if case .forwards(let statuses) = $0 { statuses } else { nil } }
    }

    func answerGuest(_ id: GuestHostCallID, _ answer: GuestHostAnswer) async throws -> Bool {
        try await send(.answerGuest(id, answer)) { if case .delivered(let delivered) = $0 { delivered } else { nil } }
    }

    func leaveSharedNetwork() async throws {
        try await send(.leaveSharedNetwork) { if case .done = $0 { () } else { nil } }
    }

    func joinSharedNetwork(_ join: SharedNetworkJoin) async throws {
        var attachment: XPCObject?
        if let lease = join.lease {
            guard let object = networkObject(lease) else {
                throw ServiceError.controlFailed("osmatesd has no network for the lease of \(join.network).")
            }
            attachment = XPCObject(object)
        }
        try await send(.joinSharedNetwork(join), attachment: attachment) { if case .done = $0 { () } else { nil } }
    }

    func setCredentialRoutes(_ routes: CredentialRoutes?) async throws {
        try await send(.setCredentialRoutes(routes)) { if case .done = $0 { () } else { nil } }
    }

    func noteEgress(_ records: [EgressRecord]) async throws {
        try await send(.noteEgress(records)) { if case .done = $0 { () } else { nil } }
    }

    func setTrust(_ request: GuestTrustRequest) async throws -> GuestTrustState {
        try await send(.setTrust(request)) { if case .trust(let state) = $0 { state } else { nil } }
    }

    func bitLocker(_ request: BitLockerRequest) async throws -> BitLockerAnswer {
        try await send(.bitLocker(request)) { if case .bitLocker(let answer) = $0 { answer } else { nil } }
    }

    func waitForWindowsBoot(timeout: Duration) async throws -> WindowsBootWait {
        try await send(.waitForWindowsBoot(timeout: timeout)) {
            if case .windowsBoot(let wait) = $0 { wait } else { nil }
        }
    }

    func setSeamless(_ on: Bool, opening: String?) async throws -> SeamlessState {
        try await send(.setSeamless(on: on, opening: opening)) {
            if case .seamless(let state) = $0 { state } else { nil }
        }
    }

    func seamlessState() async throws -> SeamlessState {
        try await send(.seamlessState) { if case .seamless(let state) = $0 { state } else { nil } }
    }

    // The worker's endpoint travels as the reply's attachment (ADR-0249 point 13).
    func seamlessEndpoint(app: String?, opened: Bool) async throws -> SeamlessEndpoint {
        let response: (reply: WorkerReply, attachment: XPCObject?)
        do {
            response = try await session.request(
                WorkerRequest.seamlessEndpoint(app: app, opened: opened), replyType: WorkerReply.self, build: build)
        } catch {
            throw ServiceError.controlFailed(String(describing: error))
        }
        switch response.reply {
        case .endpoint:
            do {
                return try MessageEnvelope.endpoint(from: response.attachment?.object)
            } catch {
                throw ServiceError.controlFailed(String(describing: error))
            }
        case .failure(let error):
            throw error
        case .rejected(let reason):
            throw ServiceError.controlFailed(reason)
        default:
            throw ServiceError.controlFailed("The worker sent an unexpected reply to an endpoint's request.")
        }
    }

    // The worker's end of the socket pair travels as the reply's attachment.
    func openGuestStream(port: UInt16) async throws -> FileHandle {
        let response: (reply: WorkerReply, attachment: XPCObject?)
        do {
            response = try await session.request(
                WorkerRequest.openGuestStream(port: port), replyType: WorkerReply.self, build: build)
        } catch {
            throw ServiceError.controlFailed(String(describing: error))
        }
        switch response.reply {
        case .guestStream:
            do {
                return try MessageEnvelope.socket(from: response.attachment?.object)
            } catch {
                throw ServiceError.controlFailed(String(describing: error))
            }
        case .failure(let error):
            throw error
        case .rejected(let reason):
            throw ServiceError.controlFailed(reason)
        default:
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a stream's request.")
        }
    }

    // The worker's end of the view's socket pair travels as the reply's attachment (ADR-0174).
    func openView(_ view: UUID, viewer: String) async throws -> FileHandle {
        let response: (reply: WorkerReply, attachment: XPCObject?)
        do {
            response = try await session.request(
                WorkerRequest.openView(view, viewer: viewer), replyType: WorkerReply.self, build: build)
        } catch {
            throw ServiceError.controlFailed(String(describing: error))
        }
        switch response.reply {
        case .view:
            do {
                return try MessageEnvelope.socket(from: response.attachment?.object)
            } catch {
                throw ServiceError.controlFailed(String(describing: error))
            }
        case .failure(let error):
            throw error
        case .rejected(let reason):
            throw ServiceError.controlFailed(reason)
        default:
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a view's request.")
        }
    }

    private func send<Value>(
        _ request: WorkerRequest, attachment: XPCObject? = nil, _ extract: (WorkerReply) -> Value?
    ) async throws -> Value {
        let interval = inputPathSignposter.beginInterval(
            "worker", id: inputPathSignposter.makeSignpostID(), "\(request.caseName, privacy: .public)")
        defer { inputPathSignposter.endInterval("worker", interval) }
        let reply: WorkerReply
        do {
            reply = try await session.request(
                request, replyType: WorkerReply.self, attachment: attachment, build: build
            ).reply
        } catch {
            throw ServiceError.controlFailed(String(describing: error))
        }
        switch reply {
        case .failure(let error):
            throw error
        case .rejected(let reason):
            throw ServiceError.controlFailed(reason)
        default:
            guard let value = extract(reply) else {
                throw ServiceError.controlFailed("The worker sent an unexpected reply to \(request).")
            }
            return value
        }
    }
}

extension WorkerRequest {
    // The request's own name, which a signpost may carry, as DaemonRequest.caseName.
    var caseName: String {
        Mirror(reflecting: self).children.first?.label ?? String(describing: self)
    }
}
