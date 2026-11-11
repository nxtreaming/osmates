import Foundation

// Why a view of a machine shows no live picture, or could not open: a code, never the guest's text (ADR-0174).
public enum RemoteViewReason: String, Codable, Hashable, Sendable, CaseIterable {
    // Opening refuses with these three.
    case notRunning, noDisplay, tooManyViews
    // The worker's, while the guest's agent can't capture yet.
    case agentNotUp, agentTooOld
    // A source in the guest says these in `held`.
    case displayAsleep, captureSuspended, screenRecordingNotAllowed, screenRecordingToConfirm, loginWindow, locked
    case loginScreen, nobodySignedIn, sessionInactive, noPortal, portalTooOld, noPipeWire, consent, consentRefused
    case installingHelper, helperInstallFailed, unsupportedFormat, displayTooLarge, captureFailed, waylandUnsupported

    // One byte on the capture connection and on the view's wire; the guest's agent keeps the same table.
    public var code: UInt8 {
        switch self {
        case .displayAsleep: 1
        case .captureSuspended: 2
        case .screenRecordingNotAllowed: 3
        case .screenRecordingToConfirm: 4
        case .loginWindow: 5
        case .locked: 6
        case .loginScreen: 7
        case .nobodySignedIn: 8
        case .sessionInactive: 9
        case .noPortal: 10
        case .portalTooOld: 11
        case .noPipeWire: 12
        case .consent: 13
        case .consentRefused: 14
        case .installingHelper: 15
        case .helperInstallFailed: 16
        case .unsupportedFormat: 17
        case .displayTooLarge: 18
        case .captureFailed: 19
        case .noDisplay: 20
        case .waylandUnsupported: 21
        case .notRunning: 64
        case .agentNotUp: 65
        case .agentTooOld: 66
        case .tooManyViews: 67
        }
    }

    public init?(code: UInt8) {
        guard let reason = Self.allCases.first(where: { $0.code == code }) else { return nil }
        self = reason
    }

    // What a guest may say; the others are the host's own.
    public var isGuests: Bool { code < 64 }

    // A view held for it resumes by itself, or once the person acts in the guest; the others need a change there.
    public var isTemporary: Bool {
        switch self {
        case .notRunning, .tooManyViews, .agentNotUp, .agentTooOld, .displayAsleep, .captureSuspended,
            .screenRecordingNotAllowed,
            .screenRecordingToConfirm, .loginWindow, .locked, .loginScreen, .nobodySignedIn, .sessionInactive, .consent,
            .installingHelper, .captureFailed:
            true
        case .noDisplay, .noPortal, .portalTooOld, .noPipeWire, .consentRefused, .helperInstallFailed,
            .unsupportedFormat, .displayTooLarge, .waylandUnsupported:
            false
        }
    }
}

// Why a view ended, on the wire and in the trail.
public enum RemoteViewEnd: String, Codable, Hashable, Sendable, CaseIterable {
    // The viewer closed it.
    case closed
    case machineStopped
    // The viewer sent input past the worker's bounds.
    case inputOverflow
    // Input waited past its 10 seconds, on either Mac.
    case inputStalled
    // A message the view's protocol doesn't take.
    case malformed
    // The viewing Mac is no longer paired.
    case notAllowed

    public var code: UInt8 {
        switch self {
        case .closed: 1
        case .machineStopped: 2
        case .inputOverflow: 3
        case .inputStalled: 4
        case .malformed: 5
        case .notAllowed: 6
        }
    }

    public init?(code: UInt8) {
        guard let end = Self.allCases.first(where: { $0.code == code }) else { return nil }
        self = end
    }
}

// A size in pixels a view names: a display's, a guest's mode or an encoded stream's.
public struct ViewPixels: Codable, Hashable, Sendable, CustomStringConvertible {
    public var width: Int
    public var height: Int

    public static let sides = 64...8192

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var isWithinBounds: Bool { Self.sides.contains(width) && Self.sides.contains(height) }
    public var count: Int { width * height }
    public var description: String { "\(width) x \(height)" }
}

// A point in the display's pixels, named by the epoch whose frame it was made on (ADR-0108).
public struct ViewPoint: Codable, Hashable, Sendable {
    public var epoch: DisplayEpoch
    public var x: Int
    public var y: Int

    public static let coordinates = 0..<8192

    public init(epoch: DisplayEpoch, x: Int, y: Int) {
        self.epoch = epoch
        self.x = x
        self.y = y
    }

