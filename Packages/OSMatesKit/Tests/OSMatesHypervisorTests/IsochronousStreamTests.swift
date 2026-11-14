import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// An isochronous endpoint of a device of the Mac's: the ring the guest's TDs drain or fill at their times, and the
// transfers the Mac's pipe makes of it at the Mac's frames (ADR-0208).
@Suite struct IsochronousStreamTests {
    static let voice = IsochronousStream.Shape(isIn: true, period: 8, payload: 17)
    static let voiceOut = IsochronousStream.Shape(isIn: false, period: 8, payload: 17)

    static func packets(_ bytes: [UInt8]) -> Result<[Result<Data, USBHostFailure>], USBHostFailure> {
        .success(bytes.map { .success(Data([$0])) })
    }

    // MARK: - Shapes

    @Test func readsTheIntervalAndBytesOfEachSpeed() {
        let full = USBEndpoint(address: 0x83, transfer: .isochronous, maximumPacketSize: 17, interval: 1)
        #expect(IsochronousStream.Shape(full, speed: USBSpeed.full) == Self.voice)
        let slow = USBEndpoint(address: 0x83, transfer: .isochronous, maximumPacketSize: 17, interval: 4)
        #expect(IsochronousStream.Shape(slow, speed: USBSpeed.full).period == 64, "2^3 frames")
        let camera = USBEndpoint(
            address: 0x81, transfer: .isochronous, maximumPacketSize: 960, additionalTransactions: 1, interval: 1)
        #expect(
            IsochronousStream.Shape(camera, speed: USBSpeed.high)
                == IsochronousStream.Shape(isIn: true, period: 1, payload: 1920))
        let superSpeed = USBEndpoint(
            address: 0x81, transfer: .isochronous, maximumPacketSize: 1024, interval: 1, bytesPerInterval: 3072)
        #expect(IsochronousStream.Shape(superSpeed, speed: 4).payload == 3072, "the companion's bytes")
        let noCompanion = USBEndpoint(address: 0x02, transfer: .isochronous, maximumPacketSize: 1024, interval: 1)
        #expect(IsochronousStream.Shape(noCompanion, speed: 4).payload == 1024)
        // bInterval 0 is read as 1, and past 16 as 16, which xHCI's longest interval then bounds.
        let zero = USBEndpoint(address: 0x81, transfer: .isochronous, maximumPacketSize: 8, interval: 0)
        #expect(IsochronousStream.Shape(zero, speed: USBSpeed.high).period == 1)
        let long = USBEndpoint(address: 0x81, transfer: .isochronous, maximumPacketSize: 8, interval: 200)
        #expect(IsochronousStream.Shape(long, speed: USBSpeed.full).period == 1 << 15)
        #expect(IsochronousStream.Shape(long, speed: USBSpeed.high).period == 1 << 15)
    }

    @Test func sizesTransfersAndTheRingInFrames() {
        // A full-speed endpoint each frame: a frame a transfer, 8 in flight, 16 packets held, 2 before it gives any.
        #expect(Self.voice.packetsPerTransfer == 1 && Self.voice.framesPerTransfer == 1)
        #expect(Self.voice.transfersInFlight == 8 && Self.voice.capacity == 16 && Self.voice.preroll == 2)
        // A high-speed one each microframe: 8 intervals a transfer, the same frames.
        let camera = IsochronousStream.Shape(isIn: true, period: 1, payload: 1920)
        #expect(camera.packetsPerTransfer == 8 && camera.transfersInFlight == 8)
        #expect(camera.capacity == 128 && camera.preroll == 16)
        // One every 8 frames: a transfer an interval, at least 2 in flight and 4 held.
        let slow = IsochronousStream.Shape(isIn: true, period: 64, payload: 8)
        #expect(slow.packetsPerTransfer == 1 && slow.framesPerTransfer == 8)
        #expect(slow.transfersInFlight == 2 && slow.capacity == 4 && slow.preroll == 1)
        #expect(slow.idleLimit == IsochronousStream.idleFrames)
        let longest = IsochronousStream.Shape(isIn: true, period: 1 << 15, payload: 8)
        #expect(longest.idleLimit == 4 * 4096, "four of its own intervals")
    }

    // MARK: - IN

    @Test func startsAFewFramesAheadOfTheMacsFrameAtTheGuestsFirstTD() {
        var stream = IsochronousStream(Self.voice)
        #expect(stream.refill(now: 1000).isEmpty, "nothing before the guest asks")
        #expect(stream.take() == .missed)
        #expect(stream.wantsStart)
        let transfers = stream.refill(now: 1000)
        #expect(transfers.map(\.frame) == Array(1003...1010))
        #expect(transfers.allSatisfy { $0.lengths == [17] && $0.packets == nil })
        #expect(stream.isRunning && stream.inFlight == 8)
        #expect(stream.refill(now: 1001).isEmpty, "8 in flight already")
    }

    @Test func givesTheGuestTheOldestPacketOnceThePrerollCame() {
        var stream = IsochronousStream(Self.voice)
        _ = stream.take()
        _ = stream.refill(now: 1000)
        _ = stream.completed(Self.packets([1]))
        #expect(stream.take() == .missed, "one packet is less than the preroll")
        _ = stream.completed(Self.packets([2]))
        #expect(stream.take() == .moved(Data([1])))
        #expect(stream.take() == .moved(Data([2])))
        // Run dry, it waits for the preroll again.
        #expect(stream.take() == .missed)
        _ = stream.completed(Self.packets([3]))
        #expect(stream.take() == .missed)
        _ = stream.completed(Self.packets([4]))
        #expect(stream.take() == .moved(Data([3])))
        #expect(stream.missed == 4)
    }

    @Test func goesOnAtTheNextFrameAfterEachCompletion() {
        var stream = IsochronousStream(Self.voice)
        _ = stream.take()
        _ = stream.refill(now: 1000)
        _ = stream.completed(Self.packets([1]))
        #expect(stream.refill(now: 1004).map(\.frame) == [1011])
        // The Mac's frames passed what was in flight: the stream goes on a few frames ahead again.
        _ = stream.completed(Self.packets([2]))
        #expect(stream.refill(now: 1100).map(\.frame) == [1103])
        // A frame counter that started over, as after the Mac's controller reset.
        _ = stream.completed(Self.packets([3]))
        #expect(stream.refill(now: 5).map(\.frame) == [8])
    }

    // Each transfer completes the frame after its own, while the next one is an interval or more away.
    @Test(arguments: [128, 1 << 15]) func aLongIntervalGoesOnInFrameOrder(period: Int) {
        let shape = IsochronousStream.Shape(isIn: true, period: period, payload: 8)
        let step = UInt64(shape.framesPerTransfer)
        var stream = IsochronousStream(shape)
        _ = stream.take()
        var frames = stream.refill(now: 1000).map(\.frame)
        for index in 0..<6 {
            _ = stream.take()
            let refills = stream.completed(Self.packets([UInt8(index)]))
            #expect(refills)
            let now = frames[index] + 1
            let next = stream.refill(now: now).map(\.frame)
            #expect(next.count == 1 && next.allSatisfy { $0 > now })
            frames += next
        }
        #expect(frames == (0..<UInt64(frames.count)).map { 1003 + $0 * step })
    }

    @Test func theNewestPacketPushesOutTheOldestTheGuestNeverTook() {
        var stream = IsochronousStream(Self.voice)
        _ = stream.take()
        _ = stream.refill(now: 1000)
        for packet in 0..<18 {
            _ = stream.completed(Self.packets([UInt8(packet)]))
            _ = stream.refill(now: 1001 + UInt64(packet))
        }
        #expect(stream.count == 16)
        #expect(stream.dropped == 2)
        #expect(stream.take() == .moved(Data([2])))
    }

    @Test func aFailedIntervalOrTransferFailsItsTDs() {
        var stream = IsochronousStream(Self.voice)
        _ = stream.take()
        _ = stream.refill(now: 1000)
        _ = stream.completed(.success([.failure(.notResponding)]))
        _ = stream.completed(.failure(.failed(-536_870_163)))
        _ = stream.completed(Self.packets([7]))
        #expect(stream.take() == .failed)
        #expect(stream.take() == .failed)
        #expect(stream.take() == .moved(Data([7])))
        #expect(stream.failed == 2)
    }

    @Test func keepsNoMoreOfAPacketThanItsEndpointsBytes() {
        var stream = IsochronousStream(Self.voice)
        _ = stream.take()
        _ = stream.refill(now: 1000)
        _ = stream.completed(.success([.success(Data(repeating: 1, count: 64))]))
        _ = stream.completed(Self.packets([2]))
        #expect(stream.take() == .moved(Data(repeating: 1, count: 17)))
    }

    // MARK: - OUT

    @Test func anOutStreamStartsWithItsPrerollAndSendsZeroLengthPacketsWhenTheRingIsEmpty() {
        var stream = IsochronousStream(Self.voiceOut)
        #expect(stream.give(Data([1])) == .moved(Data()))
        #expect(!stream.wantsStart, "one packet is less than the preroll")
        #expect(stream.give(Data([2])) == .moved(Data()))
        #expect(stream.wantsStart)
        let transfers = stream.refill(now: 2000)
        #expect(transfers.map(\.frame) == Array(2003...2010))
        #expect(transfers.compactMap(\.packets) == [[Data([1])], [Data([2])]] + Array(repeating: [Data()], count: 6))
        #expect(transfers.map(\.lengths) == [[1], [1]] + Array(repeating: [0], count: 6))
        #expect(stream.count == 0)
    }

    @Test func aFullOutRingMissesTheGuestsPacket() {
        var stream = IsochronousStream(Self.voiceOut)
        for packet in 0..<16 {
            #expect(stream.give(Data([UInt8(packet)])) == .moved(Data()))
        }
        #expect(stream.give(Data([16])) == .missed)
        #expect(stream.missed == 1)
        let transfers = stream.refill(now: 0)
        #expect(transfers.compactMap { $0.packets?.first } == (0..<8).map { Data([UInt8($0)]) })
        #expect(stream.give(Data([16])) == .moved(Data()), "the transfers took room")
    }

    @Test func cutsAnOutPacketToItsEndpointsBytes() {
        var stream = IsochronousStream(Self.voiceOut)
        _ = stream.give(Data(repeating: 1, count: 40))
        _ = stream.give(Data([2]))
        #expect(stream.refill(now: 0).first?.packets == [Data(repeating: 1, count: 17)])
    }

    // MARK: - Stops

    @Test func stopsWhenTheGuestGoesQuietAndStartsAgainFromAnEmptyRing() {
        var stream = IsochronousStream(Self.voice)
        _ = stream.take()
        _ = stream.refill(now: 1000)
        var frame: UInt64 = 1000
        var completions = 0
        while stream.completed(Self.packets([1])) {
            completions += 1
            frame += 1
            _ = stream.refill(now: frame)
        }
        #expect(completions == IsochronousStream.idleFrames - 1)
        #expect(!stream.isRunning && stream.count == 0)
        // What was still in flight completes into nothing.
        let refillsAfterTheStop = stream.completed(Self.packets([2]))
        #expect(!refillsAfterTheStop)
        #expect(stream.count == 0)
        #expect(stream.refill(now: frame).isEmpty)
        #expect(stream.take() == .missed)
        // It goes on after what is still in flight, which it never overlaps.
        #expect(stream.inFlight == 6)
        #expect(stream.refill(now: frame + 1).map(\.frame) == [frame + 11, frame + 12])
    }

    @Test func endsWhenTheDeviceLeavesOrThePipeIsAborted() {
        for failure in [USBHostFailure.gone, .aborted] {
            var stream = IsochronousStream(Self.voice)
            _ = stream.take()
            _ = stream.refill(now: 1000)
            let refillsBefore = stream.completed(Self.packets([1]))
            #expect(refillsBefore)
            let refillsWhenItEnded = stream.completed(.failure(failure))
            #expect(!refillsWhenItEnded)
            #expect(!stream.isRunning && stream.count == 0)
        }
    }

    @Test func transfersThatKeepFailingHoldTheStreamForSixtyFourFramesOfTDs() {
        var stream = IsochronousStream(Self.voice)
        _ = stream.take()
        _ = stream.refill(now: 1000)
        for failure in 1...IsochronousStream.failuresInARow {
            #expect(stream.completed(.failure(.notResponding)) == (failure < IsochronousStream.failuresInARow))
        }
        #expect(!stream.isRunning)
        for _ in 1..<IsochronousStream.holdFrames {
            #expect(stream.take() == .missed)
            #expect(!stream.wantsStart)
        }
        #expect(stream.take() == .missed)
        #expect(stream.wantsStart)
    }

    @Test func aPacketRingWrapsAroundItsStorage() {
        var ring = PacketRing(capacity: 3)
        for round in 0..<5 {
            let fitsData = ring.append(.data(Data([UInt8(round)])))
            let fitsFailure = ring.append(.failed)
            #expect(fitsData && fitsFailure)
            #expect(ring.popFirst() == .data(Data([UInt8(round)])))
            #expect(ring.popFirst() == .failed)
        }
        #expect(ring.popFirst() == nil)
        #expect(ring.append(.failed) && ring.append(.failed) && ring.append(.failed))
        let fitsAFourth = ring.append(.failed)
        #expect(!fitsAFourth)
        ring.removeAll()
        #expect(ring.count == 0 && ring.capacity == 3)
    }
}
