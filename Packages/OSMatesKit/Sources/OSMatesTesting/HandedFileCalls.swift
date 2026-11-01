import Foundation
import OSMatesApplication
import OSMatesDomain

// A creation from one handed file, as most tests begin one: a source of that file (ADR-0117).
extension MachineLibrary {
    public func beginCreation(_ request: MachineRequest, file: HandedFile?) async throws -> MachineCreation {
        try await beginCreation(request, source: file.map(HandedSource.init))
    }
}

extension VirtualMachineSupervisor {
    public func createMachine(_ request: MachineRequest, media: HandedFile, job: JobID? = nil) async throws
        -> MachineConfiguration
    {
        try await createMachine(request, media: HandedSource(media), job: job)
    }

    public func resumeCreation(named name: String, media: HandedFile, job: JobID? = nil) async throws
        -> MachineConfiguration
    {
        try await resumeCreation(named: name, media: HandedSource(media), job: job)
    }
}

extension JobService {
    public func startJob(_ request: JobRequest, media: HandedFile) async throws -> JobStatus {
        try await startJob(request, media: HandedSource(media))
    }
}