    public var displayPoint: DisplayPoint { DisplayPoint(x: x, y: y) }
}

// The person's input from a view. Keys are by place, as the machine's window sends them; only text is typed.
public enum RemoteInput: Hashable, Sendable {
    case keyDown(Key)
    case keyUp(Key)
    case buttonDown(MouseButton, at: ViewPoint)
    case buttonUp(MouseButton, at: ViewPoint)
    case move(to: ViewPoint)
    case scroll(at: ViewPoint, deltaX: Double, deltaY: Double)
    case text(String)

    // A piece of text the viewer sends at once: few enough characters and key changes for one allowance.
    public static let textCharacters = 1...32
    public static let maximumTextKeyChanges = 95

    public var point: ViewPoint? {
        switch self {
        case .buttonDown(_, let point), .buttonUp(_, let point), .move(let point), .scroll(let point, _, _): point
        case .keyDown, .keyUp, .text: nil
        }
    }

    public var isMove: Bool {
        if case .move = self { true } else { false }
    }

    // A press the person makes, which takes the machine from a driving agent as the window's does (ADR-0085).
    public var isPress: Bool {
        switch self {
        case .keyDown, .buttonDown, .scroll, .text: true
        case .keyUp, .buttonUp, .move: false
        }
    }

    // The input action it is, at the display's pixel; text is typed on the guest's layout by the runner.
    public var action: InputAction {
        switch self {
        case .keyDown(let key): .keyDown(key)
        case .keyUp(let key): .keyUp(key)
        case .buttonDown(let button, let point): .buttonDown(button, at: point.displayPoint)
        case .buttonUp(let button, let point): .buttonUp(button, at: point.displayPoint)
        case .move(let point): .move(to: point.displayPoint)
        case .scroll(let point, let deltaX, let deltaY):
            .scroll(at: point.displayPoint, deltaX: deltaX, deltaY: deltaY, modifiers: [])
        case .text(let text): .type(text)
        }
    }

    public var isWithinBounds: Bool {
        switch self {
        case .keyDown, .keyUp: true
        case .buttonDown(_, let point), .buttonUp(_, let point), .move(let point):
            ViewPoint.coordinates.contains(point.x) && ViewPoint.coordinates.contains(point.y)
        case .scroll(let point, let deltaX, let deltaY):
            ViewPoint.coordinates.contains(point.x) && ViewPoint.coordinates.contains(point.y) && deltaX.isFinite
                && deltaY.isFinite && abs(deltaX) <= InputAction.maximumNotches
                && abs(deltaY) <= InputAction.maximumNotches
        case .text(let text):
            Self.textCharacters.contains(text.count)
                && InputAction.estimatedKeyChanges(typing: text) <= Self.maximumTextKeyChanges
                && (try? InputAction.type(text).validate()) != nil
        }
    }

    // Text cut into pieces a view sends one at a time, each within the bounds; nil for text no layout types.
    public static func pieces(of text: String) -> [String]? {
        guard (try? InputAction.type(text).validate()) != nil else { return nil }
        var pieces: [String] = []
        var piece = ""
        for character in text {
            let longer = piece + String(character)
            if longer.count > textCharacters.upperBound
                || InputAction.estimatedKeyChanges(typing: longer) > maximumTextKeyChanges
            {
                if !piece.isEmpty { pieces.append(piece) }
                piece = String(character)
            } else {
                piece = longer
            }
        }
        if !piece.isEmpty { pieces.append(piece) }
        return pieces
    }
}

// One input of a view, numbered from 1 by the viewer, with the newest mark it had read when the person made it.
public struct ViewInputItem: Hashable, Sendable {
    public var sequence: UInt64
    public var after: UInt64
    public var input: RemoteInput

    public init(sequence: UInt64, after: UInt64, input: RemoteInput) {
        self.sequence = sequence
        self.after = after
        self.input = input
    }
}

// A view osmatesd opened for a device: its socket goes with the reply (ADR-0174 point 1).
public struct RemoteViewOpened: Codable, Hashable, Sendable {
    public var view: UUID

    public init(view: UUID) {
        self.view = view
    }
}

// For this Mac's app alone: no listing, tool or schema of an agent's says who views (ADR-0174).
public struct RemoteViewers: Codable, Hashable, Sendable {
    public struct Viewed: Codable, Hashable, Sendable {
        public var machine: VirtualMachineID
        // Once per view, in the order the views opened.
        public var devices: [DeviceReference]

