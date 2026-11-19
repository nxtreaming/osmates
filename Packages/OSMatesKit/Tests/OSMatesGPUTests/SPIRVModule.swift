// By hand, as no GLSL compiler states a float control the device does not offer.
struct SPIRVModule {
    enum Op: UInt32 {
        case `extension` = 10
        case memoryModel = 14
        case entryPoint = 15
        case executionMode = 16
        case capability = 17
        case typeVoid = 19
        case typeInt = 21
        case typeFloat = 22
        case typeVector = 23
        case typeRuntimeArray = 29
        case typeStruct = 30
        case typePointer = 32
        case typeFunction = 33
        case constant = 43
        case function = 54
        case functionEnd = 56
        case variable = 59
        case load = 61
        case store = 62
        case accessChain = 65
        case decorate = 71
        case memberDecorate = 72
        case compositeConstruct = 80
        case convertSToF = 111
        case iAdd = 128
        case fSub = 131
        case fMul = 133
        case shiftLeftLogical = 196
        case bitwiseAnd = 199
        case label = 248
        case `return` = 253
    }

    enum Capability {
        static let shader: UInt32 = 1
        static let denormFlushToZero: UInt32 = 4465
    }

    enum ExecutionModel {
        static let vertex: UInt32 = 0
        static let fragment: UInt32 = 4
        static let glCompute: UInt32 = 5
    }

    enum ExecutionMode {
        static let originUpperLeft: UInt32 = 7
        static let localSize: UInt32 = 17
        static let denormFlushToZero: UInt32 = 4460
    }

    enum Decoration {
        static let block: UInt32 = 2
        static let arrayStride: UInt32 = 6
        static let builtIn: UInt32 = 11
        static let location: UInt32 = 30
        static let binding: UInt32 = 33
        static let descriptorSet: UInt32 = 34
        static let offset: UInt32 = 35
    }

    enum BuiltIn {
        static let position: UInt32 = 0
        static let localInvocationIndex: UInt32 = 29
        static let vertexIndex: UInt32 = 42
    }

    enum StorageClass {
        static let input: UInt32 = 1
        static let output: UInt32 = 3
        static let pushConstant: UInt32 = 9
        static let storageBuffer: UInt32 = 12
    }

    // Magic, version 1.3, generator, bound and schema.
    private(set) var words: [UInt32] = [0x0723_0203, 0x0001_0300, 0, 1, 0]

    mutating func id() -> UInt32 {
        defer { words[3] += 1 }
        return words[3]
    }

    mutating func op(_ code: Op, _ operands: UInt32...) {
        op(code, operands)
    }

    mutating func op(_ code: Op, _ operands: [UInt32]) {
        words.append(UInt32(operands.count + 1) << 16 | code.rawValue)
        words += operands
    }

    static func literal(_ text: String) -> [UInt32] {
        var bytes = Array(text.utf8) + [0]
        while bytes.count % 4 != 0 { bytes.append(0) }
        return stride(from: 0, to: bytes.count, by: 4).map { index in
            bytes[index..<index + 4].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * $1.offset) }
        }
    }
}

extension SPIRVModule {
    // NIR turns x * 1.0 into fcanonicalize and keeps it only where the shader asks to flush 32-bit denormals.
    static func multipliesByOne(flushingDenormals: Bool) -> [UInt32] {
        var m = SPIRVModule()
        let main = m.id()
        let index = m.id()
        let values = m.id()
        let block = m.id()
        let array = m.id()
        let void = m.id()
        let function = m.id()
        let uint = m.id()
        let float = m.id()
        let blockPointer = m.id()
        let indexPointer = m.id()
        let floatPointer = m.id()
        let zero = m.id()
        let eight = m.id()
        let one = m.id()
        let entry = m.id()
        let i = m.id()
        let source = m.id()
        let x = m.id()
        let y = m.id()
        let j = m.id()
        let destination = m.id()

        m.op(.capability, Capability.shader)
        if flushingDenormals {
            m.op(.capability, Capability.denormFlushToZero)
            m.op(.extension, literal("SPV_KHR_float_controls"))
        }
        m.op(.memoryModel, 0, 1)
        m.op(.entryPoint, [ExecutionModel.glCompute, main] + literal("main") + [index])
        m.op(.executionMode, main, ExecutionMode.localSize, 8, 1, 1)
        if flushingDenormals {
            m.op(.executionMode, main, ExecutionMode.denormFlushToZero, 32)
        }
        m.op(.decorate, index, Decoration.builtIn, BuiltIn.localInvocationIndex)
        m.op(.decorate, array, Decoration.arrayStride, 4)
        m.op(.memberDecorate, block, 0, Decoration.offset, 0)
        m.op(.decorate, block, Decoration.block)
        m.op(.decorate, values, Decoration.descriptorSet, 0)
        m.op(.decorate, values, Decoration.binding, 0)
        m.op(.typeVoid, void)
        m.op(.typeFunction, function, void)
        m.op(.typeInt, uint, 32, 0)
        m.op(.typeFloat, float, 32)
        m.op(.typeRuntimeArray, array, float)
        m.op(.typeStruct, block, array)
        m.op(.typePointer, blockPointer, StorageClass.storageBuffer, block)
        m.op(.variable, blockPointer, values, StorageClass.storageBuffer)
        m.op(.typePointer, indexPointer, StorageClass.input, uint)
        m.op(.variable, indexPointer, index, StorageClass.input)
        m.op(.typePointer, floatPointer, StorageClass.storageBuffer, float)
        m.op(.constant, uint, zero, 0)
        m.op(.constant, uint, eight, 8)
        m.op(.constant, float, one, Float(1).bitPattern)
        m.op(.function, void, main, 0, function)
        m.op(.label, entry)
        m.op(.load, uint, i, index)
        m.op(.accessChain, floatPointer, source, values, zero, i)
        m.op(.load, float, x, source)
        m.op(.fMul, float, y, x, one)
        m.op(.iAdd, uint, j, i, eight)
        m.op(.accessChain, floatPointer, destination, values, zero, j)
        m.op(.store, destination, y)
        m.op(.return)
        m.op(.functionEnd)
        return m.words
    }

