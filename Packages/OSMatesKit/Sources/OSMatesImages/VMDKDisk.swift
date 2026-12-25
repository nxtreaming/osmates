import Foundation
import OSMatesDomain

// A VMDK disk and the delta disks below it, from the top the person chose to the base: each layer's extents end to
// end, and a sparse grain that is not allocated read through to the layer below (ADR-0117).
final class VMDKDisk: VirtualDisk {
    enum Extent {
        case sparse(VMDKSparseExtent)
        // A FLAT or VMFS extent: its file and the byte its data starts at.
        case flat(ImageInput, offset: UInt64)
        case zero
    }

    struct Layer {
        var descriptor: VMDKDescriptor
        // Each extent's first guest byte and the extent, in order.
        var extents: [(start: UInt64, end: UInt64, extent: Extent)]
        var size: UInt64
    }

    static let deepestChain = 32

    // Top first.
    let layers: [Layer]
    let size: UInt64
    // The sparse extent each layer read last, the only one of it that keeps tables and a grain.
    private var current: [VMDKSparseExtent?]

    var format: ImportFormat { layers[0].descriptor.format }
    var snapshotsBelow: Int { layers.count - 1 }
    var encrypted: Bool { layers.contains { $0.descriptor.encrypted } }
    var sparseOnly: Bool {
        layers.allSatisfy { layer in
            layer.extents.allSatisfy { if case .flat = $0.extent { false } else { true } }
        }
    }

    // A sparse extent whose header says its app did not close it.
    var openExtent: String? {
        for layer in layers {
            for (_, _, extent) in layer.extents {
                if case .sparse(let sparse) = extent, sparse.header.uncleanShutdown { return sparse.name }
            }
        }
        return nil
    }

    init(top: String, files: NamedFiles) throws(ImportProblem) {
        var layers: [Layer] = []
        var seen: Set<String> = []
        var name = top
        while true {
            guard seen.insert(name).inserted, layers.count < Self.deepestChain else { throw .malformed(.chain) }
            let layer = try Self.open(name, files: files)
            layers.append(layer)
            guard layer.descriptor.parentCID != VMDKDescriptor.noParent else { break }
            guard let hint = layer.descriptor.parentHint else { throw .malformed(.chain) }
            let parent = try Self.parent(hint, of: name, cid: layer.descriptor.parentCID, files: files)
            name = parent
        }
        for (child, parent) in zip(layers, layers.dropFirst()) where parent.descriptor.cid != child.descriptor.parentCID
        {
            throw .malformed(.chain)
        }
        self.layers = layers
        current = Array(repeating: nil, count: layers.count)
        size = layers[0].size
    }

    // A hint relative to its child, an absolute path inside the chosen folder, or one outside whose last component is
    // a handed file with the CID the child names.
    private static func parent(_ hint: String, of child: String, cid: UInt32, files: NamedFiles)
        throws(ImportProblem) -> String
    {
        if let name = files.resolve(hint, from: child) {
            guard files.has(name) else { throw .missingFile(name) }
            return name
        }
        let last = (hint as NSString).lastPathComponent
        let candidates = files.entries.filter { ($0 as NSString).lastPathComponent == last && files.has($0) }
        for candidate in candidates {
            if let layer = try? open(candidate, files: files), layer.descriptor.cid == cid {
                return candidate
            }
        }
        throw .outsideFolder(file: last)
    }

    private static func open(_ name: String, files: NamedFiles) throws(ImportProblem) -> Layer {
        guard let input = files.input(name) else { throw .missingFile(name) }
        let head: Data
        do {
            head = try input.read(at: 0, count: 4)
        } catch {
            throw .malformed(.vmdkHeader)
        }
        let descriptor: VMDKDescriptor
        var own: VMDKSparseExtent?
        if VMDKSparseExtent.isSparse(head) {
            let sparse = try VMDKSparseExtent(input, name: name)
            guard files.holds(tableBytes: sparse.tableBytes) else { throw .malformed(.grainTable) }
            own = sparse
            if let text = try sparse.descriptor() {
                descriptor = try VMDKDescriptor(text)
            } else {
                // A bare sparse extent, as QEMU opens one: a disk of its capacity.
                descriptor = try VMDKDescriptor(
                    Data(
                        "createType=\"monolithicSparse\"\nRW \(sparse.header.capacity) SPARSE \"\((name as NSString).lastPathComponent)\"\n"
                            .utf8))
            }
        } else {
            guard input.size <= UInt64(VMDKDescriptor.largestDescriptor) else { throw .malformed(.vmdkDescriptor) }
            let text: Data
            do {
                text = try input.read(at: 0, count: Int(input.size))
            } catch {
                throw .malformed(.vmdkDescriptor)
            }
            guard VMDKDescriptor.isDescriptor(text) else { throw .malformed(.vmdkDescriptor) }
            descriptor = try VMDKDescriptor(text)
        }
        var extents: [(start: UInt64, end: UInt64, extent: Extent)] = []
        var start: UInt64 = 0
        for item in descriptor.extents {
            let end = start + item.sectors * 512
            switch item.type {
            case .zero:
                extents.append((start, end, .zero))
            case .sparse:
                guard let file = item.file, let resolved = files.resolve(file, from: name) else {
                    throw .missingFile(item.file ?? name)
                }
                let sparse: VMDKSparseExtent
                if resolved == name, let own {
                    sparse = own
                } else {
                    guard let extentInput = files.input(resolved) else { throw .missingFile(resolved) }
                    sparse = try VMDKSparseExtent(extentInput, name: resolved)
                    guard files.holds(tableBytes: sparse.tableBytes) else { throw .malformed(.grainTable) }
                }
                guard sparse.header.capacity == item.sectors else { throw .malformed(.extentSizes) }
                extents.append((start, end, .sparse(sparse)))
            case .flat, .vmfs:
                guard let file = item.file, let resolved = files.resolve(file, from: name) else {
                    throw .missingFile(item.file ?? name)
                }
                guard let extentInput = files.input(resolved) else { throw .missingFile(resolved) }
                let (offset, overflow) = item.offset.multipliedReportingOverflow(by: 512)
                guard !overflow, !offset.addingReportingOverflow(end - start).overflow else {
                    throw .malformed(.extentSizes)
                }
                extents.append((start, end, .flat(extentInput, offset: offset)))
            }
            start = end
        }
        return Layer(descriptor: descriptor, extents: extents, size: start)
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        try read(layer: 0, at: offset, count: count)
    }

