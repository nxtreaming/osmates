import Foundation
import OSMatesApplication
import OSMatesDomain

// The guest's TDs and the Mac's transfers meet only in the ring, so the two clocks never have to agree (ADR-0208).
struct IsochronousStream {
    // In the Mac's frames: the lead a start takes, what is in flight, what the ring holds, the preroll.
    static let lead: UInt64 = 3
    static let aheadFrames = 8
    static let ringFrames = 16
    static let prerollFrames = 2
    // Stops: frames without a guest TD, transfers failed whole in a row, then frames of TDs before a restart.
    static let idleFrames = 256
    static let failuresInARow = 8
    static let holdFrames = 64

    struct Shape: Equatable {
        var isIn: Bool
        // In microframes.
        var period: Int
        // Bytes an interval at most.
        var payload: Int

        // xHCI 6.2.3.6's longest interval; SuperSpeed's 3 bursts of 16 packets of 1024 bytes (USB 3.2 9.6.7).
        static let longestPeriod = 1 << 15
        static let largestPayload = 3 * 16 * 1024

        init(isIn: Bool, period: Int, payload: Int) {
            self.isIn = isIn
            self.period = min(max(period, 1), Self.longestPeriod)
            self.payload = max(payload, 0)
        }

        // bInterval counts frames at full speed and microframes above, as 2^(bInterval - 1) (USB 2.0 9.6.6).
        init(_ endpoint: USBEndpoint, speed: UInt32) {
            let exponent = Int(min(max(endpoint.interval, 1), 16)) - 1
            let payload: Int
            switch speed {
            case USBSpeed.full, 2:
                payload = endpoint.maximumPacketSize
            case USBSpeed.high:
                payload = endpoint.maximumPacketSize * (min(endpoint.additionalTransactions, 2) + 1)
            default:
                payload = endpoint.bytesPerInterval ?? endpoint.maximumPacketSize
            }
            let period = speed == USBSpeed.full || speed == 2 ? 8 << exponent : 1 << exponent
            self.init(isIn: endpoint.isIn, period: min(period, Self.longestPeriod), payload: payload)
        }

        // A transfer covers a frame's intervals, or one interval when that is longer.
        var packetsPerTransfer: Int { period >= 8 ? 1 : 8 / period }
        var framesPerTransfer: Int { period >= 8 ? period / 8 : 1 }

        var transfersInFlight: Int { max(2, IsochronousStream.aheadFrames / framesPerTransfer) }
        var capacity: Int { max(4, IsochronousStream.ringFrames / framesPerTransfer) * packetsPerTransfer }
        var preroll: Int { max(1, IsochronousStream.prerollFrames / framesPerTransfer) * packetsPerTransfer }
        // An endpoint slower than the idle frames gets a few of its own intervals, else each completion would stop it.
        var idleLimit: Int { max(IsochronousStream.idleFrames, 4 * framesPerTransfer) }
    }

    struct Transfer: Equatable {
        var frame: UInt64
        var lengths: [Int]
        var packets: [Data]?
    }

    enum Packet: Equatable {
        case data(Data)
        case failed
    }

    let shape: Shape
    private var ring: PacketRing
    private(set) var isRunning = false
    // Kept across a stop, so that a start never overlaps what is still in flight.
    private(set) var nextFrame: UInt64?
    private(set) var inFlight = 0
    // The IN ring held its preroll since it last ran dry.
    private var isPrimed = false
    // A guest TD came since the stream last stopped.
    private var isWanted = false
    private var framesIdle = 0
    private var failures = 0
    // TDs still to come before a stream whose transfers kept failing starts again.
    private var held = 0
    // IN packets pushed out unread, TDs with no packet or no room, and intervals the Mac's bus failed.
    private(set) var dropped = 0
    private(set) var missed = 0
    private(set) var failed = 0

    init(_ shape: Shape) {
        self.shape = shape
        ring = PacketRing(capacity: shape.capacity)
    }

    var count: Int { ring.count }

    // MARK: - The guest's side, at each TD's time

    mutating func take() -> USBIsochronousResult {
        guestMoved()
        guard isPrimed || ring.count >= shape.preroll, let packet = ring.popFirst() else {
            isPrimed = false
            missed += 1
            return .missed
        }
        isPrimed = true
        switch packet {
        case .data(let data): return .moved(data)
        case .failed: return .failed
        }
    }