    // A triangle over the whole viewport: (-1, -1), (3, -1) and (-1, 3) from the vertex index.
    static func coversTheViewport() -> [UInt32] {
        var m = SPIRVModule()
        let main = m.id()
        let vertexIndex = m.id()
        let position = m.id()
        let void = m.id()
        let function = m.id()
        let int = m.id()
        let float = m.id()
        let vec4 = m.id()
        let inputInt = m.id()
        let outputVec4 = m.id()
        let oneInt = m.id()
        let twoInt = m.id()
        let zero = m.id()
        let one = m.id()
        let entry = m.id()
        let i = m.id()
        let xBit = m.id()
        let xScaled = m.id()
        let xFloat = m.id()
        let x = m.id()
        let yBit = m.id()
        let yScaled = m.id()
        let yFloat = m.id()
        let y = m.id()
        let corner = m.id()

        m.op(.capability, Capability.shader)
        m.op(.memoryModel, 0, 1)
        m.op(.entryPoint, [ExecutionModel.vertex, main] + literal("main") + [vertexIndex, position])
        m.op(.decorate, vertexIndex, Decoration.builtIn, BuiltIn.vertexIndex)
        m.op(.decorate, position, Decoration.builtIn, BuiltIn.position)
        m.op(.typeVoid, void)
        m.op(.typeFunction, function, void)
        m.op(.typeInt, int, 32, 1)
        m.op(.typeFloat, float, 32)
        m.op(.typeVector, vec4, float, 4)
        m.op(.typePointer, inputInt, StorageClass.input, int)
        m.op(.variable, inputInt, vertexIndex, StorageClass.input)
        m.op(.typePointer, outputVec4, StorageClass.output, vec4)
        m.op(.variable, outputVec4, position, StorageClass.output)
        m.op(.constant, int, oneInt, 1)
        m.op(.constant, int, twoInt, 2)
        m.op(.constant, float, zero, 0)
        m.op(.constant, float, one, Float(1).bitPattern)
        m.op(.function, void, main, 0, function)
        m.op(.label, entry)
        m.op(.load, int, i, vertexIndex)
        m.op(.bitwiseAnd, int, xBit, i, oneInt)
        m.op(.shiftLeftLogical, int, xScaled, xBit, twoInt)
        m.op(.convertSToF, float, xFloat, xScaled)
        m.op(.fSub, float, x, xFloat, one)
        m.op(.bitwiseAnd, int, yBit, i, twoInt)
        m.op(.shiftLeftLogical, int, yScaled, yBit, oneInt)
        m.op(.convertSToF, float, yFloat, yScaled)
        m.op(.fSub, float, y, yFloat, one)
        m.op(.compositeConstruct, vec4, corner, x, y, zero, one)
        m.op(.store, position, corner)
        m.op(.return)
        m.op(.functionEnd)
        return m.words
    }

    static func fillsWithThePushedColor() -> [UInt32] {
        var m = SPIRVModule()
        let main = m.id()
        let color = m.id()
        let fill = m.id()
        let block = m.id()
        let void = m.id()
        let function = m.id()
        let int = m.id()
        let float = m.id()
        let vec4 = m.id()
        let blockPointer = m.id()
        let vec4Pointer = m.id()
        let outputVec4 = m.id()
        let zero = m.id()
        let entry = m.id()
        let pushed = m.id()
        let value = m.id()

        m.op(.capability, Capability.shader)
        m.op(.memoryModel, 0, 1)
        m.op(.entryPoint, [ExecutionModel.fragment, main] + literal("main") + [color])
        m.op(.executionMode, main, ExecutionMode.originUpperLeft)
        m.op(.decorate, color, Decoration.location, 0)
        m.op(.memberDecorate, block, 0, Decoration.offset, 0)
        m.op(.decorate, block, Decoration.block)
        m.op(.typeVoid, void)
        m.op(.typeFunction, function, void)
        m.op(.typeInt, int, 32, 1)
        m.op(.typeFloat, float, 32)
        m.op(.typeVector, vec4, float, 4)
        m.op(.typeStruct, block, vec4)
        m.op(.typePointer, blockPointer, StorageClass.pushConstant, block)
        m.op(.variable, blockPointer, fill, StorageClass.pushConstant)
        m.op(.typePointer, vec4Pointer, StorageClass.pushConstant, vec4)
        m.op(.typePointer, outputVec4, StorageClass.output, vec4)
        m.op(.variable, outputVec4, color, StorageClass.output)
        m.op(.constant, int, zero, 0)
        m.op(.function, void, main, 0, function)
        m.op(.label, entry)
        m.op(.accessChain, vec4Pointer, pushed, fill, zero)
        m.op(.load, vec4, value, pushed)
        m.op(.store, color, value)
        m.op(.return)
        m.op(.functionEnd)
        return m.words
    }
}
