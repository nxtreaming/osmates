import Foundation
import OSMatesFakeMac
import OSMatesMobileApplication
import OSMatesMobileDomain
import OSMatesScreenViewer
import OSMatesScreenWire
import Synchronization

extension PairedMac {
    public static func sample(_ id: String = "studio", name: String = "Mac Studio") -> PairedMac {
        PairedMac(
            id: id, deviceID: "phone", name: name, pin: KeyPin(sha256: Data(repeating: 1, count: 32)),
            signingKey: Data([1]),
            sealingKey: Data([2]), addresses: [MacAddress(host: "mac-studio.local", kind: .localName)])
    }
}

public actor MemoryStore: MacStore {
    public private(set) var macs: [PairedMac]
    public private(set) var isBroken: Bool

    public init(_ macs: [PairedMac] = [], isBroken: Bool = false) {
        self.macs = macs
        self.isBroken = isBroken
    }

    public func repair() { isBroken = false }

    public func load() throws -> [PairedMac] {
        if isBroken { throw CocoaError(.fileReadCorruptFile) }
        return macs
    }

    public func save(_ macs: [PairedMac]) throws {
        if isBroken { throw CocoaError(.fileWriteOutOfSpace) }
        self.macs = macs
    }
}

// Answers each connect with what the test put next, and waits while there is nothing.
public final class ScriptedConnector: MacConnecting {
    public typealias Answer = @Sendable (PairedMac) -> Result<MacConnection, MacFailure>

    private let answers: AsyncStream<Answer>
    private let next: AsyncStream<Answer>.Continuation
    private let asked = Mutex<[PairedMac]>([])

    public init() { (answers, next) = AsyncStream.makeStream(of: Answer.self) }

    public var requests: [PairedMac] { asked.withLock { $0 } }

    public func answer(_ failure: MacFailure) { next.yield { _ in .failure(failure) } }

    public func answer(_ link: FakeLink, at address: MacAddress? = nil, addresses: [MacAddress]? = nil) {
        next.yield { mac in
            let addresses = addresses ?? mac.addresses
            let details = MacDetails(name: mac.name, macOSVersion: "27.1", appVersion: "0.9.0", addresses: addresses)
            link.set(details: details)
            return .success(MacConnection(link: link, address: address ?? addresses[0], details: details))
        }
    }

    // The others can't be reached. Each of `count` Macs asks once.
    public func answer(_ link: FakeLink, onlyAs id: String, of count: Int) {
        for _ in 0..<count {
            next.yield { mac in
                guard mac.id == id else { return .failure(.unreachable) }
                let details = MacDetails(name: mac.name, macOSVersion: "27.1", appVersion: "0.9.0", addresses: [])
                return .success(MacConnection(link: link, address: mac.addresses[0], details: details))
            }
        }
    }

    public func connect(to mac: PairedMac) async throws(MacFailure) -> MacConnection {
        asked.withLock { $0.append(mac) }
        var iterator = answers.makeAsyncIterator()
        guard let answer = await iterator.next() else { throw .unreachable }
        return try answer(mac).get()
    }
}

