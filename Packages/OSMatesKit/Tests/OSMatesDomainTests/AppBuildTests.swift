import Foundation
import OSMatesDomain
import Testing

// ADR-0093 point 1: a build is its signature; the version and the engine revision say what it is.
@Suite struct AppBuildTests {
    @Test func twoBuildsDifferBySignatureAlone() {
        let built = AppBuild(version: "0.2.0", signature: "1a2b3c4d5e6f", engine: "e1")

        #expect(built == AppBuild(version: "0.2.1", signature: "1a2b3c4d5e6f", engine: "e2"))
        #expect(built != AppBuild(version: "0.2.0", signature: "6f5e4d3c2b1a", engine: "e1"))
        #expect(Set([built, AppBuild(version: "0.3.0", signature: "1a2b3c4d5e6f")]).count == 1)
    }

    @Test func describesItsVersionAndSignature() {
        #expect(AppBuild(version: "0.2.0", signature: "1a2b3c4d5e6f").description == "0.2.0 (1a2b3c4d)")
    }

    @Test func unsignedEqualsUnsigned() {
        let first = AppBuild.unsigned(version: "0.2.0")
        let second = AppBuild.unsigned(version: "0.3.0", engine: "e1")

        #expect(first == second && first.isUnsigned)
        #expect(first != AppBuild(version: "0.2.0", signature: "1a2b3c4d"))
    }

    // What a machine records compares every field, as unsigned builds of two versions are one build (ADR-0094).
    @Test func identicalBuildsMatchInEveryField() {
        let built = AppBuild(version: "0.2.0", signature: "1a2b3c4d", engine: "e1")

        #expect(built.isIdentical(to: AppBuild(version: "0.2.0", signature: "1a2b3c4d", engine: "e1")))
        #expect(!built.isIdentical(to: AppBuild(version: "0.2.1", signature: "1a2b3c4d", engine: "e1")))
        #expect(!built.isIdentical(to: AppBuild(version: "0.2.0", signature: "1a2b3c4d", engine: "e2")))
        #expect(!AppBuild.unsigned(version: "0.2.0").isIdentical(to: .unsigned(version: "0.3.0")))
    }

    @Test func aPhaseAnotherBuildAddedReadsAsOutdated() {
        #expect(UpdatePhase(reading: "ready") == .ready)
        #expect(UpdatePhase(reading: "migrating") == .outdated)
    }
}
