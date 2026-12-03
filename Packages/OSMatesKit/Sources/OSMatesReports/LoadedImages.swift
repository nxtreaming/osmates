import Foundation
import MachO

// The images loaded in this process, which a hang's binaries are found among by their UUID (ADR-0126 point 5).
enum LoadedImages {
    // By their LC_UUID, through dyld's documented calls (dyld(3)).
    static func byUUID() -> [UUID: String] {
        var images: [UUID: String] = [:]
        for index in 0..<_dyld_image_count() {
            guard let header = _dyld_get_image_header(index), let name = _dyld_get_image_name(index),
                let uuid = uuid(of: header)
            else { continue }
            images[uuid] = String(cString: name)
        }
        return images
    }

    private static func uuid(of header: UnsafePointer<mach_header>) -> UUID? {
        guard header.pointee.magic == MH_MAGIC_64 else { return nil }
        var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let load = command.loadUnaligned(as: load_command.self)
            if load.cmd == LC_UUID {
                return UUID(uuid: command.loadUnaligned(as: uuid_command.self).uuid)
            }
            command = command.advanced(by: Int(load.cmdsize))
        }
        return nil
    }
}