public final class FakeLink: MacLink {
    private struct State {
        var machines: [MachineSummary]
        var details = MacDetails(name: "Mac Studio", macOSVersion: "27.1", appVersion: "0.9.0", addresses: [])
        var failure: MacFailure?
        var readCount = 0
        var resumedAfter: [String?] = []
        var isRemoved = false
        var isClosed = false
        var picture: MachinePicture?
        var screens: [FakeScreen] = []
        var clipboard = ""
        var controlFailure: MacFailure?
        var controlHold: AsyncStream<Void>?
        var jobs: [MacJob] = []
        var creations: [Creation] = []
        var orders: [SentOrder] = []
        var answers: [Result<OrderAnswer, MacFailure>] = []
        var systems: [CatalogSystem] = []
        var settings = MachineSettings(tag: "1", name: Setting("Debian"))
        var settingsFailures: [MacFailure] = []
        var changes: [SettingsChange] = []
        var networkChanges: [NetworkChange] = []
        var snapshots = SnapshotList([MachineSnapshot(id: "s1", title: "Clean", createdAt: .distantPast)])
        var activity: [ActivityStep] = []
        var questions: [AgentQuestion] = []
        var questionAnswers: [SentAnswer] = []
        var answerFailures: [MacFailure] = []
        var answerHold: AsyncStream<Void>?
        var answerEnd: AsyncStream<Void>.Continuation?
        var notifications: [(isOn: Bool, account: String?)] = []
        var notificationsProblem: MacProblem?
        var recordings: [Recording] = []
        var isRecording = false
        var recordingSteps: [RecordingStep] = []
        var media: [String: Data] = [:]
        var watches: [PairedWatch] = []
        // By folder and path.
        var files: [MachinePlace: [MachineFile]] = [:]
        var uploads: [SentFile] = []
        var transferAnswers: [Result<Void, TransferFailure>] = []
        var transferHold: AsyncStream<Void>?
        var transferEnd: AsyncStream<Void>.Continuation?
        var continued: [String?] = []
        var guestAgent = MachineDetails.GuestAgent.missing
        var routes: [Result<TerminalRoute, MacFailure>] = []
        var acceptedKeys: [[String]] = []
        var acceptFailures: [MacFailure] = []
    }

    public struct SentFile: Hashable, Sendable {
        public var name: String
        public var place: MachinePlace
        public var data: Data
        public var key: OrderKey
    }

    public struct SentOrder: Hashable, Sendable {
        public var order: MacOrder
        public var key: OrderKey
        public var reason: String
    }

    private let state: Mutex<State>
    private let stream: AsyncThrowingStream<MacEvent, any Error>
    private let event: AsyncThrowingStream<MacEvent, any Error>.Continuation

    public init(machines: [MachineSummary] = [], picture: MachinePicture? = nil) {
        state = Mutex(State(machines: machines, picture: picture))
        (stream, event) = AsyncThrowingStream.makeStream(of: MacEvent.self)
    }

    public func send(_ change: MacEvent.Change, id: String? = nil) { event.yield(MacEvent(id: id, change: change)) }
    public func end(_ failure: MacFailure? = nil) { event.finish(throwing: failure) }
    public func set(machines: [MachineSummary]) { state.withLock { $0.machines = machines } }
    public func set(details: MacDetails) { state.withLock { $0.details = details } }
    public func refuse(_ failure: MacFailure?) { state.withLock { $0.failure = failure } }

    public func set(jobs: [MacJob]) { state.withLock { $0.jobs = jobs } }
    public func set(creations: [Creation]) { state.withLock { $0.creations = creations } }
    public func set(systems: [CatalogSystem]) { state.withLock { $0.systems = systems } }
    public func set(settings: MachineSettings) { state.withLock { $0.settings = settings } }
    public func set(snapshots: SnapshotList) { state.withLock { $0.snapshots = snapshots } }
    public func set(activity: [ActivityStep]) { state.withLock { $0.activity = activity } }
    // For the next orders, one after the other. Without one an order is done.
    public func answer(_ answers: Result<OrderAnswer, MacFailure>...) { state.withLock { $0.answers += answers } }
    public func refuseChanges(_ failures: MacFailure...) { state.withLock { $0.settingsFailures += failures } }

    public var orders: [SentOrder] { state.withLock { $0.orders } }
    public var changes: [SettingsChange] { state.withLock { $0.changes } }
    public var networkChanges: [NetworkChange] { state.withLock { $0.networkChanges } }
    public var readCount: Int { state.withLock { $0.readCount } }
    public var resumedAfter: [String?] { state.withLock { $0.resumedAfter } }
    public var isRemoved: Bool { state.withLock { $0.isRemoved } }
    public var isClosed: Bool { state.withLock { $0.isClosed } }

    public func events(after id: String?) -> AsyncThrowingStream<MacEvent, any Error> {
        state.withLock { $0.resumedAfter.append(id) }
        return stream
    }

