import Foundation

// What a context's command streams have vrend hold, walked as vrend_decode.c runs them (virgl_protocol.h).
final class VirglHoldings {
    struct Totals: Equatable, Sendable {
        // GL contexts: the context's own and each sub-context its streams made.
        var subContexts = 0
        // Objects and the streamout bindings vrend caches beside them.
        var objects = 0
        // Shader text, of each live shader and of each long shader still arriving.
        var shaderBytes = 0

        static func + (lhs: Totals, rhs: Totals) -> Totals {
            Totals(
                subContexts: lhs.subContexts + rhs.subContexts, objects: lhs.objects + rhs.objects,
                shaderBytes: lhs.shaderBytes + rhs.shaderBytes)
        }

        static func - (lhs: Totals, rhs: Totals) -> Totals {
            Totals(
                subContexts: lhs.subContexts - rhs.subContexts, objects: lhs.objects - rhs.objects,
                shaderBytes: lhs.shaderBytes - rhs.shaderBytes)
        }
    }

    enum Refusal: Error, Equatable, CustomStringConvertible {
        case shaderTooLong
        case over(String)

        var description: String {
            switch self {
            case .shaderTooLong: "a shader longer than Mesa writes"
            case .over(let limit): "over its limit of \(limit)"
            }
        }
    }

    enum Command {
        static let createObject: UInt32 = 1
        static let destroyObject: UInt32 = 3
        static let setStreamoutTargets: UInt32 = 25
        static let setSubContext: UInt32 = 28
        static let createSubContext: UInt32 = 29
        static let destroySubContext: UInt32 = 30
    }

    static let shaderObject: UInt32 = 4
    static let computeShader: UInt32 = 5
    static let shaderTypes: UInt32 = 6
    static let continuation: UInt32 = 1 << 31
    // PIPE_MAX_SO_OUTPUTS, and the handles VIRGL_CCMD_SET_STREAMOUT_TARGETS reads at most.
    static let largestOutputs = 64
    static let largestBinding = 16

    private struct LongShader {
        var handle: UInt32
        var total: Int
        var received: Int
    }

    private struct SubContext {
        // Each object's shader bytes, 0 for one of another type.
        var objects: [UInt32: Int] = [:]
        var bindings: Set<[UInt32]> = []
        var bindingsByHandle: [UInt32: Set<[UInt32]>] = [:]
        var longShaders: [UInt32: LongShader] = [:]
    }

    private var subContexts: [UInt32: SubContext] = [0: SubContext()]
    private var current: UInt32 = 0
    private(set) var totals = Totals(subContexts: 1)

    // A refusal changes nothing; success gives the most a run stopped partway can leave: all the stream made.
    func take(_ stream: UnsafeRawBufferPointer, others: Totals, limits: GPULimits) -> Result<Totals, Refusal> {
        let before = totals
        var made = Totals()
        let count = stream.count / 4
        func word(_ index: Int) -> UInt32 {
            UInt32(littleEndian: stream.load(fromByteOffset: index * 4, as: UInt32.self))
        }
        // Only what grows is refused, so a context over its limits still draws.
        func over(_ last: Totals) -> Refusal? {
            let all = others + totals
            if totals.subContexts > last.subContexts, all.subContexts > limits.subContexts {
                return .over("GL contexts")
            }
            if totals.objects > last.objects, all.objects > limits.objects { return .over("objects") }
            if totals.shaderBytes > last.shaderBytes, all.shaderBytes > limits.shaderBytes {
                return .over("shader text")
            }
            return nil
        }
        var offset = 0
        while offset < count {
            let last = totals
            let header = word(offset)
            let length = Int(header >> 16)
            // vrend stops at a command that runs past the stream.
            guard offset + length + 1 <= count else { break }
            func field(_ index: Int) -> UInt32 { word(offset + index) }
            switch header & 0xFF {
            case Command.createObject where length >= 1 && field(1) != 0:
                let handle = field(1)
                if (header >> 8) & 0xFF == Self.shaderObject {
                    switch shader(length: length, field, limits: limits) {
                    case .failure(let refusal): return refuse(refusal, keeping: before)
                    case .success(let charge?):
                        made.objects += 1
                        made.shaderBytes += charge.object + charge.longShader
                    case .success(nil): break
                    }
                } else {
                    insert(handle, charge: 0)
                    made.objects += 1
                }
            case Command.destroyObject where length == 1:
                remove(field(1))
            case Command.setStreamoutTargets where (2...Self.largestBinding + 1).contains(length):
                let binding = (2...length).map(field)
                if bind(binding) {
                    made.objects += 1
                }
            case Command.setSubContext where length == 1:
                if subContexts[field(1)] != nil {
                    current = field(1)
                }
            case Command.createSubContext where length == 1 && subContexts[field(1)] == nil:
                subContexts[field(1)] = SubContext()
                current = field(1)
                totals.subContexts += 1
                made.subContexts += 1
            case Command.destroySubContext where length == 1 && field(1) != 0:
                destroySubContext(field(1))
            default:
                break
            }
            if let refusal = over(last) {
                return refuse(refusal, keeping: before)
            }
            offset += length + 1
        }
        return .success(before + made)
    }

