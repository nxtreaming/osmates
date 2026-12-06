import OSMatesDomain
import Testing

// ADR-0213: a copy on a read-only volume or translocated by Gatekeeper says to move it; one in a writable folder runs.
// ADR-0236 point 15: Show in Finder selects the original a mounted volume holds.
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

    static let translocated = AppLocation(
        path: "/private/var/folders/qz/x1y2z3/T/AppTranslocation/6F1C2B9E-4D0A-4C59/d/OSMates.app",
        isOnReadOnlyVolume: true)

    @Test func showInFinderSelectsTheOriginalOnTheDiskImage() {
        let copies = [
            AppLocation.Copy(path: Self.translocated.path, identifier: "com.osmates.OSMates", build: "120"),
            AppLocation.Copy(path: "/Volumes/Other/OSMates.app", identifier: "com.osmates.OSMates", build: "118"),
            AppLocation.Copy(path: "/Volumes/Tools/Notes.app", identifier: "com.example.Notes", build: "120"),
            AppLocation.Copy(path: "/Volumes/OSMates/OSMates.app", identifier: "com.osmates.OSMates", build: "120"),
        ]

        let original = Self.translocated.original(among: copies, identifier: "com.osmates.OSMates", build: "120")

        #expect(original == "/Volumes/OSMates/OSMates.app")
    }

    @Test func showInFinderSelectsThisCopyWithoutAnOriginal() {
        let path = Self.translocated.path
        let other = [
            AppLocation.Copy(path: "/Volumes/Other/OSMates.app", identifier: "com.osmates.OSMates", build: "1")
        ]

        #expect(Self.translocated.original(among: other, identifier: "com.osmates.OSMates", build: "2") == path)
        #expect(Self.translocated.original(among: other, identifier: nil, build: nil) == path)
    }
}
