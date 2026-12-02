import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0093 point 8: an osmatesd of another build hears nothing more from the library until the update is finished, so
// that the library's polling does not end a drained osmatesd under the finish.
extension LibraryModelTests {
    @Test func anOtherBuildStopsTheLibraryUntilTheUpdateIsFinished() async throws {
        let model = makeModel()
        let running = try await run(model)
        defer { running.cancel() }
        let earlier = ServiceIdentity(
            build: AppBuild(version: "0.1.0", signature: "aaaa1111"), application: "/Applications/OSMates.app",
            processIdentifier: 500, phase: .outdated)

        service.interrupt(with: ServiceError.otherBuild(earlier))
        try await eventually(timeout: .seconds(3)) { model.otherBuild == earlier }
        let asked = service.calls("status")
        // Ten of the model's retries.
        try await Task.sleep(for: .milliseconds(200))

        #expect(service.calls("status") == asked)
        #expect(model.connectionProblem == nil)

        service.restart(as: supervisor)
        model.updateFinished()
        try await eventually(timeout: .seconds(3)) { model.otherBuild == nil && service.calls("status") > asked }
    }
}