    private func check() throws(MacFailure) {
        if let failure = state.withLock({ $0.failure }) { throw failure }
    }

    public func details() async throws(MacFailure) -> MacDetails {
        try check()
        return state.withLock { $0.details }
    }

    public func machines() async throws(MacFailure) -> [MachineSummary] {
        try check()
        return state.withLock { state in
            state.readCount += 1
            return state.machines
        }
    }

    public func machine(_ id: String) async throws(MacFailure) -> MachineDetails {
        try check()
        guard let machine = state.withLock({ $0.machines.first { $0.id == id } }) else {
            throw .refused(MacProblem(code: "noSuchMachine", title: "This machine isn't on this Mac."))
        }
        return MachineDetails(summary: machine, guestAgent: state.withLock { $0.guestAgent })
    }

    public func usage(of machineID: String) async throws(MacFailure) -> MachineUsage {
        try check()
        return MachineUsage(diskBytes: 64, usedBytes: 21)
    }

    public func picture(
        of machineID: String, unlessTagged tag: String?
    ) async throws(MacFailure) -> MachinePicture? {
        try check()
        guard let picture = state.withLock({ $0.picture }) else {
            throw .refused(MacProblem(code: "noPicture", title: "There is no picture."))
        }
        return picture.tag == tag ? nil : picture
    }

    // The views that were opened, the newest last.
    public var screens: [FakeScreen] { state.withLock { $0.screens } }
    public var clipboard: String { state.withLock { $0.clipboard } }
    public func refuseControl(_ failure: MacFailure?) { state.withLock { $0.controlFailure = failure } }
    // The Mac answers the next change of control once `end` is over.
    public func holdControl(until end: AsyncStream<Void>) { state.withLock { $0.controlHold = end } }

    public func openScreen(of machineID: String) async throws(MacFailure) -> any ScreenChannel {
        try check()
        let screen = state.withLock { state in
            let agent = state.machines.first { $0.id == machineID }?.agent
            let screen = FakeScreen(
                displays: [ScreenDisplay(id: 0, isPrimary: true, width: 1280, height: 800)],
                takesInput: agent?.isPaused != false)
            state.screens.append(screen)
            return screen
        }
        return screen.channel
    }

    public func takeControl(of machineID: String) async throws(MacFailure) { try await pauseAgent(of: machineID, true) }
    public func returnControl(of machineID: String) async throws(MacFailure) {
        try await pauseAgent(of: machineID, false)
    }

    private func pauseAgent(of machineID: String, _ isPaused: Bool) async throws(MacFailure) {
        let hold = state.withLock { state in
            defer { state.controlHold = nil }
            return state.controlHold
        }
        if let hold { for await _ in hold {} }
        try check()
        if let failure = state.withLock({ $0.controlFailure }) { throw failure }
        let screens = state.withLock { state in
            for index in state.machines.indices where state.machines[index].id == machineID {
                state.machines[index].agent?.isPaused = isPaused
            }
            return state.screens
        }
        for screen in screens { screen.set(takesInput: isPaused) }
        send(.machine(machineID))
    }

    public func clipboard(of machineID: String) async throws(MacFailure) -> String {
        try check()
        return clipboard
    }

    public func setClipboard(of machineID: String, to text: String) async throws(MacFailure) {
        try check()
        state.withLock { $0.clipboard = text }
    }

    // MARK: - Files and terminals

    public func set(files: [MachineFile], in place: MachinePlace) { state.withLock { $0.files[place] = files } }
    // For the next transfers, one after the other. Without one a transfer succeeds.
    public func answerTransfers(_ answers: Result<Void, TransferFailure>...) {
        state.withLock { $0.transferAnswers += answers }
    }
    // The next transfer gets halfway and stays there until `letTransfersGo`.
    public func holdNextTransfer() {
        let (hold, end) = AsyncStream.makeStream(of: Void.self)
        state.withLock { ($0.transferHold, $0.transferEnd) = (hold, end) }
    }
    public func letTransfersGo() { state.withLock { $0.transferEnd }?.finish() }
    public var uploads: [SentFile] { state.withLock { $0.uploads } }
    // The version each download went on with.
    public var continued: [String?] { state.withLock { $0.continued } }
    public func set(guestAgent: MachineDetails.GuestAgent) { state.withLock { $0.guestAgent = guestAgent } }
    public func answerTerminals(_ routes: Result<TerminalRoute, MacFailure>...) {
        state.withLock { $0.routes += routes }
    }
    public var acceptedKeys: [[String]] { state.withLock { $0.acceptedKeys } }
    public func refuseHostKeys(_ failures: MacFailure...) { state.withLock { $0.acceptFailures += failures } }

