import Foundation
import OSMatesDomain

// What GitLab Runner's custom executor stages ask of the person's machines through osmatesd (ADR-0184).
public protocol GitLabJobMachines: Sendable {
    // A library machine or template's system and account.
    func source(named name: String) async throws -> CIRunnerSource
    // An ephemeral clone without shares, clipboard or sound, which osmatesd stops, and so deletes, once process `owner`
    // exits.
    func clone(_ source: String, as name: String, owner: Int32) async throws
    // Until its guest agent answers; a macOS clone waits for one of the two macOS places.
    func start(_ machine: String, progress: @escaping @Sendable (String) async -> Void) async throws
    // `input` goes to the program's standard input, and its output comes as the program writes it.
    func run(
        _ process: GuestProcessRequest, input: Data, in machine: String,
        output: @escaping @Sendable (GuestOutputStream, Data) async throws -> Void
    ) async throws -> GuestProcessState
    // Turns it off and deletes it; false when there was no such machine.
    func delete(_ machine: String) async throws -> Bool
}
