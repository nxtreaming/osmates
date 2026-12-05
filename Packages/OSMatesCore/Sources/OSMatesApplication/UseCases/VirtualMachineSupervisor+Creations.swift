import Foundation
import OSMatesDomain

// Creations (ADR-0047).
extension VirtualMachineSupervisor {
    public func templates() async throws -> [MachineTemplate] {
        library.templates
    }

    public func latestRestoreImage() async throws -> RestoreImage {
        try await library.latestRestoreImage()
    }

    public func inspectInstallationFile(_ file: HandedFile, for template: String) async throws
        -> InstallationFileInfo
    {
        try await library.inspect(file, for: template)
    }

    public func inspectDiskImage(_ file: HandedFile) async throws -> DiskImageInfo {
        try await library.inspectDiskImage(file)
    }

    public func offeredChecksum(for url: URL) async throws -> URL? {
        try await library.offeredChecksum(for: url)
    }

    public func surveyImport(_ source: HandedSource) async throws -> ImportSurvey {
        defer { source.closeAll() }
        return try await library.surveyImport(try checked(source))
    }

    public func writePreparationDisc(into file: FileHandle) async throws {
        defer { try? file.close() }
        try await library.writePreparationDisc(into: file)
    }

    private func checked(_ source: HandedSource) throws -> HandedSource {
        do {
            return try source.checked()
        } catch {
            throw ServiceError.importRefused(error)
        }
    }

    // On the volume a creation would go on, by its UUID or name; nil is the startup volume (ADR-0159).
    public func storageEstimate(
        template: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL?, image: DiskImageInfo?,
        volume: String?
    ) async throws -> StorageEstimate {
        try await library.estimate(
            template: template, diskSize: diskSize, file: file, imageURL: imageURL, image: image, volume: volume)
    }

    // Creations with their state, which `library()` lists, as clients see them.
    public func creations() async throws -> [CreationStatus] {
        try await library.creations().map(status(of:)).map { status in
            var status = status
            status.creation = status.creation.forClients
            return status
        }
    }

    func status(of creation: MachineCreation) -> CreationStatus {
        var status = recordedStatus(of: creation)
        if case .inProgress = status.state {
            status.pauseReason = installationPause(of: creation.id)
        }
        return status
    }

    // An installation whose machine waits for room on the host's volume says so, and goes on with it (ADR-0046).
    private func installationPause(of id: VirtualMachineID) -> String? {
        guard let status = records[id]?.status, status.state == .paused else { return nil }
        return status.detail
    }

    private func recordedStatus(of creation: MachineCreation) -> CreationStatus {
        if let active = activeCreations[creation.id] {
            return CreationStatus(creation: active.record, state: .inProgress(step: active.step, job: active.job))
        }
        if deleting.contains(creation.id) {
            return CreationStatus(creation: creation, state: .inProgress(step: .stopping, job: nil))
        }
        if let job = claimedResumes[creation.id] {
            return CreationStatus(creation: creation, state: .inProgress(step: .preparing, job: job))
        }
        if let failure = creation.failure {
            return CreationStatus(creation: creation, state: .interrupted(.failed(failure)))
        }
        if pendingInstalls.contains(creation.id) {
            return CreationStatus(creation: creation, state: .inProgress(step: workerStep(of: creation), job: nil))
        }
        let interruption: CreationInterruption
        if let known = interruptions[creation.id] {
            interruption = known
        } else if creation.needsInstallationFile {
            interruption = .installationFileNeeded(creation.installationFile?.name ?? creation.name)
        } else {
            switch creation.phase {
            case .install: interruption = .installerStopped
            case .setUp, .xcode: interruption = .setUpStopped
            case .download, .copy:
                interruption = .failed(Explanation(problem: "osmatesd stopped while it worked on it."))
            }
        }
        return CreationStatus(creation: creation, state: .interrupted(interruption))
    }

    private func workerStep(of creation: MachineCreation) -> CreationStep {
        if creation.phase == .setUp { return .startingMacOS }
        if creation.phase == .xcode { return .copyingXcode }
        if installsMacOS(creation) { return .installingMacOS(fraction: 0) }
        if sealsTemplate(creation) { return .settingUpTemplate }
        guard let template = try? library.template(named: creation.request.image),
            template.isDesktop || template.installer != nil
        else {
            return .installingWindows
        }
        return Self.firstDesktopStep(of: template)
    }

    private func installsMacOS(_ creation: MachineCreation) -> Bool {
        (try? library.template(named: creation.request.image))?.source == .restoreImage
    }

    private func setsUpXcode(_ creation: MachineCreation) -> Bool {
        (try? library.template(named: creation.request.image))?.setsUpXcode == true
    }

    private func installsDesktop(_ creation: MachineCreation) -> Bool {
        (try? library.template(named: creation.request.image))?.isDesktop == true
    }

    // An installer whose installed system ends its first boot through its agent (ADR-0173).
    private func installerFinishingThroughItsAgent(_ id: VirtualMachineID) -> LinuxInstaller? {
        guard let creation = activeCreations[id]?.record,
            let installer = (try? library.template(named: creation.request.image))?.installer,
            installer.finishesThroughItsAgent
        else { return nil }
        return installer
    }

    // An installer tells nothing until the desktop's set-up starts, so the step names it without a fraction (ADR-0156).
    private static func firstDesktopStep(of template: MachineTemplate) -> CreationStep {
        template.installer.map { .installingLinux(installer: $0) } ?? .installingDesktop(fraction: nil)
    }

    // The library's machines with the names ssh reaches them by, machines from spec files, and creations, with a
    // worker that installs a system shown as its creation.
    // A machine whose space cannot be read is listed without it (ADR-0124 point 4).
    public func library(includingSpace: Bool) async throws -> LibraryListing {
        await pruneForeign()
        let creations = try await creations()
        let creating = Set(creations.map(\.id))
        let configurations = try await libraryMachines()
        let offline = await library.offlineMachines()
        let known = Set(configurations.map(\.id) + offline.map(\.configuration.id))
        let ssh = await library.sshNames(of: configurations)
        var machines: [ListedMachine] = []
        for configuration in configurations {
            let volume = await library.volume(of: configuration)
            machines.append(
                ListedMachine(
                    status: await status(of: configuration), configuration: configuration,
                    compaction: compacting[configuration.id], ssh: ssh[configuration.id],
                    space: includingSpace ? await library.space(of: configuration) : nil,
                    volume: volume?.isStartup == false ? volume?.name : nil,
                    volumeID: volume?.isStartup == false ? volume?.id : nil,
                    bundle: library.bundle(of: configuration).url.path, move: moving[configuration.id]))
        }
        for machine in offline where !creating.contains(machine.configuration.id) {
            machines.append(
                ListedMachine(
                    status: offlineStatus(of: machine), configuration: machine.configuration, volume: machine.volume,
                    volumeID: machine.volumeID))
        }
        machines += records.values.filter { !known.contains($0.status.id) && !creating.contains($0.status.id) }
            .map { ListedMachine(status: $0.status) }
        machines.sort { $0.status.name.localizedStandardCompare($1.status.name) == .orderedAscending }
        expireLeases()
        for index in machines.indices {
            machines[index].status.control = leases.lease(of: machines[index].status.id).map(ControlSummary.init)
        }
        return LibraryListing(
            machines: machines, creations: creations,
            networks: KnownNetwork.list(
                library: configurations, running: await networks.networks(),
                records: (try? loadNetworkRecords()) ?? NetworkRecords()),
            volumes: await library.volumes())
    }