    // Two files a page.
    public func files(
        in place: MachinePlace, of machineID: String, after cursor: String?
    ) async throws(MacFailure) -> MachineFilePage {
        try check()
        guard let files = state.withLock({ $0.files[place] }) else {
            throw .refused(MacProblem(code: MacProblem.noSuchFile, title: "There is no such folder."))
        }
        let start = cursor.flatMap { cursor in files.firstIndex { $0.name == cursor } }.map { $0 + 1 } ?? 0
        let page = Array(files.dropFirst(start).prefix(2))
        return MachineFilePage(page, next: page.last == files.last ? nil : page.last?.name)
    }

    private func transfer(
        of count: Int64, _ progress: @Sendable (TransferProgress) -> Void
    ) async throws(TransferFailure) {
        do throws(MacFailure) { try check() } catch { throw .mac(error) }
        let hold = state.withLock { state in
            defer { state.transferHold = nil }
            return state.transferHold
        }
        progress(TransferProgress(bytes: count / 2, total: count, tag: "v1"))
        if let hold { for await _ in hold {} }
        guard !Task.isCancelled else { throw .mac(.unreachable) }
        let answer = state.withLock { $0.transferAnswers.isEmpty ? .success(()) : $0.transferAnswers.removeFirst() }
        try answer.get()
        progress(TransferProgress(bytes: count, total: count, tag: "v1"))
    }

