import Darwin
import Foundation
import OSMatesApplication

// A write that failed for room, which the library words with the creation it was for (ADR-0104).
enum OutOfSpace {
    static func matches(code: Int32) -> Bool {
        code == ENOSPC || code == EDQUOT
    }

    // Foundation's NSFileWriteOutOfSpaceError, a system call's error, or either as the underlying error.
    static func matches(_ error: any Error) -> Bool {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (NSPOSIXErrorDomain, let code): if matches(code: Int32(code)) { return true }
        case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError): return true
        default: break
        }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(matches) ?? false
    }

    // Named as the room checks name it: the name Finder shows, or the folder's path.
    static func filled(writing file: URL) -> VolumeFilled {
        let folder = file.deletingLastPathComponent()
        let values = try? folder.resourceValues(forKeys: [.volumeLocalizedNameKey])
        return VolumeFilled(volume: values?.volumeLocalizedName ?? folder.path)
    }

    // A system call's error on a file being written: a full volume, which an open, a write, a size, a hole and a flush
    // can each meet, or the write's failure.
    static func writeError(_ code: Int32, path: String, doing action: String? = nil) -> any Error {
        if matches(code: code) { return filled(writing: URL(filePath: path)) }
        let reason = String(cString: strerror(code))
        return ImageError.writeFailed(path, action.map { "\($0): \(reason)" } ?? reason)
    }
}
