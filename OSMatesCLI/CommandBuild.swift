import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import OSMatesXPC

// The build of the OSMates.app this `osmates` runs from, read as it starts (ADR-0093 point 1). Every message to osmatesd
// carries it, and an osmatesd of another build answers with its own.
enum CommandBuild {
    static let launchPath = AppSignature.launchPath(executable: Bundle.main.executableURL ?? URL(filePath: "/"))
    static let own = AppSignature.ownBuild(launchedFrom: launchPath)

    // sysexits(3)'s EX_TEMPFAIL: the same command works once the update is finished.
    static let updating: Int32 = 75

    // A command that started while OSMates was replaced runs nothing; OSMatesCommand says so.
    static var signature: String {
        own.signature
    }

    // The app at this command's path was replaced while it started.
    struct Updated: Error, CustomStringConvertible {
        var description: String { "OSMates was updated while this command started; run it again." }
    }

    // osmatesd of another build answered: either it is the build installed here, and this command is the earlier one,
    // or it is the earlier osmatesd, which an update waits to end (ADR-0093 point 15).
    static func explain(_ daemon: ServiceIdentity) async -> String {
        if let installed = AppSignature.build(ofApp: launchPath), installed == daemon.build {
            return "osmatesd was updated to \(daemon.build.version) while this ran; run the command again."
        }
        let plan = try? await XPCUpdateService(connection: .commandLine(build: signature)).plan()
        let holders = plan?.holding.map(\.name) ?? []
        let held = holders.isEmpty ? "" : " It still runs \(holders.joined(separator: ", "))."
        return
            "OSMates was updated, and osmatesd \(daemon.build.version) still runs from \(daemon.application).\(held) "
            + "Open OSMates to finish the update."
    }
}
