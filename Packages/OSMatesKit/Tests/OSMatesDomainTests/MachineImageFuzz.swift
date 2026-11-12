import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// A registry's manifest and config, as a pull checks them before it writes anything (ADR-0186). The config's
// descriptor is set to the config's bytes, so that inputs reach the checks past the digest's.
enum MachineImageFuzz {
    static let target = FuzzTarget(
        name: "machine-image", maximumSize: 65536,
        tokens: [
            MachineImageFormat.artifactType, MachineImageFormat.configMediaType, MachineImageFormat.chunkMediaType,
            MachineImageFormat.titleAnnotation, MachineImageFormat.offsetAnnotation, "disk.img", "disk-2.img",
            "nvram.bin", "tpm/tpm2-00.permall", "\"size\":", "\"chunkSize\":", "sha256:", "\"layers\":[",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let manifestBytes = input.bytes(upTo: Int(UInt16.max))
        let config = Data(input.rest())
        guard var manifest = try? OCIManifest.decode(Data(manifestBytes)) else { return }
        manifest.config.digest = OCIDigest.of(config)
        manifest.config.size = UInt64(config.count)
        guard let layout = try? MachineImageLayout(manifest: manifest, config: config, reference: "fuzz") else {
            return
        }
        let sizes = Dictionary(uniqueKeysWithValues: layout.config.files.map { ($0.path, $0.size) })
        var seen: Set<String> = []
        for chunk in layout.chunks {
            guard let size = sizes[chunk.path], MachineImageFormat.largestSize(of: chunk.path) != nil,
                chunk.length > 0, chunk.offset < size, chunk.length <= size - chunk.offset,
                seen.insert("\(chunk.path)@\(chunk.offset)").inserted
            else { fatalError("machine-image: a range that is not one of its file's") }
        }
    }

    static var seeds: [FuzzSeed] {
        var generator = Fixed()
        let machine = MachineConfiguration(
            id: VirtualMachineID(UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))),
            name: "base", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered(using: &generator)),
            account: GuestAccount(user: "dat"), createdAt: Date(timeIntervalSince1970: 1_790_000_000),
            templateSince: Date(timeIntervalSince1970: 1_790_000_000))
        let files = [
            MachineImageFile(path: "disk.img", size: 8 << 30), MachineImageFile(path: "nvram.bin", size: 3 << 20),
            MachineImageFile(path: "tpm/tpm2-00.permall", size: 9),
        ]
        let chunks = [
            MachineImageChunk(path: "disk.img", offset: 0, length: 1 << 20, digest: OCIDigest.of(Data([1]))),
            MachineImageChunk(path: "disk.img", offset: 5 << 30, length: 1 << 20, digest: OCIDigest.of(Data([2]))),
            MachineImageChunk(path: "tpm/tpm2-00.permall", offset: 0, length: 9, digest: OCIDigest.of(Data([3]))),
        ]
        func seed(_ label: String, _ config: MachineImageConfig, _ chunks: [MachineImageChunk]) -> FuzzSeed {
            let data = (try? config.encoded()) ?? Data()
            let layout = MachineImageLayout(config: config, chunks: chunks)
            let manifest = layout.manifest(
                config: OCIDescriptor(
                    mediaType: MachineImageFormat.configMediaType, digest: OCIDigest.of(data), size: UInt64(data.count)),
                created: Date(timeIntervalSince1970: 1_790_000_000))
            var program = FuzzProgram()
            program.bytes(Array((try? manifest.encoded()) ?? Data()))
            program.rest(Array(data))
            return FuzzSeed(label, program.bytes)
        }
        return [
            seed("linux", MachineImageConfig(machine: machine.forImage(), files: files, chunkSize: 1 << 20), chunks),
            seed("empty", MachineImageConfig(machine: machine.forImage(), files: [files[0]]), []),
        ]
    }

    // Every draw the same byte, so the seeds stay as they are.
    struct Fixed: RandomNumberGenerator {
        mutating func next() -> UInt64 { 0x0202_0202_0202_0202 }
    }
}
