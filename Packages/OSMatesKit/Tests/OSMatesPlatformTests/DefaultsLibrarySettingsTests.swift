import Foundation
import OSMatesApplication
import OSMatesPlatform
import Testing

// ADR-0124: whether machines go into backups, in osmatesd's defaults; a suite of its own, never osmatesd's real one.
@Suite struct DefaultsLibrarySettingsTests {
    @Test func isOffUntilSetAndKeepsWhatWasSet() throws {
        let suite = "com.osmates.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DefaultsLibrarySettings(suite: suite)
        #expect(!settings.backsUpMachines)

        settings.setBacksUpMachines(true)

        #expect(settings.backsUpMachines)
        #expect(DefaultsLibrarySettings(suite: suite).backsUpMachines, "another reader of the domain")
        #expect(defaults.bool(forKey: "BacksUpMachines"))
        settings.setBacksUpMachines(false)
        #expect(!DefaultsLibrarySettings(suite: suite).backsUpMachines)
    }

    // ADR-0068: the image cache's folder and a move of it that has not ended, one value in osmatesd's defaults.
    @Test func keepsTheImageCachesRecordWhole() throws {
        let suite = "com.osmates.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DefaultsLibrarySettings(suite: suite)
        #expect(settings.imageCache == ImageCacheRecord(), "the default folder until one is chosen")
        let folder = ImageCacheFolder(
            path: "/Volumes/Samsung T7/OSMates Images", bookmark: Data([1, 2, 3]), volumeID: "7A1B2C3D",
            volumeName: "Samsung T7", pathOnVolume: "/OSMates Images")
        let record = ImageCacheRecord(
            folder: nil,
            move: ImageCacheRecord.Move(to: folder, from: ["/Users/me/Library/Caches/OSMates/Images"], committed: false)
        )

        settings.setImageCache(record)

        #expect(DefaultsLibrarySettings(suite: suite).imageCache == record)
        defaults.set(Data("not a record".utf8), forKey: DefaultsLibrarySettings.imageCacheKey)
        #expect(settings.imageCache == ImageCacheRecord())
    }
}