        public init(machine: VirtualMachineID, devices: [DeviceReference]) {
            self.machine = machine
            self.devices = devices
        }
    }

    public var machines: [Viewed]
    public var sequence: UInt64

    public init(machines: [Viewed] = [], sequence: UInt64 = 0) {
        self.machines = machines
        self.sequence = sequence
    }

    public func devices(of machine: VirtualMachineID) -> [DeviceReference] {
        machines.first { $0.machine == machine }?.devices ?? []
    }
}

// The session's parameter sets for the frames after it, and the size it encodes.
public struct ViewStreamFormat: Hashable, Sendable {
    public var size: ViewPixels
    // An AVCDecoderConfigurationRecord.
    public var parameterSets: Data

    public static let maximumParameterSets = 64 * 1024

    public init(size: ViewPixels, parameterSets: Data) {
        self.size = size
        self.parameterSets = parameterSets
    }
}

// An encoded frame: the view's sequence, the display's epoch and size it shows, the guest's mode that places it.
public struct ViewFrame: Hashable, Sendable {
    public var sequence: UInt64
    public var epoch: DisplayEpoch
    public var display: ViewPixels
    public var mode: ViewPixels
    public var isKeyFrame: Bool
    // Length-prefixed NAL units.
    public var data: Data

    public static let maximumData = 4 << 20

    public init(
        sequence: UInt64, epoch: DisplayEpoch, display: ViewPixels, mode: ViewPixels, isKeyFrame: Bool, data: Data
    ) {
        self.sequence = sequence
        self.epoch = epoch
        self.display = display
        self.mode = mode
        self.isKeyFrame = isKeyFrame
        self.data = data
    }
}

// What a view says, each a binary message: a type byte, a 4-byte big-endian length and its fields (ADR-0174).
public enum ViewMessage: Hashable, Sendable {
    // Worker to viewer.
    case stream(ViewStreamFormat)
    case frame(ViewFrame)
    // Milliseconds since the worker opened the view, on its own clock.
    case mark(milliseconds: UInt64)
    // Every input up to `through` was delivered, dropped or replaced.
    case inputDone(through: UInt64)
    // The agent's pointer, or none.
    case agentPointer(ViewPoint?)
    case lease(ControlSummary?)
    case held(RemoteViewReason)
    case resumed
    case ended(RemoteViewEnd)
    // Viewer to worker.
    case ack(sequence: UInt64, dropped: Bool)
    case alive
    case keyFrame
    case input(ViewInputItem)

    public enum Direction: Hashable, Sendable {
        case toViewer, toWorker
    }

    public enum Problem: Error, Hashable, Sendable {
        case tooLarge
        case malformed
        case wrongDirection
    }

    public static let headerSize = 5
    public static let maximumPayload = 25 + ViewFrame.maximumData
    static let maximumName = 1024
    static let maximumKey = 32

    public var direction: Direction {
        switch self {
        case .stream, .frame, .mark, .inputDone, .agentPointer, .lease, .held, .resumed, .ended: .toViewer
        case .ack, .alive, .keyFrame, .input: .toWorker
        }
    }

    // MARK: - Encoding

    public var encoded: Data {
        var payload = WireWriter()
        switch self {
        case .stream(let format):
            payload.uint16(UInt16(clamping: format.size.width))
            payload.uint16(UInt16(clamping: format.size.height))
            payload.append(format.parameterSets)
        case .frame(let frame):
            payload.uint64(frame.sequence)
            payload.uint32(frame.epoch.rawValue)
            payload.uint16(UInt16(clamping: frame.display.width))
            payload.uint16(UInt16(clamping: frame.display.height))
            payload.uint16(UInt16(clamping: frame.mode.width))
            payload.uint16(UInt16(clamping: frame.mode.height))
            payload.uint8(frame.isKeyFrame ? 1 : 0)
            payload.append(frame.data)
        case .mark(let milliseconds):
            payload.uint64(milliseconds)
        case .inputDone(let through):
            payload.uint64(through)
        case .agentPointer(let point):
            if let point { Self.write(point, to: &payload) }
        case .lease(let control):
            if let control {
                payload.uint8(control.isPaused ? 2 : 1)
                Self.write(control.holder, to: &payload)
                Self.write(control.name, to: &payload)
            } else {
                payload.uint8(0)
            }
        case .held(let reason):
            payload.uint8(reason.code)
        case .ended(let end):
            payload.uint8(end.code)
        case .ack(let sequence, let dropped):
            payload.uint64(sequence)
            payload.uint8(dropped ? 1 : 0)
        case .resumed, .alive, .keyFrame:
            break
        case .input(let item):
            payload.uint64(item.sequence)
            payload.uint64(item.after)
            Self.write(item.input, to: &payload)
        }
        var message = WireWriter(capacity: Self.headerSize + payload.bytes.count)
        message.uint8(type)
        message.uint32(UInt32(clamping: payload.bytes.count))
        message.append(payload.bytes)
        return message.bytes
    }

