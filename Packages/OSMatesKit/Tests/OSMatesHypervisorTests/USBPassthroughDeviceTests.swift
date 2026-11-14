import Foundation
import OSMatesApplication
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

// A device of the Mac's as the guest drives it, against a fake of the connection AccessoryAccess opens (ADR-0192).
@Suite(.timeLimit(.minutes(1))) struct USBPassthroughDeviceTests {
    // The device's wakes of its port, which the controller answers by asking again.
    final class Wakes: Sendable {
        let stream: AsyncStream<Void>
        let continuation: AsyncStream<Void>.Continuation

        init() {
            (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        }
    }

    static let getDevice = USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 18)
    static let setConfiguration = USBSetup(requestType: 0x00, request: 0x09, value: 1)

    let wakes = Wakes()

    func device(_ connection: FakeUSBHostConnection) throws -> USBPassthroughDevice {
        let device = USBPassthroughDevice(
            registryID: 7, name: "Test Device", connection: connection,
            descriptors: try USBPassthroughDescriptors(reading: connection),
            perform: MachineUSBPassthrough.serialQueue(7), pause: { _ in }, notice: { _ in })
        let continuation = wakes.continuation
        device.connect { continuation.yield() }
        return device
    }

    // Asks again at each wake until the device has an answer, as the controller does for a TD that waits.
    func answer(_ ask: () -> USBTransfer) async -> USBTransfer {
        var transfer = ask()
        var wakes = self.wakes.stream.makeAsyncIterator()
        while transfer == .pending {
            _ = await wakes.next()
            transfer = ask()
        }
        return transfer
    }

    func configured(_ connection: FakeUSBHostConnection) async throws -> USBPassthroughDevice {
        let device = try device(connection)
        #expect(await answer { device.controlTransfer(Self.setConfiguration, data: Data()) } == .completed(Data()))
        return device
    }

    static func requests(_ calls: [FakeUSBHostConnection.Call]) -> [USBDeviceRequest] {
        calls.compactMap { call in
            if case .request(let request, _) = call { request } else { nil }
        }
    }

    // MARK: - Descriptors and standard requests

    @Test func servesTheDeviceAndConfigurationDescriptorsFromTheMacsCopy() throws {
        let connection = FakeUSBHostDevices.securityKey()
        let device = try device(connection)
        #expect(device.controlTransfer(Self.getDevice, data: Data()) == .completed(connection.deviceDescriptor))
        #expect(
            device.controlTransfer(USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 8), data: Data())
                == .completed(connection.deviceDescriptor.prefix(8)))
        let configuration = try #require(connection.configurationDescriptor(at: 0))
        #expect(
            device.controlTransfer(USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: 9), data: Data())
                == .completed(configuration.prefix(9)))
        #expect(
            device.controlTransfer(
                USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: 0xFFFF), data: Data())
                == .completed(configuration))
        #expect(
            device.controlTransfer(USBSetup(requestType: 0x80, request: 0x06, value: 0x0201, length: 9), data: Data())
                == .stalled, "no second configuration")
        #expect(connection.calls.isEmpty, "nothing reached the device")
        #expect(device.speed == 1, "full speed")
        #expect(try self.device(FakeUSBHostDevices.flashDrive()).speed == 4, "SuperSpeed")
    }

    @Test func neverForwardsWhatTheMacsLinkAndStackOwn() throws {
        let connection = FakeUSBHostDevices.flashDrive()
        let device = try device(connection)
        let local: [(USBSetup, Data)] = [
            (USBSetup(requestType: 0x00, request: 0x05, value: 3), Data()),
            (USBSetup(requestType: 0x00, request: 0x30, length: 6), Data(count: 6)),
            (USBSetup(requestType: 0x00, request: 0x31, value: 40), Data()),
            (USBSetup(requestType: 0x00, request: 0x03, value: 48), Data()),
            (USBSetup(requestType: 0x00, request: 0x03, value: 1), Data()),
        ]
        for (setup, data) in local {
            #expect(device.controlTransfer(setup, data: data) == .completed(Data()), "\(setup)")
        }
        #expect(device.isRemoteWakeupEnabled)
        #expect(device.controlTransfer(USBSetup(requestType: 0x00, request: 0x03, value: 2), data: Data()) == .stalled)
        #expect(device.controlTransfer(USBSetup(requestType: 0x00, request: 0x09, value: 5), data: Data()) == .stalled)
        #expect(
            device.controlTransfer(USBSetup(requestType: 0x80, request: 0x08, length: 1), data: Data())
                == .completed(Data([0])))
        #expect(connection.calls.isEmpty)
    }

    // A reply the device's own state gives, or the device sends, is at most wLength: none for a length of 0.
    @Test func cutsEveryReplyToItsLength() async throws {
        let connection = FakeUSBHostDevices.securityKey()
        let device = try await configured(connection)
        let getConfiguration = USBSetup(requestType: 0x80, request: 0x08, length: 0)
        #expect(device.controlTransfer(getConfiguration, data: Data()) == .completed(Data()))
        let getInterface = USBSetup(requestType: 0x81, request: 0x0A, index: 0, length: 0)
        #expect(device.controlTransfer(getInterface, data: Data()) == .completed(Data()))
        let string = USBSetup(requestType: 0x80, request: 0x06, value: 0x0302, length: 4)
        connection.answer(USBDeviceRequest(string), with: .success(Data(repeating: 0x41, count: 18)))
        let reply = await answer { device.controlTransfer(string, data: Data()) }
        #expect(reply == .completed(Data(repeating: 0x41, count: 4)))
    }

    @Test func forwardsStringsAndClassAndVendorRequests() async throws {
        let connection = FakeUSBHostDevices.securityKey()
        let device = try device(connection)
        let string = USBSetup(requestType: 0x80, request: 0x06, value: 0x03EE, index: 0, length: 18)
        // The Microsoft OS string descriptor Windows reads at a device's first connection.
        var signature: [UInt8] = [18, 3]
        for unit in "MSFT100".utf16 {
            signature += [UInt8(unit), 0]
        }
        connection.answer(USBDeviceRequest(string), with: .success(Data(signature + [0x20, 0])))
        let reply = await answer { device.controlTransfer(string, data: Data()) }
        guard case .completed(let bytes) = reply else {
            Issue.record("\(reply)")
            return
        }
        #expect(bytes.count == 18 && bytes[1] == 3)
        let vendor = USBSetup(requestType: 0x41, request: 0x01, value: 2, index: 1, length: 3)
        #expect(await answer { device.controlTransfer(vendor, data: Data([1, 2, 3])) } == .completed(Data()))
        #expect(connection.calls.contains(.request(USBDeviceRequest(vendor), Data([1, 2, 3]))))
    }

    // MARK: - Configuration through the Mac's stack

    @Test func setConfigurationOpensEachInterfaceWithItsPipes() async throws {
        let connection = FakeUSBHostDevices.securityKey()
        let device = try await configured(connection)
        let calls = connection.calls
        #expect(calls.first == .configure(1))
        let opens = calls.filter { if case .openInterface = $0 { true } else { false } }
        #expect(opens == [.openInterface(0), .openInterface(1)])
        #expect(calls.contains(.pipe(0x81)) && calls.contains(.pipe(0x01)))
        #expect(!calls.contains(.pipe(0x82)), "alternate setting 1's endpoints wait for SET_INTERFACE")
        #expect(Self.requests(calls).isEmpty, "SET_CONFIGURATION itself goes through the stack")
        #expect(
            device.controlTransfer(USBSetup(requestType: 0x80, request: 0x08, length: 1), data: Data())
                == .completed(Data([1])))
        #expect(
            device.controlTransfer(USBSetup(requestType: 0x81, request: 0x0A, index: 1, length: 1), data: Data())
                == .completed(Data([0])))
    }

    @Test func opensAnInterfaceTheMacHadNotReadyOnceTheDeviceAnswers() async throws {
        let connection = FakeUSBHostDevices.flashDrive()
        connection.failOpens(notReady: 2)
        connection.answerStatus([.failure(.notReady)])
        _ = try await configured(connection)
        let calls = connection.calls
        #expect(calls.count { $0 == .openInterface(0) } == 3)
        #expect(Self.requests(calls) == Array(repeating: .deviceStatus, count: 3))
        let firstStatus = try #require(calls.firstIndex { $0 == .request(.deviceStatus, Data()) })
        let secondOpen = try #require(calls.indices.filter { calls[$0] == .openInterface(0) }.dropFirst().first)
        #expect(firstStatus < secondOpen, "GET_STATUS answers before the interface opens again")
    }

    @Test func givesUpOnAnInterfaceThatNeverGetsReady() async throws {
        let connection = FakeUSBHostDevices.flashDrive()
        connection.failOpens(notReady: 100)
        let device = try device(connection)
        #expect(
            await answer { device.controlTransfer(Self.setConfiguration, data: Data()) } == .failed(.transaction))
        #expect(connection.calls.count { $0 == .openInterface(0) } == USBPassthroughDevice.openAttempts)
        #expect(
            device.controlTransfer(USBSetup(requestType: 0x80, request: 0x08, length: 1), data: Data())
                == .completed(Data([0])))
    }

    @Test func aConfigurationTheMacRefusesStalls() async throws {
        let connection = FakeUSBHostDevices.flashDrive()
        connection.failConfigure(with: .stalled)
        let device = try device(connection)
        #expect(await answer { device.controlTransfer(Self.setConfiguration, data: Data()) } == .stalled)
    }

    @Test func setInterfaceSelectsTheAlternateAndTakesItsPipes() async throws {
        let connection = FakeUSBHostDevices.securityKey()
        let device = try await configured(connection)
        let select = USBSetup(requestType: 0x01, request: 0x0B, value: 1, index: 1)
        #expect(await answer { device.controlTransfer(select, data: Data()) } == .completed(Data()))
        let calls = connection.calls
        #expect(calls.contains(.selectAlternate(interface: 1, 1)))
        #expect(calls.contains(.pipe(0x82)) && calls.contains(.pipe(0x02)))
        #expect(
            device.controlTransfer(USBSetup(requestType: 0x81, request: 0x0A, index: 1, length: 1), data: Data())
                == .completed(Data([1])))
        #expect(
            device.controlTransfer(USBSetup(requestType: 0x01, request: 0x0B, value: 2, index: 1), data: Data())
                == .stalled)
    }

    @Test func clearingAHaltGoesThroughTheMacsStack() async throws {
        let connection = FakeUSBHostDevices.flashDrive()
        let device = try await configured(connection)
        let clear = USBSetup(requestType: 0x02, request: 0x01, value: 0, index: 0x81)
        #expect(await answer { device.controlTransfer(clear, data: Data()) } == .completed(Data()))
        #expect(connection.calls.contains(.clearStall(0x81)))
        #expect(Self.requests(connection.calls).isEmpty)
    }

    // MARK: - Transfers

    @Test func movesBulkDataBothWays() async throws {
        let connection = FakeUSBHostDevices.flashDrive()
        let device = try await configured(connection)
        let command = Data("USBC".utf8) + Data(count: 27)
        #expect(await answer { device.transferOut(endpoint: 2, data: command) } == .completed(Data()))
        #expect(connection.calls.contains(.write(0x02, command)))
        #expect(device.transferIn(endpoint: 1, length: 512) == .pending)
        #expect(!device.hasInput)
        let status = Data("USBS".utf8) + Data(count: 9)
        connection.send(.success(status), on: 0x81)
        #expect(await answer { device.transferIn(endpoint: 1, length: 512) } == .completed(status))
        #expect(connection.calls.count { $0 == .read(0x81, 512) } == 1, "the TD asked again took the same read")
    }

    @Test func dataForATDWithLessRoomIsBabble() async throws {
        let connection = FakeUSBHostDevices.flashDrive()
        let device = try await configured(connection)
        #expect(device.transferIn(endpoint: 1, length: 512) == .pending)
        connection.send(.success(Data(count: 512)), on: 0x81)
        var wakes = self.wakes.stream.makeAsyncIterator()
        _ = await wakes.next()
        #expect(device.hasInput, "input waits for the guest")
        #expect(device.transferIn(endpoint: 1, length: 64) == .failed(.babble))
    }

    @Test func mapsTheMacsFailuresToTheBus() async throws {
        #expect(USBPassthroughDevice.transfer(.success(Data([1]))) == .completed(Data([1])))
        #expect(USBPassthroughDevice.transfer(.failure(.stalled)) == .stalled)
        #expect(USBPassthroughDevice.transfer(.failure(.overrun)) == .failed(.babble))
        for failure: USBHostFailure in [.gone, .notResponding, .notReady, .aborted, .failed(-536_870_212)] {
            #expect(USBPassthroughDevice.transfer(.failure(failure)) == .failed(.transaction), "\(failure)")
        }
        let connection = FakeUSBHostDevices.flashDrive()
        let device = try await configured(connection)
        connection.send(.failure(.stalled), on: 0x81)
        #expect(await answer { device.transferIn(endpoint: 1, length: 13) } == .stalled)
        connection.send(.failure(.gone), on: 0x81)
        #expect(await answer { device.transferIn(endpoint: 1, length: 13) } == .failed(.transaction))
        #expect(device.transferIn(endpoint: 3, length: 13) == .failed(.transaction), "an endpoint with no pipe")
    }

    @Test func aRequestTheGuestGaveUpOnFinishesBeforeTheNext() async throws {
        let connection = FakeUSBHostDevices.flashDrive()
        connection.holdRequests()
        let device = try device(connection)
        let first = USBSetup(requestType: 0xC0, request: 0x01, length: 4)
        let second = USBSetup(requestType: 0xC0, request: 0x02, length: 4)
        #expect(device.controlTransfer(first, data: Data()) == .pending)
        #expect(device.controlTransfer(second, data: Data()) == .pending)
        #expect(Self.requests(connection.calls) == [USBDeviceRequest(first)])
        connection.completeRequest(with: .success(Data([1, 1, 1, 1])))
        var wakes = self.wakes.stream.makeAsyncIterator()
        _ = await wakes.next()
        #expect(device.controlTransfer(second, data: Data()) == .pending)
        #expect(Self.requests(connection.calls) == [USBDeviceRequest(first), USBDeviceRequest(second)])
        connection.completeRequest(with: .success(Data([2, 2, 2, 2])))
        #expect(await answer { device.controlTransfer(second, data: Data()) } == .completed(Data([2, 2, 2, 2])))
    }

    // MARK: - Reset and stop

    @Test func aPortResetDropsWhatWasUnderWay() async throws {
        let connection = FakeUSBHostDevices.flashDrive()
        let device = try await configured(connection)
        #expect(device.transferIn(endpoint: 1, length: 512) == .pending)
        device.reset()
        connection.send(.success(Data(count: 13)), on: 0x81)
        #expect(device.transferIn(endpoint: 1, length: 512) == .failed(.transaction), "no configuration, no pipe")
        #expect(
            device.controlTransfer(USBSetup(requestType: 0x80, request: 0x08, length: 1), data: Data())
                == .completed(Data([0])))
        #expect(!device.hasInput, "the read before the reset finished nothing")
        #expect(
            try await Waiting.until(on: ContinuousClock(), timeout: .seconds(5), every: .milliseconds(5)) {
                connection.calls.contains(.closeInterface(0))
            })
        #expect(connection.closes == 0, "the device stays the machine's")
    }

    @Test func stopGivesTheDeviceBackOnce() async throws {
        let connection = FakeUSBHostDevices.flashDrive()
        let device = try await configured(connection)
        device.stop()
        device.stop()
        #expect(
            try await Waiting.until(on: ContinuousClock(), timeout: .seconds(5), every: .milliseconds(5)) {
                connection.closes == 1
            })
        let calls = connection.calls
        #expect(try #require(calls.firstIndex(of: .closeInterface(0))) < #require(calls.firstIndex(of: .close)))
        #expect(device.transferIn(endpoint: 1, length: 13) == .failed(.transaction))
        #expect(device.controlTransfer(Self.getDevice, data: Data()) == .failed(.transaction))
        #expect(throws: HypervisorError.self) { try device.capture() }
    }
}
