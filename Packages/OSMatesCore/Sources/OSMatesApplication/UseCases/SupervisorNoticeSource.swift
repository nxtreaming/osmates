import Foundation
import OSMatesDomain

// What `Notices` reads, from the supervisor's machines and the library (ADR-0110). `freeOverride` stands in for the
// volume's free space when it gives a value, as a Debug osmatesd's `TestLibraryFree` default does.
public struct SupervisorNoticeSource: NoticeSource {
    private let supervisor: VirtualMachineSupervisor
    private let library: MachineLibrary
    private let freeOverride: @Sendable () -> UInt64?

    public init(
        supervisor: VirtualMachineSupervisor, library: MachineLibrary,
        freeOverride: @escaping @Sendable () -> UInt64? = { nil }
    ) {
        self.supervisor = supervisor
        self.library = library
        self.freeOverride = freeOverride
    }

    public func machines() async -> [NoticeMachine] {
        guard let statuses = try? await supervisor.virtualMachines() else { return [] }
        let active = statuses.filter { !$0.state.isFinal }
        guard !active.isEmpty else { return [] }
        let configurations = Dictionary(
            ((try? await library.machines()) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let creations = Dictionary(
            ((try? await library.creations()) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        var machines: [NoticeMachine] = []
        for status in active {
            if let configuration = configurations[status.id] {
                // macOS installing an update is silent through its restart, as an installation is (ADR-0133).
                machines.append(
                    NoticeMachine(
                        status, isInstalling: await supervisor.isUpdatingMacOS(status.id),
                        creator: configuration.creator, hasDisplay: (status.display ?? configuration.display) != nil,
                        watchdog: configuration.watchdog == true && !configuration.isEphemeral,
                        memorySize: configuration.memorySize))
            } else if let creation = creations[status.id] {
                machines.append(
                    NoticeMachine(
                        status, isInstalling: true, creator: creation.request.creator, hasDisplay: status.display != nil
                    ))
            }
        }
        return machines
    }

    public func creations() async -> [NoticeCreation] {
        ((try? await library.creations()) ?? []).map { creation in
            NoticeCreation(
                id: creation.id, startedAt: creation.startedAt, creator: creation.request.creator,
                system: (try? library.template(named: creation.request.image))?.system ?? .linux,
                file: library.installationFileKind(of: creation), startsMachine: creation.request.start != nil)
        }
    }

    public func freeSpace() async throws -> VolumeSpace {
        var space = try await library.freeSpace()
        if let free = freeOverride() {
            space.free = free
        }
        return space
    }
}

extension NoticeMachine {
    init(
        _ status: VirtualMachineStatus, isInstalling: Bool, creator: String?, hasDisplay: Bool, watchdog: Bool = false,
        memorySize: UInt64? = nil
    ) {
        self.init(
            id: status.id, name: status.name, state: status.state, pauseReason: status.pauseReason,
            isInstalling: isInstalling, creator: creator, hasDisplay: hasDisplay,
            worker: status.workerProcessIdentifier, watchdog: watchdog, memorySize: memorySize)
    }
}