    var type: UInt8 {
        switch self {
        case .stream: 0x01
        case .frame: 0x02
        case .mark: 0x03
        case .inputDone: 0x04
        case .agentPointer: 0x05
        case .lease: 0x06
        case .held: 0x07
        case .resumed: 0x08
        case .ended: 0x09
        case .ack: 0x41
        case .alive: 0x42
        case .keyFrame: 0x43
        case .input: 0x44
        }
    }

    private static func write(_ point: ViewPoint, to payload: inout WireWriter) {
        payload.uint32(point.epoch.rawValue)
        payload.uint16(UInt16(clamping: point.x))
        payload.uint16(UInt16(clamping: point.y))
    }

    // A name past the cap loses its last characters, so the message still decodes.
    private static func write(_ text: String, to payload: inout WireWriter) {
        var text = Substring(text)
        while text.utf8.count > maximumName { text = text.dropLast() }
        let bytes = Data(text.utf8)
        payload.uint16(UInt16(bytes.count))
        payload.append(bytes)
    }

    private static func write(_ input: RemoteInput, to payload: inout WireWriter) {
        switch input {
        case .keyDown(let key), .keyUp(let key):
            payload.uint8(input == .keyDown(key) ? 1 : 2)
            let name = Data(key.rawValue.utf8)
            payload.uint8(UInt8(clamping: name.count))
            payload.append(name)
        case .buttonDown(let button, let point), .buttonUp(let button, let point):
            payload.uint8(input == .buttonDown(button, at: point) ? 3 : 4)
            payload.uint8(UInt8(MouseButton.allCases.firstIndex(of: button) ?? 0))
            write(point, to: &payload)
        case .move(let point):
            payload.uint8(5)
            write(point, to: &payload)
        case .scroll(let point, let deltaX, let deltaY):
            payload.uint8(6)
            write(point, to: &payload)
            payload.uint64(deltaX.bitPattern)
            payload.uint64(deltaY.bitPattern)
        case .text(let text):
            payload.uint8(7)
            payload.append(Data(text.utf8))
        }
    }

    // MARK: - Decoding

    // One whole message, header included, of the direction the reader takes; anything else is refused.
    public static func decode(_ data: Data, from direction: Direction) throws(Problem) -> ViewMessage {
        var reader = ViewMessageReader(direction: direction)
        reader.append(data)
        guard let message = try reader.next(), reader.isEmpty else { throw .malformed }
        return message
    }

    static func decode(type: UInt8, payload: Data, from direction: Direction) throws(Problem) -> ViewMessage {
        var fields = WireReader(payload)
        let message: ViewMessage? =
            switch type {
            case 0x01: stream(&fields)
            case 0x02: frame(&fields)
            case 0x03: fields.uint64().map { .mark(milliseconds: $0) }
            case 0x04: fields.uint64().map { .inputDone(through: $0) }
            case 0x05: fields.isAtEnd ? .agentPointer(nil) : point(&fields).map { .agentPointer($0) }
            case 0x06: lease(&fields)
            case 0x07: fields.uint8().flatMap(RemoteViewReason.init(code:)).map { .held($0) }
            case 0x08: .resumed
            case 0x09: fields.uint8().flatMap(RemoteViewEnd.init(code:)).map { .ended($0) }
            case 0x41: ack(&fields)
            case 0x42: .alive
            case 0x43: .keyFrame
            case 0x44: input(&fields)
            default: nil
            }
        guard let message, fields.isAtEnd else { throw .malformed }
        guard message.direction == direction else { throw .wrongDirection }
        return message
    }

    private static func size(_ fields: inout WireReader) -> ViewPixels? {
        guard let width = fields.uint16(), let height = fields.uint16() else { return nil }
        let size = ViewPixels(width: Int(width), height: Int(height))
        return size.isWithinBounds ? size : nil
    }

    private static func stream(_ fields: inout WireReader) -> ViewMessage? {
        guard let size = size(&fields), (1...ViewStreamFormat.maximumParameterSets).contains(fields.remaining)
        else { return nil }
        return .stream(ViewStreamFormat(size: size, parameterSets: fields.rest()))
    }

