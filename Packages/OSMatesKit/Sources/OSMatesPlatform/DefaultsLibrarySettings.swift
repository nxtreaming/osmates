import Foundation
import OSMatesApplication

// In osmatesd's own defaults, nil suite, or a test's suite: UserDefaults isn't Sendable, so it keeps the name
// (ADR-0124).
public struct DefaultsLibrarySettings: LibrarySettings {
    public static let backsUpMachinesKey = "BacksUpMachines"

    private let suite: String?

    public init(suite: String? = nil) {
        self.suite = suite
    }

    private var defaults: UserDefaults? {
        guard let suite else { return .standard }
        return UserDefaults(suiteName: suite)
    }

    public var backsUpMachines: Bool {
        defaults?.bool(forKey: Self.backsUpMachinesKey) ?? false
    }

    public func setBacksUpMachines(_ on: Bool) {
        defaults?.set(on, forKey: Self.backsUpMachinesKey)
    }
}

// The image cache's folder and a move of it that has not ended, as one JSON value: a record that cannot be read is the
// default folder (ADR-0068).
extension DefaultsLibrarySettings: ImageCacheSettings {
    public static let imageCacheKey = "ImageCache"

    public var imageCache: ImageCacheRecord {
        guard let data = defaults?.data(forKey: Self.imageCacheKey),
            let record = try? JSONDecoder().decode(ImageCacheRecord.self, from: data)
        else { return ImageCacheRecord() }
        return record
    }

    public func setImageCache(_ record: ImageCacheRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults?.set(data, forKey: Self.imageCacheKey)
    }
}