    // Runs a new creation to its machine; only jobs call it, JobQueue's and a run's or a clone's that makes the template
    // for agents, so that a creation is always a job. `progress` hears each of its steps.
    public func createMachine(
        _ request: MachineRequest, media: HandedSource? = nil, job: JobID? = nil, progress: CreationProgress? = nil
    ) async throws -> MachineConfiguration {
        // Every creation ends in a process or a file of the bundle (ADR-0093 point 5).
        try await gate.allowLaunch()
        if imageCacheMove != nil {
            media?.closeAll()
            throw ServiceError.imageCacheRefused(.moving)
        }
        // Making a template needs the edition; agent-linux is OSMates' own, which every edition makes (ADR-0179).
        let setsUpXcode = (try? library.template(named: request.image))?.setsUpXcode == true
        if setsUpXcode {
            do {
                try await editions.require(.templates, .add)
            } catch {
                media?.closeAll()
                throw error
            }
        }
        // A new machine records network access within the organization's from its first start (ADR-0195).
        var request = request
        do {
            let managed = try await policy.managedPolicy()
            if let key = managed.refusal(of: request, sharesXcode: setsUpXcode) {
                throw ServiceError.managed(key, managed)
            }
            // A creation or an import is never one of the organization's images (ADR-0197).
            if let key = managed.refusal(ofMachineFrom: nil) {
                throw ServiceError.managed(key, managed)
            }
            request.egress = managed.egress(forNew: request.egress)
        } catch {
            media?.closeAll()
            throw error
        }
        let starting = UUID()
        creationsStarting[starting] = request.name
        let creation: MachineCreation
        do {
            creation = try await namingCreations { try await library.beginCreation(request, source: media) }
        } catch {
            creationsStarting[starting] = nil
            media?.closeAll()
            throw error
        }
        // Its task is a creation the image cache's move sees from here on.
        creationsStarting[starting] = nil
        return try await run(creation, media: media, job: job, progress: progress)
    }

    func isWorkedOn(_ id: VirtualMachineID) -> Bool {
        activeCreations[id] != nil || pendingInstalls.contains(id) || claimedResumes[id] != nil
            || endingInstalls.contains(id)
    }

