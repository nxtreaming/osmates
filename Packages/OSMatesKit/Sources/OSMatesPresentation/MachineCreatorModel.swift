import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The creator sheet's model: a system to choose, then a form checked by the domain's rule as it is filled in, with
// the space the machine needs, until Create hands the installation file over and starts the job (ADR-0047).
@MainActor
@Observable
public final class MachineCreatorModel {
    public enum Step: Hashable, Sendable {
        case chooseSystem, configure
    }

    // A row of the first step. macOS is there twice: from Apple, and from an IPSW file.
    public struct Choice: Identifiable, Hashable, Sendable {
        public var template: MachineTemplate
        public var takesFile: Bool

        public var id: String { takesFile && !template.needsInstallationFile ? "\(template.id)-file" : template.id }
    }

    public struct Timing: Sendable {
        // How long the form rests before the space it needs is asked again.
        public var estimateDelay: Duration

        public init(estimateDelay: Duration = .milliseconds(300)) {
            self.estimateDelay = estimateDelay
        }
    }

    public let choices: [Choice]
    public private(set) var step = Step.chooseSystem
    public private(set) var choice: Choice?
    // The newest macOS from Apple, or why Apple did not answer.
    public private(set) var latestRestoreImage: RestoreImage?
    public private(set) var latestRestoreImageProblem: (any Error)?
    // What each cloud image downloads: zero once it is in the cache.
    public private(set) var downloadSizes: [String: UInt64] = [:]

    public var name = "" { didSet { refresh() } }
    public var cpuCount = 4 { didSet { refresh() } }
    public var memorySize: UInt64 = 4 << 30 { didSet { refresh() } }
    public var diskSize: UInt64 = 32 << 30 { didSet { refresh() } }
    public var display: DisplaySpec? { didSet { refresh() } }
    public var user = "" { didSet { refresh() } }
    public var password = "" { didSet { refresh() } }
    public var passwordConfirmation = "" { didSet { refresh() } }
    public var enablesRemoteLogin = false
    // The public keys a Linux account takes, and those in ~/.ssh to choose from.
    public var authorizedKeys: [String] = []
    public private(set) var availableKeys: [String] = []

    public private(set) var installationFile: HandedFile?
    public private(set) var fileInfo: InstallationFileInfo?
    public private(set) var isInspecting = false
    public private(set) var estimate: StorageEstimate?
    // Why osmatesd could not measure the space, until a change or `measureAgain()` asks again.
    public private(set) var estimateFailure: (any Error)?
    public private(set) var problems: [MachineRequestProblem] = []
    public private(set) var isCreating = false
    public var failure: (any Error)?

    private let service: any VirtualMachineService
    private let jobs: any JobService
    private let host: HostCapacity
    private let takenNames: Set<String>
    private let defaultUser: String
    private let timing: Timing
    private var estimating: Task<Void, Never>?
    // Counts the files chosen, so that an older file's inspection that ends late changes nothing.
    private var inspections = 0

    public init(
        service: any VirtualMachineService, jobs: any JobService, templates: [MachineTemplate], host: HostCapacity,
        takenNames: Set<String>, defaultUser: String, availableKeys: [String] = [], timing: Timing = Timing()
    ) {
        self.service = service
        self.jobs = jobs
        self.host = host
        self.takenNames = takenNames
        self.defaultUser = defaultUser
        self.availableKeys = availableKeys
        self.timing = timing
        choices = templates.flatMap { template -> [Choice] in
            switch template.source {
            case .cloudImage, .installationMedia:
                [Choice(template: template, takesFile: template.needsInstallationFile)]
            case .restoreImage:
                [Choice(template: template, takesFile: false), Choice(template: template, takesFile: true)]
            }
        }
    }

    // What the first step shows beside each system.
    public func load() async {
        do {
            latestRestoreImage = try await service.latestRestoreImage()
        } catch {
            latestRestoreImageProblem = error
        }
        for choice in choices where choice.template.source == .cloudImage {
            let template = choice.template
            downloadSizes[template.id] =
                try? await service.storageEstimate(
                    template: template.id, diskSize: template.defaults.diskSize, file: nil
                ).download
        }
    }

    public var template: MachineTemplate? { choice?.template }

    public func choose(_ choice: Choice) {
        self.choice = choice
        let template = choice.template
        installationFile = nil
        fileInfo = nil
        estimate = nil
        estimateFailure = nil
        password = ""
        passwordConfirmation = ""
        cpuCount = template.defaults.cpuCount
        memorySize = template.defaults.memorySize
        diskSize = template.defaults.diskSize
        display = template.display
        user = defaultUser
        enablesRemoteLogin = false
        authorizedKeys = template.system == .linux ? availableKeys : []
        name = Self.suggestedName(for: template, avoiding: takenNames)
        step = .configure
        refresh()
    }

    public func back() {
        step = .chooseSystem
        estimating?.cancel()
    }

    public var presets: [DisplayPreset] {
        template.map(DisplayPreset.presets(for:)) ?? []
    }

    // The engine's limits and the template's minimums, what the steppers allow.
    public var cpuRange: ClosedRange<Int> {
        guard let template else { return 1...1 }
        let limits = host.limits(for: template.engine).cpuCounts
        let minimum = max(template.minimums.cpuCount, limits.lowerBound, restoreImage?.minimumCPUCount ?? 0)
        return min(minimum, limits.upperBound)...limits.upperBound
    }

