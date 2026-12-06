import Dispatch
import Foundation
import OSMatesExpectations
import Synchronization
import Testing
import XPC
import vmnet

@testable import OSMatesVmnet

// vmnet makes no interface in a unit test: a start's block runs when the test answers it, on the start's queue.
final class StandInInterfaces: Sendable {
    struct Start: Sendable {
        let queue: DispatchQueue
        let block: @Sendable (vmnet_return_t, xpc_object_t?) -> Void
    }

    private struct State {
        var starts: [Start] = []
        var stops = 0
        var readableCleared = 0
    }

    private let state = Mutex(State())
    // vmnet may run a start's block before the start returns its handle.
    private let answersBeforeTheHandle: Bool

    init(answersBeforeTheHandle: Bool = false) {
        self.answersBeforeTheHandle = answersBeforeTheHandle
    }

    var functions: VmnetInterfaceFunctions {
        VmnetInterfaceFunctions(
            start: { _, _, queue, block in
                let start = Start(queue: queue, block: block)
                if self.answersBeforeTheHandle {
                    Self.answer(start, .VMNET_SUCCESS)
                } else {
                    self.state.withLock { $0.starts.append(start) }
                }
                return OpaquePointer(bitPattern: 0x5EED)
            },
            onReadable: { _, readable in
                if readable == nil {
                    self.state.withLock { $0.readableCleared += 1 }
                }
            },
            read: { _, _, _ in .VMNET_FAILURE },
            write: { _, _, _ in .VMNET_FAILURE },
            stop: { _, queue, stopped in
                self.state.withLock { $0.stops += 1 }
                queue.async { stopped(.VMNET_SUCCESS) }
                return .VMNET_SUCCESS
            })
    }

    var waiting: Int { state.withLock { $0.starts.count } }
    var stops: Int { state.withLock { $0.stops } }
    var readableCleared: Int { state.withLock { $0.readableCleared } }

    func answerStarts(_ status: vmnet_return_t) {
        let starts = state.withLock { state in
            defer { state.starts = [] }
            return state.starts
        }
        for start in starts {
            start.queue.async { Self.answer(start, status) }
        }
    }

    // What vmnet gives a started interface: its largest frame and how many packets a read or a write takes.
    private static func answer(_ start: Start, _ status: vmnet_return_t) {
        guard status == .VMNET_SUCCESS else { return start.block(status, nil) }
        let parameters = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(parameters, vmnet_max_packet_size_key, 1514)
        xpc_dictionary_set_uint64(parameters, vmnet_read_max_packets_key, 32)
        xpc_dictionary_set_uint64(parameters, vmnet_write_max_packets_key, 32)
        start.block(status, parameters)
    }
}

// ADR-0078 point 1, with a start that answers after OSMates stopped waiting, as a hung sharing service does later.
@Suite(.timeLimit(.minutes(1))) struct VmnetInterfaceStartTests {
    // No probe within a test: a call after one that passed its limit fails at once.
    static let timing = VmnetCalls.Timing(probeAfter: .seconds(60), retryDelay: .milliseconds(10), unansweredLimit: 4)

    func expectsTheNextCallToRun(on calls: VmnetCalls) async throws {
        let value = try await calls.call(.createNetwork, within: .seconds(5)) {
            (answer: @escaping VmnetCallsTests.Answer) in answer(.success(9))
        }
        #expect(value == 9)
    }

    // An async let keeps its value to the end of its scope: the interface goes as this returns.
    static func frameSize(
        answeredBy interfaces: StandInInterfaces, _ start: @escaping @Sendable () async throws -> VmnetInterface
    ) async throws -> Int {
        async let started = start()
        try await eventually(every: .milliseconds(5)) { interfaces.waiting > 0 }
        interfaces.answerStarts(.VMNET_SUCCESS)
        let interface = try await started
        #expect(interfaces.stops == 0, "a running interface is not stopped")
        return interface.maximumFrameSize
    }

    @Test func aStartInTimeIsStoppedOnceItIsLetGo() async throws {
        let (networks, interfaces) = (StandInNetworks(), StandInInterfaces())
        let calls = VmnetCalls(timing: Self.timing)
        let frameSize = try await Self.frameSize(answeredBy: interfaces) {
            try await calls.interface(
                on: networks.network("lab"), offloads: .none, within: .seconds(5), functions: interfaces.functions)
        }
        #expect(frameSize == 1514)
        try await networks.untilReleased(["lab"])
        #expect(interfaces.stops == 1 && interfaces.readableCleared == 1)
    }

    @Test func aBlockBeforeTheHandleStillAnswers() async throws {
        let (networks, interfaces) = (StandInNetworks(), StandInInterfaces(answersBeforeTheHandle: true))
        let calls = VmnetCalls(timing: Self.timing)
        let interface = try await calls.interface(
            on: networks.network("early"), offloads: .checksumAndSegmentation, within: .seconds(5),
            functions: interfaces.functions)
        #expect(interface.maximumFrameSize == 1514)
    }

    // The late interface stops as it is let go, and its answer ends the wait that held the process's other calls.
    @Test func aStartThatAnswersAfterItsLimitIsStoppedAndEndsTheWait() async throws {
        let (networks, interfaces) = (StandInNetworks(), StandInInterfaces())
        let calls = VmnetCalls(timing: Self.timing)
        await #expect(throws: VmnetError.noAnswer(.startInterface, after: .milliseconds(50))) {
            try await calls.interface(
                on: networks.network("late"), offloads: .none, within: .milliseconds(50),
                functions: interfaces.functions)
        }
        await #expect(throws: VmnetError.self) {
            try await calls.call(.createNetwork, within: .seconds(5)) {
                (answer: @escaping VmnetCallsTests.Answer) in answer(.success(1))
            }
        }
        #expect(networks.released.isEmpty, "vmnet holds the start's block, and the block the network")

        interfaces.answerStarts(.VMNET_SUCCESS)
        try await networks.untilReleased(["late"])
        #expect(interfaces.stops == 1 && interfaces.readableCleared == 1)
        try await expectsTheNextCallToRun(on: calls)
    }

    // A start that fails, in time or not, has nothing to stop.
    @Test func aStartThatFailsAfterItsLimitStopsNothing() async throws {
        let (networks, interfaces) = (StandInNetworks(), StandInInterfaces())
        let calls = VmnetCalls(timing: Self.timing)
        await #expect(throws: VmnetError.noAnswer(.startInterface, after: .milliseconds(50))) {
            try await calls.interface(
                on: networks.network("refused"), offloads: .none, within: .milliseconds(50),
                functions: interfaces.functions)
        }
        interfaces.answerStarts(.VMNET_SHARING_SERVICE_BUSY)
        try await networks.untilReleased(["refused"])
        #expect(interfaces.stops == 0 && interfaces.readableCleared == 0)
        try await expectsTheNextCallToRun(on: calls)
    }
}