    // The library knows a name is a creation's; whether that creation runs or waits for Resume or Delete is known here.
    func namingCreations<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        do {
            return try await operation()
        } catch ServiceError.creationExists(let name, _) {
            let creation = try? await library.creation(named: name)
            throw ServiceError.creationExists(name, interrupted: !(creation.map { isWorkedOn($0.id) } ?? false))
        }
    }

    // Runs a recorded creation again: a download goes on from its partial file, an installation starts over, and a
    // copy that was cut takes the file again. A file that was refused stays refused until another comes (ADR-0104).
    public func resumeCreation(
        named name: String, media: HandedSource? = nil, job: JobID? = nil, progress: CreationProgress? = nil
    ) async throws -> MachineConfiguration {
        guard let creation = try await library.creation(named: name) else { throw ServiceError.noSuchMachine(name) }
        if deleting.contains(creation.id) {
            throw ServiceError.machineBeingDeleted(creation.name)
        }
        try await gate.allowLaunch()
        guard !isWorkedOn(creation.id) else {
            throw ServiceError.creationExists(creation.name, interrupted: false)
        }
        if imageCacheMove != nil {
            throw ServiceError.imageCacheRefused(.moving)
        }
        let managed = try await policy.managedPolicy()
        if let key = managed.refusal(ofMachineFrom: nil) {
            throw ServiceError.managed(key, managed)
        }
        // Claimed before the first wait, so that a second resume finds it taken.
        claimedResumes[creation.id] = job
        var resumed = creation
        do {
            if media == nil, let refusal = creation.fileRefusal {
                throw ServiceFailure(explanation: refusal)
            }
            if creation.needsInstallationFile, media == nil {
                throw ServiceError.installationFileNeeded(
                    file: creation.installationFile?.name ?? creation.name, creation: creation.name,
                    kind: library.installationFileKind(of: creation))
            }
            try await library.checkSpace(for: creation)
            resumed.failure = nil
            try await library.update(resumed)
        } catch {
            claimedResumes[creation.id] = nil
            throw error
        }
        interruptions[creation.id] = nil
        return try await run(resumed, media: media, job: job, resuming: true, progress: progress)
    }

    // The creation's work runs in a task of its own, which a cancelled job and a deleted creation both cancel. Every
    // step its reporter sends is applied in order, none dropped.
    private func run(
        _ creation: MachineCreation, media: HandedSource?, job: JobID?, resuming: Bool = false,
        progress: CreationProgress? = nil
    ) async throws -> MachineConfiguration {
        let (steps, reporter) = AsyncStream.makeStream(of: CreationStep.self, bufferingPolicy: .unbounded)
        let task = Task {
            try await self.perform(creation, media: media, resuming: resuming) { reporter.yield($0) }
        }
        activeCreations[creation.id] = ActiveCreation(
            record: creation, step: .preparing, job: job, task: task, progress: progress)
        publishProgress(of: creation.id)
        claimedResumes[creation.id] = nil
        reporters[creation.id] = reporter
        append(.creationStarted, for: creation.id, name: creation.name)
        let following = Task {
            for await step in steps {
                self.setStep(step, of: creation.id)
            }
        }
        stepFollowers[creation.id] = following
        defer {
            reporter.finish()
            following.cancel()
            reporters[creation.id] = nil
            stepFollowers[creation.id] = nil
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // Hears each step and each pause of the creation a job runs, on the supervisor, in order.
    public typealias CreationProgress = @Sendable (JobProgress) -> Void

    // A step its reporter sent before the creation began to stop comes too late.
    func setStep(_ step: CreationStep, of id: VirtualMachineID) {
        guard activeCreations[id]?.step != .stopping else { return }
        activeCreations[id]?.step = step
        publishProgress(of: id)
    }

    func publishProgress(of id: VirtualMachineID) {
        guard let active = activeCreations[id], let progress = active.progress else { return }
        let current = JobProgress(active.step, pauseReason: installationPause(of: id))
        guard current != active.published else { return }
        activeCreations[id]?.published = current
        progress(current)
    }

    // The steps the creation reported before it ended, applied before it leaves the list, so that its job's last
    // progress is its last step.
    private func settleSteps(of id: VirtualMachineID) async {
        reporters.removeValue(forKey: id)?.finish()
        await stepFollowers.removeValue(forKey: id)?.value
    }

    private func setRecord(_ record: MachineCreation) {
        activeCreations[record.id]?.record = record
    }

    private func perform(
        _ creation: MachineCreation, media: HandedSource?, resuming: Bool, progress: @escaping ImageProgress
    ) async throws -> MachineConfiguration {
        let id = creation.id
        do {
            let machine = try await make(creation, media: media, resuming: resuming, progress: progress)
            await settleSteps(of: id)
            activeCreations[id] = nil
            append(.created, for: id, name: machine.name, configuration: machine)
            if let start = creation.request.start {
                await startWhenReady(machine, start)
            }
            return machine
        } catch {
            try await end(creation, after: error)
        }
    }

    // The creation's own start, before its job ends: from osmatesd, so the machine starts with no client open. It
    // waits in line for a place, as the creation's set-up boot does. One someone started first is left as it is, and a
    // refusal is the event that tells the person and the creation's client (ADR-0233).
    private func startWhenReady(_ machine: MachineConfiguration, _ start: CreationStart) async {
        do {
            _ = try await startMachine(
                named: machine.id.description, options: StartOptions(opensWindow: start.opensWindow, queue: true))
        } catch ServiceError.alreadyRunning, ServiceError.machineBeingDeleted, ServiceError.noSuchMachine {
        } catch is CancellationError {
        } catch {
            append(.notStartedWhenReady(Explanation(error)), for: machine.id, name: machine.name)
        }
    }

    // The worker goes first, so that neither a discard nor Resume meets it (ADR-0063). One the update stops records no
    // failure, so the next osmatesd goes on with it (ADR-0093 point 7).
    private func end(_ creation: MachineCreation, after error: any Error) async throws -> Never {
        let id = creation.id
        if records[id] != nil {
            setStep(.stopping, of: id)
        }
        await endInstallWorker(of: id, name: creation.name)
        records[id] = nil
        if pausedForUpdate.remove(id) != nil || error.isUpdatePending {
            let reason = (error as? ServiceError).map(\.description) ?? Self.pausedForUpdateReason
            let failure = ServiceError.updatePending(reason)
            activeCreations[id] = nil
            interrupt(creation, .failed(Explanation(code: failure.caseName, problem: reason, kind: .temporary)))
            throw failure
        }
        let isCancelled = error is CancellationError || Task.isCancelled
        if isCancelled {
            await library.discardCreation(id, removingPartial: deletedCreations.remove(id) != nil)
            thumbnails[id] = nil
            activeCreations[id] = nil
            append(.deleted, for: id, name: creation.name)
            throw CancellationError()
        }
        // A resume could only be refused again, so the creation goes and its name is free; the image stays cached
        // (ADR-0167).
        if case .secureBootNeedsSignedLoader? = error as? ServiceError {
            await library.discardCreation(id, removingPartial: false)
            thumbnails[id] = nil
            activeCreations[id] = nil
            append(.deleted, for: id, name: creation.name)
            throw error
        }
        await fail(creation, error)
        activeCreations[id] = nil
        throw error
    }

    // The record keeps the failure, so that the creation stays interrupted after osmatesd restarts. A handed file that
    // cannot install its system goes, and the creation waits for another (ADR-0104).
    private func fail(_ creation: MachineCreation, _ error: any Error) async {
        let explanation = Explanation(error)
        var failed = (try? await library.creations().first { $0.id == creation.id }) ?? creation
        let refusesTheFile =
            switch error as? ServiceError {
            case .installationMediaRefused?, .restoreImageRefused?: failed.installationFile != nil
            default: false
            }
        if refusesTheFile {
            await library.refuseInstallationFile(failed, explanation: explanation)
        } else {
            failed.failure = explanation
            try? await library.update(failed)
        }
        interrupt(creation, .failed(explanation))
    }

    private func make(
        _ creation: MachineCreation, media source: HandedSource?, resuming: Bool, progress: @escaping ImageProgress
    ) async throws -> MachineConfiguration {
        var creation = creation
        let template = try library.template(named: creation.request.image)
        // Another app's machine is read from the handed files until its disk is written (ADR-0117).
        if template.source == .otherApp {
            defer { source?.closeAll() }
            return try await library.finishImport(creation, source: source, progress: progress)
        }
        if let source, source.file == nil {
            source.closeAll()
            throw ServiceError.invalidSpecification("\(template.title) is made from one file.")
        }
        let media = source?.file
        if resuming, creation.phase == .install {
            await endInstallWorker(of: creation.id, name: creation.name)
            try await library.restage(creation)
        }
        // A disk image is read from the handed file until it is in the image cache (ADR-0090).
        if template.source == .diskImage {
            defer { try? media?.handle.close() }
            return try await library.finishLinuxCreation(creation, media: media, progress: progress)
        }
        if let media {
            // The descriptor goes once the file is staged, so that the volume it is on can be ejected. Linux from an
            // ISO copies its ISO only when the creation recorded it as a file to copy (ADR-0204).
            defer { try? media.handle.close() }
            if template.source != .cloudImage, !creation.mediaStaged,
                !template.needsDisc || creation.installationFile != nil
            {
                creation = try await library.receiveInstallationFile(media, for: creation, progress: progress)
                setRecord(creation)
            }
        }
        switch template.system {
        case .linux:
            // The person installs it in its window; the creation boots nothing (ADR-0204).
            if template.needsDisc {
                progress(.finishing)
                return try await library.finishLinuxISOCreation(creation)
            }
            if template.becomesTemplate {
                // A worker without a window boots the staged machine once: cloud-init sets it up, the seal empties what
                // each machine made from it takes of its own, and the guest turns itself off (ADR-0162).
                let (staged, _, setUp) = try await library.stageLinuxSetUp(creation, progress: progress)
                setRecord(staged)
                try await sealTemplate(with: setUp, progress: progress)
                return try await library.commitStagedTemplate(staged.id)
            }
            guard template.isDesktop || template.installer != nil else {
                return try await library.finishLinuxCreation(creation, progress: progress)
            }
            // A worker without a window boots the staged machine once; the set-up installs the desktop and turns the
            // machine off, or an installer installs the system, whose first boot ends through its agent (ADR-0136,
            // ADR-0156, ADR-0173).
            let (staged, machine, install) =
                template.installer == nil
                ? try await library.stageLinuxSetUp(creation, progress: progress)
                : try await library.stageLinuxInstall(creation, progress: progress)
            setRecord(staged)
            if let installer = template.installer, installer.finishesThroughItsAgent {
                try await installThroughAgent(with: install, installer: installer, progress: progress)
            } else {
                try await installDesktop(
                    with: install, showing: Self.firstDesktopStep(of: template), within: desktopLimit(of: template),
                    progress: progress)
            }
            try await library.commitStaged(machine)
            return machine
        case .macOS:
            if resuming, creation.phase == .xcode {
                // macOS is installed and set up: only the Xcode boot runs again (ADR-0179).
                await endInstallWorker(of: creation.id, name: creation.name)
                return try await finishXcodeTemplate(creation, progress: progress)
            }
            if resuming, creation.phase == .setUp {
                // macOS is installed: only the set-up boot runs again (ADR-0080).
                await endInstallWorker(of: creation.id, name: creation.name)
                let machine = try await library.stagedMachine(of: creation)
                guard let setUp = try await library.setUpSpec(for: creation, machine: machine) else {
                    throw ServiceError.installationFailed("\(host: creation.name)'s restore image provides no account.")
                }
                try await self.setUp(creation, with: setUp, progress: progress)
                if template.setsUpXcode {
                    return try await finishXcodeTemplate(creation, progress: progress)
                }
                let set = (try? await library.stagedMachine(of: creation)) ?? machine
                try await library.commitStaged(set)
                return set
            }
            // A worker installs macOS into the staged bundle and stops; from macOS 27 on, on a Mac with macOS 27 or
            // later, the set-up boot follows (ADR-0221).
            let (staged, machine, install) = try await library.stageMacOS(creation, progress: progress)
            setRecord(staged)
            let setUp = try await library.setUpSpec(for: staged, machine: machine)
            try await self.install(
                "macOS", with: install, showing: .installingMacOS(fraction: 0),
                then: setUp == nil ? .finishing : .startingMacOS, progress: progress)
            var set = machine
            if let setUp {
                try await self.setUp(staged, with: setUp, progress: progress)
                if template.setsUpXcode {
                    return try await finishXcodeTemplate(staged, progress: progress)
                }
                // With what the guest did not set (ADR-0125).
                set = (try? await library.stagedMachine(of: staged)) ?? machine
            }
            try await library.commitStaged(set)
            return set
        case .windows:
            // Setup runs in the staged machine and shuts it down at the end, once every step of the first logon passed.
            let (staged, machine, install) = try await library.stageWindows(creation)
            setRecord(staged)
            defer { endFirstLogonReads(of: install.id) }
            try await self.install(
                "Windows", with: install, showing: .installingWindows, then: .finishing, progress: progress,
                afterStart: { try await self.waitForSetup(of: install, creation: staged) },
                failure: {
                    self.setupFailure(of: install, creation: staged) ?? self.firstLogonFailure(of: install.id)
                }, late: { self.firstLogonLate(of: install.id) })
            try await library.commitStaged(machine)
            return machine
        case .freeBSD:
            // The creation boots nothing: nuageinit sets the guest up at its first start (ADR-0207).
            return try await library.finishFreeBSDCreation(creation, progress: progress)
        }
    }

    // Goes on once the machine stopped by itself and the worker has exited, showing `next` meanwhile. `installed`
    // judges a stop the guest made by itself, or a guest still running `stopGrace` after it `finished`.
    private func install(
        _ system: String, with spec: VirtualMachineSpec, showing running: CreationStep, then next: CreationStep,
        opensWindow: Bool = true, within limit: Duration? = nil, progress: (CreationStep) -> Void,
        afterStart: () async throws -> Void = {}, failure: () -> ServiceError? = { nil },
        late: () -> String? = { nil }, finished: () -> Bool = { false }, stopGrace: Duration = .zero,
        installed: () throws -> Void = {}
    ) async throws {
        try await takePlace(for: spec, progress: progress)
        defer { releasePlace(of: spec.id) }
        try await runAgainOnceRefused(spec, progress: progress) {
            progress(running)
            // Each run empties the console log (ADR-0073).
            desktopReads[spec.id] = nil
            sealReads[spec.id] = nil
            _ = try await launch(
                spec, installation: MachineAssignment.Installation(), lock: library.workerLock(of: spec.id),
                opensWindow: opensWindow)
            try await afterStart()
            try await waitUntilInstalled(
                spec.id, system: system, within: limit, failure: failure, late: late, finished: finished,
                stopGrace: stopGrace, installed: installed)
        }
        try await endWorker(of: spec.id, name: spec.name, showing: next, progress: progress)
    }

    // The guest shows only a text console, and the creator's bar is the set-up's surface (ADR-0136).
    private func installDesktop(
        with spec: VirtualMachineSpec, showing first: CreationStep, within limit: Duration,
        progress: (CreationStep) -> Void
    ) async throws {
        defer { desktopReads[spec.id] = nil }
        try await install(
            "The desktop", with: spec, showing: first, then: .finishing, opensWindow: false, within: limit,
            progress: progress,
            failure: { self.desktopSetUpFailure(of: spec, progress: progress) },
            finished: { self.desktopSaidInstalled(spec.id) }, stopGrace: timing.desktopStopGrace,
            installed: { try self.desktopSetUpOutcome(of: spec, progress: progress) })
    }

    // The guest's own stop after its agent's `installed` ends the creation, not the installer's reboot (ADR-0173).
    private func installThroughAgent(
        with spec: VirtualMachineSpec, installer: LinuxInstaller, progress: (CreationStep) -> Void
    ) async throws {
        defer {
            desktopReads[spec.id] = nil
            endingFirstBoots.remove(spec.id)
        }
        try await install(
            installer.title, with: spec, showing: .installingLinux(installer: installer), then: .finishing,
            opensWindow: false, within: installerLimit(of: installer), progress: progress,
            failure: { self.installerFailure(of: spec, installer: installer) },
            installed: { try self.installerOutcome(of: spec, installer: installer) })
    }

    // The console at most once a second, as a desktop's set-up's: a failed line fails the creation with the guest's
    // words.
    private func installerFailure(of spec: VirtualMachineSpec, installer: LinuxInstaller) -> ServiceError? {
        guard desktopReadIsDue(spec.id) else { return nil }
        return desktopReport(of: spec).failure.map { Self.installerFailed(installer, $0) }
    }

    // The live system has no agent, so the first answer is the installed system's: it ends that boot once.
    func installedSystemAnswered(_ id: VirtualMachineID) {
        guard records[id]?.installation != nil, let spec = records[id]?.spec,
            let script = installerFinishingThroughItsAgent(id)?.finishScript, endingFirstBoots.insert(id).inserted
        else { return }
        // After the steps the creation's task sent, which its reporter keeps in order.
        if let reporter = reporters[id] {
            reporter.yield(.finishing)
        } else {
            setStep(.finishing, of: id)
        }
        Task { await self.endFirstBoot(of: spec, running: script) }
    }

    // Tried again while the guest runs, as when its agent restarted; the console says why the script failed.
    private func endFirstBoot(of spec: VirtualMachineSpec, running script: String) async {
        let command = GuestCommand(
            ["/bin/sh", "-c", script], timeout: min(timing.installerSetUpTimeout, GuestCommand.maximumTimeout))
        while records[spec.id]?.status.state == .running, endingFirstBoots.contains(spec.id) {
            if (try? await run(command, in: spec.id, machine: spec.name)) != nil { return }
            try? await Task.sleep(for: Self.firstBootEndRetry)
        }
    }

    static let firstBootEndRetry = Duration.seconds(5)

    // Read to its end after the guest's own stop, which counts only after `installed`.
    private func installerOutcome(of spec: VirtualMachineSpec, installer: LinuxInstaller) throws {
        let report = desktopReport(of: spec, ending: true)
        if let failure = report.failure { throw Self.installerFailed(installer, failure) }
        guard report.installed else {
            throw ServiceError.installationFailed(
                "\(host: installer.title) stopped before its installation finished; the console log says how far.")
        }
    }

    private static func installerFailed(_ installer: LinuxInstaller, _ words: String) -> ServiceError {
        .installationFailed(
            "\(host: installer.title)'s installation said \(guest: words); the console log has what it printed.")
    }

    private func desktopLimit(of template: MachineTemplate?) -> Duration {
        template?.installer.map(installerLimit) ?? timing.desktopSetUpTimeout
    }

    // An installer that takes its packages from the distribution's mirrors has a desktop's limit (ADR-0204).
    private func installerLimit(of installer: LinuxInstaller) -> Duration {
        installer.downloadsPackages ? timing.desktopSetUpTimeout : timing.installerSetUpTimeout
    }

    // The console at most once a second: a new progress line shows, and a failed line fails the creation with the
    // guest's words (ADR-0136).
    private func desktopSetUpFailure(of spec: VirtualMachineSpec, progress: (CreationStep) -> Void) -> ServiceError? {
        guard desktopReadIsDue(spec.id) else { return nil }
        let report = desktopReport(of: spec)
        if let failure = report.failure { return Self.desktopSetUpFailed(failure) }
        show(report, of: spec.id, progress: progress)
        return nil
    }

    // Read to its end after the guest's own stop, which counts only after `installed`. The last progress lines can land
    // with `installed` between two reads, so the last one shows here.
    private func desktopSetUpOutcome(of spec: VirtualMachineSpec, progress: (CreationStep) -> Void) throws {
        let report = desktopReport(of: spec, ending: true)
        if let failure = report.failure { throw Self.desktopSetUpFailed(failure) }
        guard report.installed else {
            throw ServiceError.installationFailed(
                "The desktop's set-up stopped before it finished; the console log has what it printed.")
        }
        show(report, of: spec.id, progress: progress)
    }

    // As of the last read, which comes at most once a second.
    private func desktopSaidInstalled(_ id: VirtualMachineID) -> Bool {
        desktopReads[id]?.console.report.installed == true
    }

    private func show(_ report: DesktopSetUpReport, of id: VirtualMachineID, progress: (CreationStep) -> Void) {
        guard let shown = report.progress, shown != desktopReads[id]?.shown else { return }
        desktopReads[id]?.shown = shown
        progress(.installingDesktop(fraction: Double(shown) / 100))
    }

    private static func desktopSetUpFailed(_ words: String) -> ServiceError {
        .installationFailed("The desktop's set-up said \(guest: words); the console log has what it printed.")
    }

    private func desktopReadIsDue(_ id: VirtualMachineID) -> Bool {
        guard let at = desktopReads[id]?.at else { return true }
        return ContinuousClock.now - at >= Self.desktopReadInterval
    }

    // What the console says so far, read on from where the last read ended. `ending` reads after the guest's stop,
    // when a last line without its line break counts too.
    private func desktopReport(of spec: VirtualMachineSpec, ending: Bool = false) -> DesktopSetUpReport {
        var read = desktopReads[spec.id] ?? DesktopRead()
        read.at = ContinuousClock.now
        readConsole(of: spec, into: &read.console)
        if ending {
            read.console.end()
        }
        desktopReads[spec.id] = read
        return read.console.report
    }

    struct DesktopRead {
        var at: ContinuousClock.Instant?
        // The progress the creation shows.
        var shown: Int?
        var console = ConsoleReading<DesktopSetUpReport>()
    }

    // Every byte the guest added since the last read, a piece at a time; the worker keeps a run's log within 64 MiB
    // (ADR-0073).
    private func readConsole<Report>(of spec: VirtualMachineSpec, into reading: inout ConsoleReading<Report>) {
        while true {
            let piece = library.console(of: spec, from: reading.offset, limit: Self.consolePiece)
            reading.read(piece)
            guard piece.bytes.count == Self.consolePiece else { return }
        }
    }

    private func sealTemplate(with spec: VirtualMachineSpec, progress: (CreationStep) -> Void) async throws {
        defer { sealReads[spec.id] = nil }
        try await install(
            "The template", with: spec, showing: .settingUpTemplate, then: .finishing, opensWindow: false,
            within: timing.templateSetUpTimeout, progress: progress,
            failure: { self.templateSealFailure(of: spec) }, installed: { try self.templateSealOutcome(of: spec) })
    }

    // A failed line fails the set-up with the guest's words at once; the guest turns itself off after it anyway.
    private func templateSealFailure(of spec: VirtualMachineSpec) -> ServiceError? {
        templateSealReport(of: spec).failure.map(Self.templateSealFailed)
    }

    private func templateSealOutcome(of spec: VirtualMachineSpec) throws {
        let report = templateSealReport(of: spec, ending: true)
        if let failure = report.failure { throw Self.templateSealFailed(failure) }
        guard report.sealed else {
            throw ServiceError.installationFailed(
                "The template's set-up stopped before it finished; the console log has what it printed.")
        }
    }

    private func templateSealReport(of spec: VirtualMachineSpec, ending: Bool = false) -> TemplateSealReport {
        var reading = sealReads[spec.id] ?? ConsoleReading()
        readConsole(of: spec, into: &reading)
        if ending {
            reading.end()
        }
        sealReads[spec.id] = reading
        return reading.report
    }

    private static func templateSealFailed(_ words: String) -> ServiceError {
        .installationFailed("The template's set-up said \(guest: words); the console log has what it printed.")
    }

    // A Linux catalog template whose set-up boot seals it (ADR-0162).
    private func sealsTemplate(_ creation: MachineCreation) -> Bool {
        let template = try? library.template(named: creation.request.image)
        return template?.becomesTemplate == true && template?.system == .linux
    }

    static let consolePiece = 64 << 10
    static let desktopReadInterval = Duration.seconds(1)

    // The boot after a macOS installation that makes the account and installs the guest agent (ADR-0080).
    private func setUp(
        _ creation: MachineCreation, with spec: VirtualMachineSpec, progress: (CreationStep) -> Void
    ) async throws {
        setRecord(try await library.beginSetUp(creation))
        try await takePlace(for: spec, progress: progress)
        defer { releasePlace(of: spec.id) }
        try await runAgainOnceRefused(spec, progress: progress) {
            progress(.startingMacOS)
            _ = try await launch(
                spec, installation: MachineAssignment.Installation(setUpStep: .startingMacOS),
                lock: library.workerLock(of: spec.id))
            try await waitUntilSetUp(spec.id)
        }
        try await endWorker(of: spec.id, name: spec.name, showing: .finishing, progress: progress)
    }

    // The boot after the set-up, without a window: Xcode, as the Mac has it now, copied in through a read-only share
    // for this boot alone, its first launch, the iOS Simulator and the screen kept on, then osmatesd's stop through
    // the agent. The machine joins the library as a template (ADR-0179).
    private func finishXcodeTemplate(_ creation: MachineCreation, progress: (CreationStep) -> Void) async throws
        -> MachineConfiguration
    {
        let creation = try await library.beginXcodeSetUp(creation)
        setRecord(creation)
        let machine = try await library.stagedMachine(of: creation)
        let xcode = try await library.xcodeApp(of: creation)
        let spec = await library.xcodeSetUpSpec(for: creation, machine: machine, xcode: xcode)
        xcodeBoots.insert(spec.id)
        defer {
            xcodeBoots.remove(spec.id)
            xcodeStops.remove(spec.id)
        }
        try await install(
            "Xcode", with: spec, showing: .copyingXcode, then: .finishing, opensWindow: false,
            within: timing.xcodeStopWait, progress: progress,
            afterStart: { try await self.setUpXcode(in: spec, user: machine.account.user, progress: progress) },
            installed: {
                guard self.xcodeStops.contains(spec.id) else {
                    throw ServiceError.installationFailed("macOS stopped before Xcode was set up.")
                }
            })
        try await library.recordXcode(xcode, of: creation.id)
        return try await library.commitStagedTemplate(creation.id)
    }

    private func setUpXcode(in spec: VirtualMachineSpec, user: String, progress: (CreationStep) -> Void)
        async throws
    {
        let source = try await xcodeShareInGuest(of: spec)
        try await waitForSignIn(of: user, in: spec)
        for step in try XcodeSetUp.steps(user: user, source: source) {
            progress(step.shown)
            let result: GuestCommandResult
            do {
                result = try await run(step.command, in: spec.id, machine: spec.name)
            } catch let cancelled as CancellationError {
                throw cancelled
            } catch {
                throw xcodeBootEnded(spec)
                    ?? ServiceError.installationFailed(
                        "\(host: step.name) did not run: \(host: String(describing: error))")
            }
            guard result.exitCode == 0, !result.timedOut else {
                throw ServiceError.installationFailed(
                    "\(host: step.name) failed: \(guest: SandboxScreen.failure(of: step.command, result))")
            }
        }
        xcodeStops.insert(spec.id)
        guard let control = records[spec.id]?.control else {
            throw xcodeBootEnded(spec) ?? ServiceError.installationFailed("macOS stopped before Xcode was set up.")
        }
        try await control.stop()
    }

    // The worker mounts the shares once the agent answers; the guest's path is the agent's.
    private func xcodeShareInGuest(of spec: VirtualMachineSpec) async throws -> String {
        try await pollXcodeBoot(spec, failing: "The guest did not mount Xcode's share") {
            guard let shares = try? await self.records[spec.id]?.control?.shares() else { return nil }
            return shares.first { $0.share.name == XcodeSetUp.shareName && $0.problem == nil }?.guestPath
        }
    }

    // Provisioning's automatic login signs the account in at each boot (ADR-0080); the account's steps need it.
    private func waitForSignIn(of user: String, in spec: VirtualMachineSpec) async throws {
        _ = try await pollXcodeBoot(spec, failing: "macOS did not sign \(user) in by itself") { () -> Bool? in
            guard case .session(let session)? = try? await self.guest(.sessionState, in: spec.id) else { return nil }
            return session.user == user && !session.showsLoginScreen ? true : nil
        }
    }

    private func pollXcodeBoot<Value>(
        _ spec: VirtualMachineSpec, failing reason: String, _ look: () async -> Value?
    ) async throws -> Value {
        let deadline = SuspendingClock.now + timing.xcodeBootWait
        while true {
            try Task.checkCancellation()
            if let ended = xcodeBootEnded(spec) { throw ended }
            if let value = await look() { return value }
            guard SuspendingClock.now < deadline else {
                throw ServiceError.installationFailed("\(host: reason) within \(host: timing.xcodeBootWait.spoken).")
            }
            try await Task.sleep(for: timing.xcodePoll)
        }
    }

    // Why the boot can't go on: a stop someone else asked, or a machine that stopped or failed by itself.
    private func xcodeBootEnded(_ spec: VirtualMachineSpec) -> ServiceError? {
        reapExitedWorkers()
        if let stopped = stopOnRequest(of: spec.id) { return .installationFailed(HostText(host: stopped)) }
        guard let record = records[spec.id] else {
            return .installationFailed("macOS stopped before Xcode was set up.")
        }
        guard record.status.state.isFinal else { return nil }
        return record.startError
            ?? .installationFailed(HostText(host: record.status.detail ?? "macOS stopped before Xcode was set up."))
    }

    // A worker the framework refused while one of osmatesd's macOS machines held a place ends, and its run waits at
    // the front of the line again (ADR-0104 point 10).
    private func runAgainOnceRefused(
        _ spec: VirtualMachineSpec, progress: (CreationStep) -> Void, _ run: () async throws -> Void
    ) async throws {
        defer { handedOn[spec.id] = nil }
        while true {
            do {
                return try await run()
            } catch is PlaceRefused {
                try await endWorker(of: spec.id, name: spec.name, showing: .waitingForMacOS, progress: progress)
                try await takePlace(for: spec, again: true, progress: progress)
            }
        }
    }

    private struct PlaceRefused: Error {}

    // The staged bundle joins the library only once its worker has exited.
    private func endWorker(
        of id: VirtualMachineID, name: String, showing next: CreationStep, progress: (CreationStep) -> Void
    ) async throws {
        progress(next)
        await endInstallWorker(of: id, name: name)
        records[id] = nil
        // A job cancelled while the worker exited discards the creation, as `vm create` says.
        try Task.checkCancellation()
    }

    // A start failure osmatesd worded from the worker's report, as a refused restore image, fails it as is (ADR-0104).
    // A guest still running `stopGrace` after it `finished` is judged as one that stopped, and the worker's end turns
    // it off.
    private func waitUntilInstalled(
        _ id: VirtualMachineID, system: String, within limit: Duration? = nil, failure: () -> ServiceError? = { nil },
        late: () -> String? = { nil }, finished: () -> Bool = { false }, stopGrace: Duration = .zero,
        installed: () throws -> Void = {}
    ) async throws {
        let stoppedItself = try await waitUntilStopped(
            id, within: limit ?? timing.installTimeout, late: late() ?? "\(system) was not installed in time.",
            failure: failure, finished: finished, grace: stopGrace
        ) { status in
            guard status.state == .stopped else {
                throw records[id]?.startError
                    ?? ServiceError.installationFailed(HostText(host: status.detail ?? "\(system) was not installed."))
            }
        }
        if !stoppedItself {
            update(id) { $0.detail = Self.stillRunning(after: stopGrace) }
        }
        try installed()
    }

    private static func stillRunning(after grace: Duration) -> String {
        "The guest did not turn itself off within \(grace.spoken) of saying it was installed, so osmatesd turns it off."
    }

    // The set-up's own stop counts once its worker reported the last step before it (ADR-0080). A start failure
    // osmatesd worded, as the framework's limit or a full volume, fails it as is (ADR-0104).
    private func waitUntilSetUp(_ id: VirtualMachineID) async throws {
        try await waitUntilStopped(id, within: timing.setUpTimeout, late: "macOS was not set up in time.") { status in
            guard status.state == .stopped else {
                throw records[id]?.startError
                    ?? ServiceError.installationFailed(
                        HostText(host: "macOS could not be set up: \(status.detail ?? "its machine failed.")"))
            }
            guard records[id]?.installation?.setUpStep == .finishing else {
                throw ServiceError.installationFailed("macOS stopped before its set-up finished.")
            }
        }
    }

    // Throws once cancelled, once its machine stopped other than by itself, and once `failure` says why. False when
    // the machine still runs `grace` after `finished` first said the guest is done; `limit` no longer counts then.
    @discardableResult
    private func waitUntilStopped(
        _ id: VirtualMachineID, within limit: Duration, late: @autoclosure () -> String,
        failure: () -> ServiceError? = { nil }, finished: () -> Bool = { false }, grace: Duration = .zero,
        outcome: (VirtualMachineStatus) throws -> Void
    ) async throws -> Bool {
        var running = Duration.zero
        var checked = SuspendingClock.now
        var finishedAt: Duration?
        while true {
            reapExitedWorkers()
            if let stopped = stopOnRequest(of: id) {
                throw ServiceError.installationFailed(HostText(host: stopped))
            }
            if let failure = failure() {
                throw failure
            }
            if records[id]?.waitsForPlace == true {
                throw PlaceRefused()
            }
            let status = records[id]?.status
            if let status, status.state.isFinal {
                try outcome(status)
                return true
            }
            let now = SuspendingClock.now
            if status?.state != .paused {
                running += now - checked
            }
            checked = now
            if finishedAt == nil, finished() {
                finishedAt = running
            }
            if let finishedAt {
                if running - finishedAt >= grace { return false }
            } else {
                guard running < limit else { throw ServiceError.installationFailed(HostText(host: late())) }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    // Why an installation failed once someone stopped its machine, whatever the machine reported then.
    private func stopOnRequest(of id: VirtualMachineID) -> String? {
        guard let record = records[id], record.status.state.isFinal, record.stopRequested else { return nil }
        if xcodeBoots.contains(id) {
            return xcodeStops.contains(id) ? nil : "macOS was stopped before Xcode was set up."
        }
        if record.installation?.setsUpMacOS == true {
            return "macOS was stopped before its set-up finished."
        }
        if let creation = activeCreations[record.spec.id]?.record, sealsTemplate(creation) {
            return "The template's set-up was stopped before it finished."
        }
        if let installer = installerFinishingThroughItsAgent(record.spec.id) {
            return "\(installer.title) was stopped before its installation finished."
        }
        return switch record.spec.system {
        case .windows?: "Windows was stopped before Setup finished."
        case .linux?: "The desktop's set-up was stopped before it finished."
        case .freeBSD?: "FreeBSD was stopped before its creation finished."
        case .macOS?, nil: "macOS was stopped before its installation finished."
        }
    }

    // A creation's worker that rejoined a restarted daemon goes on; an installed macOS then gets its set-up (ADR-0080).
    func adoptInstall(_ creation: MachineCreation) {
        pendingInstalls.remove(creation.id)
        interruptions[creation.id] = nil
        let task = Task { try await self.finishAdoptedInstall(creation) }
        activeCreations[creation.id] = ActiveCreation(record: creation, step: workerStep(of: creation), task: task)
    }

    private func finishAdoptedInstall(_ creation: MachineCreation) async throws -> MachineConfiguration {
        let id = creation.id
        let progress: (CreationStep) -> Void = { self.setStep($0, of: id) }
        do {
            if creation.phase == .xcode {
                // Its steps were osmatesd's, which ended with it: the boot runs again from its start (ADR-0179).
                await endInstallWorker(of: id, name: creation.name)
                records[id] = nil
                return joinedLibrary(try await finishXcodeTemplate(creation, progress: progress))
            } else if creation.phase == .setUp {
                try await waitUntilSetUp(id)
                try await endWorker(of: id, name: creation.name, showing: .finishing, progress: progress)
                if setsUpXcode(creation) {
                    return joinedLibrary(try await finishXcodeTemplate(creation, progress: progress))
                }
            } else if installsMacOS(creation) {
                let setUp = try await library.setUpSpec(
                    for: creation, machine: library.stagedMachine(of: creation))
                try await waitUntilInstalled(id, system: "macOS")
                try await endWorker(
                    of: id, name: creation.name, showing: setUp == nil ? .finishing : .startingMacOS,
                    progress: progress)
                if let setUp {
                    try await self.setUp(creation, with: setUp, progress: progress)
                    if setsUpXcode(creation) {
                        return joinedLibrary(try await finishXcodeTemplate(creation, progress: progress))
                    }
                }
            } else if sealsTemplate(creation) {
                guard let spec = records[id]?.spec else {
                    throw ServiceError.installationFailed("The template's set-up stopped before it finished.")
                }
                // The same checks and limit as a set-up started here, counted again from the adoption (ADR-0162).
                defer { sealReads[id] = nil }
                try await waitUntilInstalled(
                    id, system: "The template", within: timing.templateSetUpTimeout,
                    failure: { self.templateSealFailure(of: spec) },
                    installed: { try self.templateSealOutcome(of: spec) })
                try await endWorker(of: id, name: creation.name, showing: .finishing, progress: progress)
                let template = try await library.commitStagedTemplate(creation.id)
                activeCreations[creation.id] = nil
                append(.created, for: creation.id, name: template.name, configuration: template)
                return template
            } else if let installer = installerFinishingThroughItsAgent(id) {
                guard let spec = records[id]?.spec else {
                    throw ServiceError.installationFailed(
                        "\(host: installer.title) stopped before its installation finished.")
                }
                defer {
                    desktopReads[id] = nil
                    endingFirstBoots.remove(id)
                }
                // An agent that answered before the restart is not announced again.
                if await records[id]?.control?.agentStatus().identity != nil {
                    installedSystemAnswered(id)
                }
                try await waitUntilInstalled(
                    id, system: installer.title, within: installerLimit(of: installer),
                    failure: { self.installerFailure(of: spec, installer: installer) },
                    installed: { try self.installerOutcome(of: spec, installer: installer) })
                try await endWorker(of: id, name: creation.name, showing: .finishing, progress: progress)
            } else if installsDesktop(creation) {
                guard let spec = records[id]?.spec else {
                    throw ServiceError.installationFailed("The desktop's set-up stopped before it finished.")
                }
                // The same checks, limit and grace as a set-up started here, counted again from the adoption
                // (ADR-0136).
                defer { desktopReads[id] = nil }
                let limit = desktopLimit(of: try? library.template(named: creation.request.image))
                try await waitUntilInstalled(
                    id, system: "The desktop", within: limit,
                    failure: { self.desktopSetUpFailure(of: spec, progress: progress) },
                    finished: { self.desktopSaidInstalled(id) }, stopGrace: timing.desktopStopGrace,
                    installed: { try self.desktopSetUpOutcome(of: spec, progress: progress) })
                try await endWorker(of: id, name: creation.name, showing: .finishing, progress: progress)
            } else {
                defer { endFirstLogonReads(of: id) }
                // An agent that answered before the restart is not announced again.
                if await records[id]?.control?.agentStatus().identity != nil {
                    readsTheFirstLogon(of: id)
                }
                try await waitUntilInstalled(
                    id, system: "Windows", failure: { self.firstLogonFailure(of: id) },
                    late: { self.firstLogonLate(of: id) })
                try await endWorker(of: id, name: creation.name, showing: .finishing, progress: progress)
            }
            return joinedLibrary(try await library.commitCreation(creation.id))
        } catch {
            try await end(creation, after: error)
        }
    }

    // An adopted creation's machine joins the library as one this osmatesd made does.
    private func joinedLibrary(_ machine: MachineConfiguration) -> MachineConfiguration {
        activeCreations[machine.id] = nil
        append(.created, for: machine.id, name: machine.name, configuration: machine)
        return machine
    }

    // The firmware boots Windows Setup from the answer disc once, and says on its console when it starts it or why it
    // could not; nothing is sent to the machine (ADR-0051).
    private func waitForSetup(of spec: VirtualMachineSpec, creation: MachineCreation) async throws {
        let deadline = SuspendingClock.now + timing.setupBootTimeout
        while WindowsInstallation.setupStart(in: library.console(of: spec, last: Self.maximumLog)) != .started {
            reapExitedWorkers()
            if let stopped = stopOnRequest(of: spec.id) {
                throw ServiceError.installationFailed(HostText(host: stopped))
            }
            if let failure = setupFailure(of: spec, creation: creation) {
                throw failure
            }
            // A worker that ended says why, as one that exited before it checked in does.
            if let status = records[spec.id]?.status, status.state.isFinal, let detail = status.detail {
                throw ServiceError.installationFailed(HostText(host: detail))
            }
            guard SuspendingClock.now < deadline, records[spec.id]?.status.state.isFinal == false else {
                throw ServiceError.installationFailed("The firmware did not start Windows Setup.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // Why the firmware could not start Windows Setup, once its console says so; a loader that fails after it started
    // returns to the firmware, which says that too. The file is the wrong one, as an ISO for x64 PCs is (ADR-0104).
    private func setupFailure(of spec: VirtualMachineSpec, creation: MachineCreation) -> ServiceError? {
        guard
            case .failed(let status) = WindowsInstallation.setupStart(
                in: library.console(of: spec, last: Self.maximumLog))
        else {
            return nil
        }
        return .installationMediaRefused(
            creation: creation.name, file: creation.installationFile?.name ?? "the installation file",
            .setupDidNotStart(status))
    }

    // Each step of the first logon that fails names itself in a record, which holds back Setup's shutdown; the agent
    // the first logon installs reads it as long as the machine runs (ADR-0072).
    func readsTheFirstLogon(of id: VirtualMachineID) {
        guard let record = records[id], record.installation != nil, record.spec.system == .windows,
            firstLogonReads[id] == nil
        else { return }
        let (spec, interval, reads) = (record.spec, timing.firstLogonRead, UUID())
        firstLogonReads[id] = reads
        Task {
            while firstLogonReads[id] == reads, failedFirstLogons[id] == nil,
                records[id].map({ !$0.status.state.isFinal }) == true
            {
                if let result = try? await run(WindowsFirstLogon.readsTheRecord, in: id, machine: spec.name),
                    let step = WindowsFirstLogon.failedStep(in: result.standardOutput)
                {
                    // Not for a creation that ended while the read was out.
                    if firstLogonReads[id] == reads { failedFirstLogons[id] = step }
                    return
                }
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func firstLogonFailure(of id: VirtualMachineID) -> ServiceError? {
        failedFirstLogons[id].map {
            .installationFailed(HostText(host: "Windows' first logon could not \($0.task), so Setup did not finish."))
        }
    }

    // A first logon whose agent did not install has no record to read, so its creation fails at the limit.
    private func firstLogonLate(of id: VirtualMachineID) -> String? {
        firstLogonReads[id] == nil
            ? "Windows was not installed in time: the guest agent its first logon installs never answered." : nil
    }

    private func endFirstLogonReads(of id: VirtualMachineID) {
        firstLogonReads[id] = nil
        failedFirstLogons[id] = nil
    }

    static let pausedForUpdateReason = "osmatesd stopped it for OSMates' update; the next osmatesd goes on with it."
}
