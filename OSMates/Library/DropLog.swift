#if DEBUG
    import Foundation

    // Tells a drag macOS never delivered from a drop the app took (ADR-0122).
    enum DropLog {
        static let key = "TestDropLog"

        struct Line: Encodable {
            var target: String
            var files: [String]
            var date: Date
        }

        static func took(_ urls: [URL], at target: String) {
            guard let path = UserDefaults.standard.string(forKey: key) else { return }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let line = Line(target: target, files: urls.map { $0.path(percentEncoded: false) }, date: .now)
            guard var data = try? encoder.encode(line) else { return }
            data.append(UInt8(ascii: "\n"))
            let url = URL(filePath: path)
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
#endif