    mutating func give(_ data: Data) -> USBIsochronousResult {
        guestMoved()
        guard ring.append(.data(data.prefix(shape.payload))) else {
            missed += 1
            return .missed
        }
        return .moved(Data())
    }

    private mutating func guestMoved() {
        isWanted = true
        framesIdle = 0
        held = max(0, held - 1)
    }

    var wantsStart: Bool {
        !isRunning && isWanted && held == 0 && (shape.isIn || ring.count >= shape.preroll)
    }

    // MARK: - The Mac's side, on the device's queue

    mutating func refill(now: UInt64?) -> [Transfer] {
        guard let now else {
            // Nothing in flight means no completion would ever refill it, so the guest's next TD starts it again.
            if isRunning, inFlight == 0 { stop() }
            return []
        }
        if !isRunning {
            guard wantsStart else { return [] }
            isRunning = true
            failures = 0
            framesIdle = 0
        }
        // The Mac's frames passed the next one, or its counter started over, as after its controller reset.
        let farthest = now + Self.lead + UInt64((shape.transfersInFlight + 1) * shape.framesPerTransfer)
        if nextFrame.map({ $0 <= now || $0 > farthest }) ?? true {
            nextFrame = now + Self.lead
        }
        var transfers: [Transfer] = []
        while inFlight < shape.transfersInFlight, let frame = nextFrame {
            let count = shape.packetsPerTransfer
            if shape.isIn {
                transfers.append(Transfer(frame: frame, lengths: Array(repeating: shape.payload, count: count)))
            } else {
                var packets: [Data] = []
                for _ in 0..<count {
                    if case .data(let data) = ring.popFirst() {
                        packets.append(data)
                    } else {
                        packets.append(Data())
                    }
                }
                transfers.append(Transfer(frame: frame, lengths: packets.map(\.count), packets: packets))
            }
            nextFrame = frame + UInt64(shape.framesPerTransfer)
            inFlight += 1
        }
        return transfers
    }

    // True when the device's queue should enqueue more.
    mutating func completed(_ result: Result<[Result<Data, USBHostFailure>], USBHostFailure>) -> Bool {
        inFlight = max(0, inFlight - 1)
        switch result {
        case .failure(.gone), .failure(.aborted):
            stop()
            return false
        case .failure:
            failures += 1
            failed += shape.packetsPerTransfer
            if isRunning, shape.isIn {
                for _ in 0..<shape.packetsPerTransfer {
                    keep(.failed)
                }
            }
        case .success(let intervals):
            failures = 0
            for interval in intervals {
                if case .failure = interval { failed += 1 }
                guard isRunning, shape.isIn else { continue }
                switch interval {
                case .success(let data): keep(.data(data.prefix(shape.payload)))
                case .failure: keep(.failed)
                }
            }
        }
        guard isRunning else { return false }
        framesIdle += shape.framesPerTransfer
        if failures >= Self.failuresInARow {
            stop()
            held = max(1, Self.holdFrames * shape.packetsPerTransfer / shape.framesPerTransfer)
            return false
        }
        if framesIdle >= shape.idleLimit {
            stop()
            return false
        }
        return true
    }

    mutating func stop() {
        isRunning = false
        isWanted = false
        isPrimed = false
        ring.removeAll()
    }

    private mutating func keep(_ packet: Packet) {
        if !ring.append(packet) {
            _ = ring.popFirst()
            dropped += 1
            _ = ring.append(packet)
        }
    }
}

struct PacketRing {
    private var storage: [IsochronousStream.Packet?]
    private var head = 0
    private(set) var count = 0

    init(capacity: Int) {
        storage = Array(repeating: nil, count: max(capacity, 1))
    }

    var capacity: Int { storage.count }

    mutating func append(_ packet: IsochronousStream.Packet) -> Bool {
        guard count < storage.count else { return false }
        storage[(head + count) % storage.count] = packet
        count += 1
        return true
    }

    mutating func popFirst() -> IsochronousStream.Packet? {
        guard count > 0 else { return nil }
        let packet = storage[head]
        storage[head] = nil
        head = (head + 1) % storage.count
        count -= 1
        return packet
    }

    mutating func removeAll() {
        storage = Array(repeating: nil, count: storage.count)
        head = 0
        count = 0
    }
}
