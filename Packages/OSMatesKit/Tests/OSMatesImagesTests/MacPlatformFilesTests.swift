import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing
import Virtualization

@testable import OSMatesImages

// A macOS machine's platform files as the import's child reads them: within their bounds, through Virtualization's
// initializers, and as a digest of the two (ADR-0147 point 4).
@Suite(.timeLimit(.minutes(1))) struct MacPlatformFilesTests {
    func source(model: Data, identifier: Data, auxiliary: Data = Data(count: 1 << 20)) throws -> MacPlatformSource {
        let folder = try ImportTestFolder()
        try folder.write("AuxiliaryStorage", auxiliary)
        let files = try folder.named()
        return MacPlatformSource(
            hardwareModel: model, machineIdentifier: identifier, auxiliaryStorageName: "AuxiliaryStorage",
            auxiliaryStorage: try #require(files.input("AuxiliaryStorage")))
    }

    @Test func anUnreadableModelIsMalformed() throws {
        let identifier = VZMacMachineIdentifier().dataRepresentation
        #expect(throws: ImportProblem.malformed(.macPlatform)) {
            try MacPlatformFiles.check(try source(model: Data("not a model".utf8), identifier: identifier))
        }
        #expect(throws: ImportProblem.malformed(.macPlatform)) {
            try MacPlatformFiles.check(try source(model: Data(count: (64 << 10) + 1), identifier: identifier))
        }
    }

    @Test(.enabled(if: ImportChildTests.hardwareModel != nil, "a macOS machine in this Mac's library gives a model"))
    func anIdentifierThatDoesNotReadIsMalformed() throws {
        let model = try #require(ImportChildTests.hardwareModel)
        #expect(throws: ImportProblem.malformed(.macPlatform)) {
            try MacPlatformFiles.check(try source(model: model, identifier: Data("not an identifier".utf8)))
        }
        let digest = try MacPlatformFiles.check(
            try source(model: model, identifier: VZMacMachineIdentifier().dataRepresentation))
        #expect(digest.count == 64)
    }

    @Test func auxiliaryStorageOutsideItsBounds() throws {
        let identifier = VZMacMachineIdentifier().dataRepresentation
        #expect(throws: ImportProblem.malformed(.auxiliaryStorage)) {
            try MacPlatformFiles.checkBounds(
                try source(model: Data("m".utf8), identifier: identifier, auxiliary: Data()))
        }
        #expect(throws: ImportProblem.malformed(.macPlatform)) {
            try MacPlatformFiles.checkBounds(try source(model: Data("m".utf8), identifier: Data(count: (4 << 10) + 1)))
        }
    }

    @Test func digestsTheTwoFiles() throws {
        let one = try MacPlatformFiles.checkBounds(try source(model: Data("ab".utf8), identifier: Data("c".utf8)))
        let other = try MacPlatformFiles.checkBounds(try source(model: Data("a".utf8), identifier: Data("bc".utf8)))
        #expect(one.count == 64 && one != other, "each file's length goes into the digest")
        #expect(
            one == (try MacPlatformFiles.checkBounds(try source(model: Data("ab".utf8), identifier: Data("c".utf8)))))
        #expect(one.allSatisfy { "0123456789abcdef".contains($0) })
    }
}