    private static func frame(_ fields: inout WireReader) -> ViewMessage? {
        guard let sequence = fields.uint64(), let epoch = fields.uint32(), let display = size(&fields),
            let mode = size(&fields), let flags = fields.uint8(), flags <= 1,
            (1...ViewFrame.maximumData).contains(fields.remaining)
        else { return nil }
        return .frame(
            ViewFrame(
                sequence: sequence, epoch: DisplayEpoch(rawValue: epoch), display: display, mode: mode,
                isKeyFrame: flags == 1, data: fields.rest()))
    }

    private static func point(_ fields: inout WireReader) -> ViewPoint? {
        guard let epoch = fields.uint32(), let x = fields.uint16(), let y = fields.uint16(),
            ViewPoint.coordinates.contains(Int(x)), ViewPoint.coordinates.contains(Int(y))
        else { return nil }
        return ViewPoint(epoch: DisplayEpoch(rawValue: epoch), x: Int(x), y: Int(y))
    }

    private static func text(_ fields: inout WireReader) -> String? {
        guard let count = fields.uint16(), Int(count) <= maximumName, let bytes = fields.bytes(Int(count)) else {
            return nil
        }
        return String(data: bytes, encoding: .utf8)
    }

    private static func lease(_ fields: inout WireReader) -> ViewMessage? {
        switch fields.uint8() {
        case 0: return .lease(nil)
        case let state? where state == 1 || state == 2:
            guard let holder = text(&fields), let name = text(&fields) else { return nil }
            return .lease(ControlSummary(holder: holder, name: name, isPaused: state == 2))
        default: return nil
        }
    }

    private static func ack(_ fields: inout WireReader) -> ViewMessage? {
        guard let sequence = fields.uint64(), let dropped = fields.uint8(), dropped <= 1 else { return nil }
        return .ack(sequence: sequence, dropped: dropped == 1)
    }

    private static func input(_ fields: inout WireReader) -> ViewMessage? {
        guard let sequence = fields.uint64(), sequence > 0, let after = fields.uint64(), let kind = fields.uint8()
        else { return nil }
        let input: RemoteInput?
        switch kind {
        case 1, 2:
            guard let count = fields.uint8(), Int(count) <= maximumKey, let name = fields.bytes(Int(count)),
                let key = String(data: name, encoding: .utf8).flatMap(Key.init(rawValue:))
            else { return nil }
            input = kind == 1 ? .keyDown(key) : .keyUp(key)
        case 3, 4:
            guard let index = fields.uint8(), Int(index) < MouseButton.allCases.count, let point = point(&fields)
            else { return nil }
            let button = MouseButton.allCases[Int(index)]
            input = kind == 3 ? .buttonDown(button, at: point) : .buttonUp(button, at: point)
        case 5:
            input = point(&fields).map { .move(to: $0) }
        case 6:
            guard let point = point(&fields), let deltaX = fields.uint64(), let deltaY = fields.uint64() else {
                return nil
            }
            input = .scroll(
                at: point, deltaX: Double(bitPattern: deltaX), deltaY: Double(bitPattern: deltaY))
        case 7:
            input = String(data: fields.rest(), encoding: .utf8).map { .text($0) }
        default:
            input = nil
        }
        guard let input, input.isWithinBounds else { return nil }
        return .input(ViewInputItem(sequence: sequence, after: after, input: input))
    }
}

// Messages off a stream of bytes: a length past the cap is refused from its header, before any of it waits.
public struct ViewMessageReader: Sendable {
    public let direction: ViewMessage.Direction
    private var buffer = Data()

    public init(direction: ViewMessage.Direction) {
        self.direction = direction
    }

    public var isEmpty: Bool { buffer.isEmpty }
    public var waitingBytes: Int { buffer.count }

    public mutating func append(_ data: Data) {
        buffer.append(data)
    }

    // Nil until a whole message waits.
    public mutating func next() throws(ViewMessage.Problem) -> ViewMessage? {
        var header = WireReader(buffer)
        guard let type = header.uint8(), let length = header.uint32() else { return nil }
        guard Int(length) <= ViewMessage.maximumPayload else { throw .tooLarge }
        guard header.remaining >= Int(length) else { return nil }
        let payload = header.bytes(Int(length)) ?? Data()
        buffer = header.rest()
        return try ViewMessage.decode(type: type, payload: payload, from: direction)
    }
}