    public var memoryRange: ClosedRange<UInt64> {
        guard let template else { return 1...1 }
        let limits = host.limits(for: template.engine).memorySizes
        let minimum = max(template.minimums.memorySize, limits.lowerBound, restoreImage?.minimumMemorySize ?? 0)
        return min(minimum, limits.upperBound)...limits.upperBound
    }

    public var minimumDiskSize: UInt64 {
        template?.minimums.diskSize ?? MachineConfiguration.minimumDiskSize
    }

    // Apple's newest for macOS from Apple. An IPSW is checked once its creation has copied it, so its form takes
    // macOS's template minimums.
    public var restoreImage: RestoreImage? {
        choice?.takesFile == false && template?.source == .restoreImage ? latestRestoreImage : nil
    }

    public var request: MachineRequest? {
        guard let template else { return nil }
        var request = MachineRequest(template: template, name: name)
        request.cpuCount = cpuCount
        request.memorySize = memorySize
        request.diskSize = diskSize
        request.display = display
        request.user = user.isEmpty ? nil : user
        request.authorizedKeys = template.system == .linux ? authorizedKeys : []
        request.password = template.takesPassword && !password.isEmpty ? password : nil
        request.enablesRemoteLogin = template.system == .macOS && enablesRemoteLogin
        request.installationFileName = installationFile?.name
        return request
    }

    public func problems(for field: MachineRequestProblem.Field) -> [MachineRequestProblem] {
        problems.filter { $0.field == field }
    }

    public var hasErrors: Bool {
        problems.contains { $0.severity == .error }
    }

    public var canCreate: Bool {
        step == .configure && !hasErrors && !isCreating && !isInspecting
            && (choice?.takesFile != true || installationFile != nil)
            && estimate?.isEnough == true
    }

    private func refresh() {
        guard let template, let request else {
            problems = []
            return
        }
        var found = request.problems(
            template: template, host: host, restoreImage: restoreImage, freeSpace: estimate?.available,
            takenNames: takenNames)
        // An IPSW's version is known once its creation has copied it, so its password stays optional here (ADR-0080).
        if choice?.takesFile == true, template.system == .macOS {
            found.removeAll { $0.reason == .passwordRequired }
        }
        if template.takesPassword, password != passwordConfirmation {
            found.append(MachineRequestProblem(.passwordConfirmation, .passwordsDiffer))
        }
        if choice?.takesFile == true, installationFile == nil,
            !found.contains(where: { $0.field == .installationFile })
        {
            found.append(MachineRequestProblem(.installationFile, .installationFileRequired))
        }
        problems = found
        scheduleEstimate()
    }

    // The file chosen in the open panel, which osmatesd checks through its descriptor. A file chosen while another is
    // checked replaces it.
    public func chooseFile(_ file: HandedFile) async {
        guard let template else { return }
        inspections += 1
        let inspection = inspections
        installationFile = file
        fileInfo = nil
        isInspecting = true
        do {
            let info = try await service.inspectInstallationFile(file, for: template.id)
            guard inspection == inspections else { return }
            fileInfo = info
        } catch {
            guard inspection == inspections else { return }
            installationFile = nil
            failure = error
        }
        isInspecting = false
        refresh()
    }

    private func scheduleEstimate() {
        estimating?.cancel()
        guard let template else { return }
        let (diskSize, file) = (diskSize, fileInfo)
        estimating = Task {
            try? await Task.sleep(for: timing.estimateDelay)
            guard !Task.isCancelled else { return }
            await updateEstimate(template: template.id, diskSize: diskSize, file: file)
        }
    }

    // Asks for the space again after it could not be measured.
    public func measureAgain() {
        estimateFailure = nil
        scheduleEstimate()
    }

    private func updateEstimate(template: String, diskSize: UInt64, file: InstallationFileInfo?) async {
        let estimate: StorageEstimate
        do {
            estimate = try await service.storageEstimate(template: template, diskSize: diskSize, file: file)
        } catch {
            guard !Task.isCancelled else { return }
            self.estimate = nil
            estimateFailure = error
            return
        }
        guard !Task.isCancelled else { return }
        estimateFailure = nil
        let changedSpace = self.estimate?.available != estimate.available
        self.estimate = estimate
        if changedSpace {
            refresh()
        }
    }

    // Starts the creation's job and forgets the password, which only osmatesd keeps, in the Keychain.
    public func create() async -> JobStatus? {
        guard canCreate, let request else { return nil }
        isCreating = true
        defer { isCreating = false }
        do {
            let job = try await jobs.startJob(.createMachine(request), media: installationFile)
            password = ""
            passwordConfirmation = ""
            return job
        } catch {
            failure = error
            return nil
        }
    }

    // The template's short name, numbered past the names in use.
    static func suggestedName(for template: MachineTemplate, avoiding taken: Set<String>) -> String {
        let base =
            switch template.system {
            case .macOS: "macos"
            case .windows: "windows"
            case .linux: String(template.id.prefix { $0 != "-" })
            }
        guard taken.contains(base) else { return base }
        return (2...).lazy.map { "\(base)-\($0)" }.first { !taken.contains($0) } ?? base
    }
}
