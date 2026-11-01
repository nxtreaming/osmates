import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// A macOS machine's detail names its layouts as this Mac names them, through the port the app hands the model
// (ADR-0125).
extension LibraryModelTests {
    @Test func namesLayoutsAsThisMacDoes() async throws {
        let model = LibraryModel(
            service: service, jobs: jobs, reconnections: reconnections, ssh: ssh.setup(), timing: Self.modelTiming,
            activation: activation.activation, hostLocale: FakeHostLocale())
        #expect(model.keyboardLayoutNames.isEmpty)

        await model.loadKeyboardLayoutNames()

        #expect(model.keyboardLayoutNames["com.apple.keylayout.Dvorak"] == "Dvorak")
        #expect(model.keyboardLayoutNames["com.apple.keylayout.US"] == "U.S.")
    }

    @Test func namesNoLayoutWithoutTheMacsLocale() async throws {
        let model = makeModel()

        await model.loadKeyboardLayoutNames()

        #expect(model.keyboardLayoutNames.isEmpty)
    }
}
