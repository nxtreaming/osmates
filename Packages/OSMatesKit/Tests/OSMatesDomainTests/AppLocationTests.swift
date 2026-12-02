import OSMatesDomain
import Testing

// ADR-0213: a copy on a read-only volume or translocated by Gatekeeper says to move it; one in a writable folder runs.
@Suite struct AppLocationTests {
    @Test func aMountedDiskImageMustMove() {
        let location = AppLocation(path: "/Volumes/OSMates/OSMates.app", isOnReadOnlyVolume: true)

        #expect(location.mustMove)
        #expect(!location.isTranslocated)
    }

    @Test func aTranslocatedCopyMustMoveWhateverItsVolumeSays() {
        let path = "/private/var/folders/qz/x1y2z3/T/AppTranslocation/6F1C2B9E-4D0A-4C59/d/OSMates.app"

        #expect(AppLocation(path: path, isOnReadOnlyVolume: false).mustMove)
        #expect(AppLocation(path: path, isOnReadOnlyVolume: true).isTranslocated)
    }

    @Test(arguments: [
        "/Applications/OSMates.app", "/Users/alex/Applications/OSMates.app", "/Users/alex/Tools/OSMates.app",
        "/Users/alex/AppTranslocation Notes/OSMates.app",
    ])
    func aWritableFolderRuns(path: String) {
        let location = AppLocation(path: path, isOnReadOnlyVolume: false)

        #expect(!location.mustMove)
        #expect(!location.isTranslocated)
    }
}
