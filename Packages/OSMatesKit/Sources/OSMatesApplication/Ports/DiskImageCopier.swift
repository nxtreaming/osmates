import Foundation
import OSMatesDomain

// Blocking calls, for off the main actor and the cooperative pool (ADR-0053).
public protocol DiskImageCopier: Sendable {
    // Fails at once where the volume cannot clone; returns how long giving the copy its own data took.
    func clone(_ file: URL, to copy: URL) throws -> Duration
    // Nil when the file shares its data with no full clone.
    func separate(_ file: URL) throws -> Duration?
}

// Not .global(), which starts nothing while every cooperative thread is busy.
private let separation = DispatchQueue(label: "com.osmates.disk-images.separation", qos: .userInitiated)

extension DiskImageCopier {
    // Each writable disk, before the guest runs; one that fails is left to pay on its first write.
    @discardableResult
    public func separateDisks(of spec: VirtualMachineSpec) async -> [(image: URL, outcome: Result<Duration, any Error>)]
    {
        let images = spec.disks.filter { $0.media == .disk && !$0.readOnly }.map(\.image)
        return await withCheckedContinuation { continuation in
            separation.async {
                continuation.resume(
                    returning: images.compactMap { image in
                        do {
                            return try separate(image).map { (image, .success($0)) }
                        } catch {
                            return (image, .failure(error))
                        }
                    })
            }
        }
    }
}