    private func read(layer index: Int, at offset: UInt64, count: Int) throws(ImportProblem) -> Data {
        guard index < layers.count, count > 0 else { return Data(count: max(count, 0)) }
        let layer = layers[index]
        var result = Data(capacity: count)
        var position = offset
        let end = offset + UInt64(count)
        while position < end {
            guard position < layer.size, let found = Self.extent(at: position, in: layer) else {
                result.append(Data(count: Int(end - position)))
                break
            }
            let (start, extentEnd, extent) = layer.extents[found]
            var stop = min(end, extentEnd)
            switch extent {
            case .zero:
                result.append(Data(count: Int(stop - position)))
            case .flat(let input, let base):
                let length = Int(stop - position)
                var bytes: Data
                do {
                    bytes = try input.read(at: base + (position - start), count: length)
                } catch {
                    throw .malformed(.extentSizes)
                }
                if bytes.count < length {
                    bytes.append(Data(count: length - bytes.count))
                }
                result.append(bytes)
            case .sparse(let sparse):
                use(sparse, layer: index)
                let grainBytes = UInt64(sparse.header.grainBytes)
                let inExtent = position - start
                let grainStart = inExtent / grainBytes * grainBytes
                stop = min(stop, start + grainStart + grainBytes)
                switch try sparse.grain(at: inExtent / 512) {
                case .unallocated:
                    result.append(try read(layer: index + 1, at: position, count: Int(stop - position)))
                case .zeros:
                    result.append(Data(count: Int(stop - position)))
                case .data(let sector):
                    let grain = try sparse.grainData(at: sector, firstSector: grainStart / 512)
                    let from = Int(inExtent - grainStart)
                    result.append(grain[from..<from + Int(stop - position)])
                }
            }
            position = stop
        }
        return result
    }

    private func use(_ sparse: VMDKSparseExtent, layer: Int) {
        guard current[layer] !== sparse else { return }
        current[layer]?.forget()
        current[layer] = sparse
    }

    private static func extent(at position: UInt64, in layer: Layer) -> Int? {
        var low = 0
        var high = layer.extents.count - 1
        while low <= high {
            let middle = (low + high) / 2
            let item = layer.extents[middle]
            if position < item.start {
                high = middle - 1
            } else if position >= item.end {
                low = middle + 1
            } else {
                return middle
            }
        }
        return nil
    }

    func forEachAllocatedRange(_ body: (Range<UInt64>) throws -> Void) throws {
        try Ranges.union(of: layers.count, next: nextAllocated, body: body)
    }

    // A layer's first range that ends after `offset`, within one extent.
    private func nextAllocated(layer index: Int, from offset: UInt64) throws(ImportProblem) -> Range<UInt64>? {
        let layer = layers[index]
        guard offset < size, let first = Self.extent(at: offset, in: layer) else { return nil }
        for (start, end, extent) in layer.extents[first...] {
            let inside = max(offset, start) - start
            var found: Range<UInt64>?
            switch extent {
            case .zero:
                break
            case .sparse(let sparse):
                use(sparse, layer: index)
                found = try sparse.nextAllocated(from: inside / 512).map { $0.lowerBound * 512..<$0.upperBound * 512 }
            case .flat(let input, let base):
                if let data = input.nextExtent(from: base + inside), data.lowerBound - base < end - start {
                    found = data.lowerBound - base..<min(data.upperBound - base, end - start)
                }
            }
            if let found {
                guard start + found.lowerBound < size else { return nil }
                return start + found.lowerBound..<min(start + found.upperBound, size)
            }
        }
        return nil
    }
}