    public func upload(
        _ file: URL, named name: String, to place: MachinePlace, of machineID: String, key: OrderKey,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws(TransferFailure) -> MachineFile {
        guard let data = try? Data(contentsOf: file) else { throw .fileUnavailable }
        state.withLock { $0.uploads.append(SentFile(name: name, place: place, data: data, key: key)) }
        try await transfer(of: Int64(data.count), progress)
        return MachineFile(name: name, kind: .file, sizeBytes: Int64(data.count))
    }

    public func download(
        _ place: MachinePlace, of machineID: String, to file: URL, continuing tag: String?,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws(TransferFailure) {
        state.withLock { $0.continued.append(tag) }
        let data = Data(place.path.utf8)
        try await transfer(of: Int64(data.count), progress)
        guard (try? data.write(to: file)) != nil else { throw .fileUnavailable }
    }

    public func openTerminal(
        of machineID: String, for publicKey: String
    ) async throws(MacFailure) -> TerminalRoute {
        try check()
        let route = state.withLock { $0.routes.isEmpty ? nil : $0.routes.removeFirst() }
        guard let route else { return TerminalRoute(socket: NoChannel(), userName: "osmates", hostKeys: []) }
        return try route.get()
    }

    public func acceptHostKeys(
        _ fingerprints: [String], of machineID: String, key: OrderKey
    ) async throws(MacFailure) {
        try check()
        let failure = state.withLock { state in
            state.acceptedKeys.append(fingerprints)
            return state.acceptFailures.isEmpty ? nil : state.acceptFailures.removeFirst()
        }
        if let failure { throw failure }
    }

    // MARK: -

    public func jobs() async throws(MacFailure) -> [MacJob] {
        try check()
        return state.withLock { $0.jobs }
    }

    public func job(_ id: String) async throws(MacFailure) -> MacJob {
        try check()
        guard let job = state.withLock({ $0.jobs.first { $0.id == id } }) else {
            throw .refused(MacProblem(code: MacProblem.noSuchJob, title: "This Mac no longer knows this work."))
        }
        return job
    }

    public func creations() async throws(MacFailure) -> [Creation] {
        try check()
        return state.withLock { $0.creations }
    }

    public func systems() async throws(MacFailure) -> [CatalogSystem] {
        try check()
        return state.withLock { $0.systems }
    }

    public func estimate(of systemID: String, diskBytes: Int64?) async throws(MacFailure) -> SpaceEstimate {
        try check()
        return SpaceEstimate(neededBytes: diskBytes ?? 0, availableBytes: 100, downloadBytes: 3)
    }

    public func snapshots(of machineID: String) async throws(MacFailure) -> SnapshotList {
        try check()
        return state.withLock { $0.snapshots }
    }

    public func picture(
        ofSnapshot id: String, of machineID: String
    ) async throws(MacFailure) -> MachinePicture {
        try check()
        throw .refused(MacProblem(code: "noPicture", title: "There is no picture."))
    }

    public func rename(
        snapshot id: String, of machineID: String, to name: String
    ) async throws(MacFailure) -> MachineSnapshot {
        try check()
        return MachineSnapshot(id: id, title: name, createdAt: .distantPast)
    }

    public func keep(
        _ isKept: Bool, snapshot id: String, of machineID: String
    ) async throws(MacFailure) -> MachineSnapshot {
        try check()
        return MachineSnapshot(id: id, title: "Clean", createdAt: .distantPast, isKept: isKept)
    }

    public func sessionUndo(of machineID: String) async throws(MacFailure) -> SessionUndo {
        try check()
        return SessionUndo(snapshotID: "s1", agent: "Claude Code", returnsTo: .distantPast)
    }

    // Two steps a page.
    public func activity(
        of machineID: String, by actor: ActivityStep.Actor?, after cursor: String?
    ) async throws(MacFailure) -> ActivityPage {
        try check()
        let steps = state.withLock { $0.activity }.filter { actor == nil || $0.actor == actor }
        let start = cursor.flatMap { cursor in steps.firstIndex { $0.id == cursor } }.map { $0 + 1 } ?? 0
        let page = Array(steps.dropFirst(start).prefix(2))
        return ActivityPage(page, next: page.last?.id == steps.last?.id ? nil : page.last?.id)
    }

    public func settings(of machineID: String) async throws(MacFailure) -> MachineSettings {
        try check()
        return state.withLock { $0.settings }
    }

    public func change(
        _ change: SettingsChange, of machineID: String, tag: String
    ) async throws(MacFailure) -> MachineSettings {
        try check()
        let answer = state.withLock { state -> Result<MachineSettings, MacFailure> in
            if !state.settingsFailures.isEmpty { return .failure(state.settingsFailures.removeFirst()) }
            guard state.settings.tag == tag else {
                return .failure(.refused(MacProblem(code: MacProblem.changedSinceShown, title: "Changed.")))
            }
            state.changes.append(change)
            state.settings = state.settings.with(change)
            state.settings.tag += "+"
            return .success(state.settings)
        }
        return try answer.get()
    }

    public func change(
        _ change: NetworkChange, of machineID: String, tag: String, key: OrderKey
    ) async throws(MacFailure) -> MachineSettings {
        try check()
        let answer = state.withLock { state -> Result<MachineSettings, MacFailure> in
            if !state.settingsFailures.isEmpty { return .failure(state.settingsFailures.removeFirst()) }
            guard state.settings.tag == tag else {
                return .failure(.refused(MacProblem(code: MacProblem.changedSinceShown, title: "Changed.")))
            }
            state.networkChanges.append(change)
            state.settings.tag += "+"
            return .success(state.settings)
        }
        return try answer.get()
    }

    public func carryOut(_ order: MacOrder, key: OrderKey) async throws(MacFailure) -> OrderAnswer {
        let answer = state.withLock { state -> Result<OrderAnswer, MacFailure> in
            state.orders.append(SentOrder(order: order, key: key, reason: Confirming.reason))
            return state.answers.isEmpty ? .success(.done) : state.answers.removeFirst()
        }
        return try answer.get()
    }

    public func set(questions: [AgentQuestion]) { state.withLock { $0.questions = questions } }
    // For the next answers to questions, one after the other.
    public func refuseAnswers(_ failures: MacFailure...) { state.withLock { $0.answerFailures += failures } }
    // The next answer arrives, and what comes of it stays open until `letAnswersGo`.
    public func holdNextAnswer() {
        let (hold, end) = AsyncStream.makeStream(of: Void.self)
        state.withLock { ($0.answerHold, $0.answerEnd) = (hold, end) }
    }
    public func letAnswersGo() { state.withLock { $0.answerEnd }?.finish() }
    public func refuseNotifications(_ problem: MacProblem?) { state.withLock { $0.notificationsProblem = problem } }
    public var questionAnswers: [SentAnswer] { state.withLock { $0.questionAnswers } }
    public var notifications: [(isOn: Bool, account: String?)] { state.withLock { $0.notifications } }

    public func questions() async throws(MacFailure) -> [AgentQuestion] {
        try check()
        return state.withLock { $0.questions }
    }

    public func send(_ answer: SentAnswer) async throws(MacFailure) -> AgentQuestion {
        try check()
        let hold = state.withLock { state in
            state.questionAnswers.append(answer)
            defer { state.answerHold = nil }
            return state.answerHold
        }
        if let hold { for await _ in hold {} }
        let result = state.withLock { state -> Result<AgentQuestion, MacFailure> in
            if !state.answerFailures.isEmpty { return .failure(state.answerFailures.removeFirst()) }
            guard let index = state.questions.firstIndex(where: { $0.id == answer.question.questionID }) else {
                return .failure(.refused(MacProblem(code: MacProblem.noSuchQuestion, title: "Gone.")))
            }
            if state.questions[index].closing == nil {
                state.questions[index] = state.questions[index]
                    .closed(answer.answer.isAllowed ? .allowed : .denied, by: .thisDevice)
            }
            return .success(state.questions[index])
        }
        return try result.get()
    }

    public func setNotifications(_ isOn: Bool, account: String?) async throws(MacFailure) -> MacNotifications {
        try check()
        return state.withLock { state in
            state.notifications.append((isOn, account))
            return MacNotifications(
                isOn: isOn && state.notificationsProblem == nil, problem: state.notificationsProblem)
        }
    }

    public func set(recordings: [Recording], isRecording: Bool) {
        state.withLock { ($0.recordings, $0.isRecording) = (recordings, isRecording) }
    }
    public func set(steps: [RecordingStep], media: [String: Data] = [:]) {
        state.withLock { ($0.recordingSteps, $0.media) = (steps, media) }
    }
    public func set(watches: [PairedWatch]) { state.withLock { $0.watches = watches } }
    public var watchList: [PairedWatch] { state.withLock { $0.watches } }

    // Two a page, as the activity.
    private func page<Item: Identifiable>(_ items: [Item], after cursor: String?) -> ([Item], next: String?)
    where Item.ID == String {
        let start = cursor.flatMap { cursor in items.firstIndex { $0.id == cursor } }.map { $0 + 1 } ?? 0
        let page = Array(items.dropFirst(start).prefix(2))
        return (page, page.last?.id == items.last?.id ? nil : page.last?.id)
    }

    public func recordings(of machineID: String, after cursor: String?) async throws(MacFailure) -> RecordingPage {
        try check()
        let (recordings, isRecording) = state.withLock { ($0.recordings, $0.isRecording) }
        let (items, next) = page(recordings, after: cursor)
        return RecordingPage(items, next: next, isRecording: isRecording)
    }

    public func steps(
        of recording: RecordingReference, after cursor: String?
    ) async throws(MacFailure) -> RecordingStepPage {
        try check()
        let (items, next) = page(state.withLock { $0.recordingSteps }, after: cursor)
        return RecordingStepPage(items, next: next)
    }

    private func media(_ id: String) throws(MacFailure) -> Data {
        try check()
        guard let data = state.withLock({ $0.media[id] }) else {
            throw .refused(MacProblem(code: MacProblem.noSuchMedia, title: "No such file."))
        }
        return data
    }

    public func picture(_ id: String, of recording: RecordingReference) async throws(MacFailure) -> MachinePicture {
        MachinePicture(png: try media(id), tag: nil)
    }

    public func video(
        _ id: String, of recording: RecordingReference, bytes: Range<Int64>, tag: String?
    ) async throws(MacFailure) -> MediaPart {
        let data = try media(id)
        return MediaPart(
            data: Data(data.dropFirst(Int(bytes.lowerBound)).prefix(bytes.count)), totalBytes: Int64(data.count),
            tag: "1")
    }

    public func watches() async throws(MacFailure) -> [PairedWatch] {
        try check()
        return state.withLock { $0.watches }
    }

    public func addWatch(_ watch: WatchIntroduction, key: OrderKey) async throws(MacFailure) {
        try check()
        state.withLock { $0.watches.append(PairedWatch(id: watch.id, name: watch.name)) }
    }

    public func removeWatch(_ id: String) async throws(MacFailure) {
        try check()
        state.withLock { $0.watches.removeAll { $0.id == id } }
    }

    public func removeThisDevice() async throws(MacFailure) {
        try check()
        state.withLock { $0.isRemoved = true }
    }

    public func close() {
        state.withLock { $0.isClosed = true }
        for screen in screens { screen.end(nil) }
        event.finish()
    }
}

public final class FakePaths: NetworkPaths {
    private let stream: AsyncStream<NetworkPath>
    private let path: AsyncStream<NetworkPath>.Continuation

    public init() { (stream, path) = AsyncStream.makeStream(of: NetworkPath.self) }

    public func change(to interfaces: [String]) {
        path.yield(NetworkPath(isSatisfied: !interfaces.isEmpty, interfaces: interfaces))
    }

    public func changes() -> AsyncStream<NetworkPath> { stream }
}

// The Mac's side of a pairing, as the test plays it.
public final class FakePairing: PairingService, PairingConversation {
    private struct State {
        var failure: PairingFailure?
        var isCancelled = false
        var madeKeys: [Bool] = []
    }

    public let digits = "642338"
    private let state = Mutex(State())
    private let answers: AsyncStream<Result<PairedMac, PairingFailure>>
    private let answer: AsyncStream<Result<PairedMac, PairingFailure>>.Continuation

    public init(failure: PairingFailure? = nil) {
        state.withLock { $0.failure = failure }
        (answers, answer) = AsyncStream.makeStream()
    }

    public func allow(_ mac: PairedMac = .sample()) { answer.yield(.success(mac)) }
    public func refuse(_ failure: PairingFailure = .refused) { answer.yield(.failure(failure)) }
    public func fail(_ failure: PairingFailure?) { state.withLock { $0.failure = failure } }

    public var isCancelled: Bool { state.withLock { $0.isCancelled } }
    // For each time it was asked, whether keys could be made.
    public var madeKeys: [Bool] { state.withLock { $0.madeKeys } }

    public func code(in text: String) throws(PairingFailure) -> ScannedCode {
        guard text == "code" else { throw .notAPairingCode }
        return ScannedCode(
            name: "Mac Studio", pin: KeyPin(sha256: Data()), secret: Data(), addresses: [MacAddress(host: "a")])
    }

    public func ask(
        _ target: PairingTarget, as device: DeviceDescription, isFirst: Bool
    ) async throws(PairingFailure) -> any PairingConversation {
        let failure = state.withLock { state in
            state.madeKeys.append(isFirst)
            return state.failure
        }
        if let failure { throw failure }
        return self
    }

    public func allowed() async throws(PairingFailure) -> PairedMac {
        var iterator = answers.makeAsyncIterator()
        guard let answer = await iterator.next() else { throw .expired }
        return try answer.get()
    }

    public func cancel() async { state.withLock { $0.isCancelled = true } }
    public func close() {}
}