    // A context the device gave up on keeps only its totals, which it lets go of when the guest destroys it.
    func freeze(at totals: Totals) {
        subContexts = [:]
        self.totals = totals
    }

    private func refuse(_ refusal: Refusal, keeping before: Totals) -> Result<Totals, Refusal> {
        freeze(at: before)
        return .failure(refusal)
    }

    // VIRGL_OBJ_SHADER: a new shader charges its whole declared text, and a long one that much again while it arrives.
    private func shader(length: Int, _ field: (Int) -> UInt32, limits: GPULimits)
        -> Result<(object: Int, longShader: Int)?, Refusal>
    {
        guard length >= 5, field(2) < Self.shaderTypes else { return .success(nil) }
        let handle = field(1)
        let type = field(2)
        let offset = field(3)
        guard Int(field(4)) <= GPULimits.largestShaderTokens else { return .failure(.shaderTooLong) }
        let outputs = type == Self.computeShader ? 0 : Int(field(5))
        guard outputs <= Self.largestOutputs, length >= 5 + (outputs > 0 ? 2 * outputs + 4 : 0) else {
            return .success(nil)
        }
        let packet = (length - 5 - (outputs > 0 ? 4 + 2 * outputs : 0)) * 4
        guard offset & Self.continuation == 0 else {
            guard var long = subContexts[current]?.longShaders[type], long.handle == handle,
                Int(offset & ~Self.continuation) == long.received, long.total - long.received >= packet
            else { return .success(nil) }
            long.received += packet
            if long.received == long.total {
                subContexts[current]?.longShaders[type] = nil
                totals.shaderBytes -= long.total
            } else {
                subContexts[current]?.longShaders[type] = long
            }
            return .success(nil)
        }
        let total = (Int(offset) + 3) / 4 * 4
        guard total <= GPULimits.largestShaderBytes else { return .failure(.shaderTooLong) }
        guard subContexts[current]?.longShaders[type] == nil, total >= packet else { return .success(nil) }
        insert(handle, charge: total)
        guard total > packet else { return .success((total, 0)) }
        subContexts[current]?.longShaders[type] = LongShader(handle: handle, total: total, received: packet)
        totals.shaderBytes += total
        return .success((total, total))
    }

    // A handle in use already is replaced, as vrend's object table frees the old one.
    private func insert(_ handle: UInt32, charge: Int) {
        if let old = subContexts[current]?.objects.updateValue(charge, forKey: handle) {
            totals.shaderBytes -= old
        } else {
            totals.objects += 1
        }
        totals.shaderBytes += charge
        unbind(handle)
    }

    private func remove(_ handle: UInt32) {
        guard let old = subContexts[current]?.objects.removeValue(forKey: handle) else { return }
        totals.objects -= 1
        totals.shaderBytes -= old
        unbind(handle)
    }

    // A set of streamout targets vrend has not seen gets a transform feedback object, kept until a target in it goes.
    private func bind(_ binding: [UInt32]) -> Bool {
        guard subContexts[current]?.bindings.insert(binding).inserted == true else { return false }
        for handle in Set(binding) where handle != 0 {
            subContexts[current]?.bindingsByHandle[handle, default: []].insert(binding)
        }
        totals.objects += 1
        return true
    }

    private func unbind(_ handle: UInt32) {
        guard let bindings = subContexts[current]?.bindingsByHandle.removeValue(forKey: handle) else { return }
        for binding in bindings where subContexts[current]?.bindings.remove(binding) != nil {
            totals.objects -= 1
            for other in Set(binding) where other != 0 && other != handle {
                subContexts[current]?.bindingsByHandle[other]?.remove(binding)
            }
        }
    }

    private func destroySubContext(_ id: UInt32) {
        guard let sub = subContexts.removeValue(forKey: id) else { return }
        totals.subContexts -= 1
        totals.objects -= sub.objects.count + sub.bindings.count
        totals.shaderBytes -= sub.objects.values.reduce(0, +) + sub.longShaders.values.reduce(0) { $0 + $1.total }
        if current == id {
            current = 0
        }
    }
}

extension GPUCounters {
    var holdings: VirglHoldings.Totals {
        get { VirglHoldings.Totals(subContexts: subContexts, objects: objects, shaderBytes: shaderBytes) }
        set {
            subContexts = newValue.subContexts
            objects = newValue.objects
            shaderBytes = newValue.shaderBytes
        }
    }
}
