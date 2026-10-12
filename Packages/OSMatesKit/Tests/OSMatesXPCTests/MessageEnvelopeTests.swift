import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing
import XPC

@testable import OSMatesXPC

@Suite struct MessageEnvelopeTests {
    @Test func roundTripsARequestWithoutAttachment() throws {
        let id = VirtualMachineID()
        let dictionary = try MessageEnvelope.encode(DaemonRequest.checkIn(id, worker: 42))
        let decoded = try MessageEnvelope.decode(DaemonRequest.self, from: dictionary)

        guard case .checkIn(let decodedID, let worker) = decoded.body else {
            Issue.record("Decoded \(decoded.body)")
            return
        }
        #expect(decodedID == id)
        #expect(worker == 42)
        #expect(decoded.attachment == nil)
    }

    @Test func carriesTheAttachmentUnchanged() throws {
        let object = xpc_string_create("serialised network")
        let spec = VirtualMachineSpec(
            name: "alpine",
            cpuCount: 1,
            memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: ""))
        )
        let assignment = MachineAssignment(
            spec: spec, sharedNetwork: NetworkLease(networkName: "lab"),
            protectedFolders: [URL(filePath: "/Users/dat/Library/Application Support/OSMates/Machines")])
        let reply = DaemonReply.assignment(assignment)

        let decoded = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(reply, attachment: object))

        guard case .assignment(let carried) = decoded.body else { throw XPCTransportError.malformedMessage("") }
        #expect(carried == assignment)
        let attachment = try #require(decoded.attachment)
        #expect(xpc_equal(attachment, object))
    }

    @Test func rejectsAnotherProtocolVersion() throws {
        var dictionary = try MessageEnvelope.encode(DaemonRequest.status)
        dictionary[MessageEnvelope.versionKey] = Int64(DaemonContract.version + 1)

        #expect(throws: XPCTransportError.incompatibleVersion(DaemonContract.version + 1)) {
            try MessageEnvelope.decode(DaemonRequest.self, from: dictionary)
        }
    }

    @Test func rejectsAMessageWithoutBody() {
        var dictionary = XPCDictionary()
        dictionary[MessageEnvelope.versionKey] = Int64(DaemonContract.version)

        #expect(throws: XPCTransportError.self) { try MessageEnvelope.decode(DaemonRequest.self, from: dictionary) }
    }

    @Test func carriesServiceErrors() throws {
        let id = VirtualMachineID()
        let dictionary = try MessageEnvelope.encode(DaemonReply.failure(.alreadyRunning(id)))

        guard case .failure(let error) = try MessageEnvelope.decode(DaemonReply.self, from: dictionary).body else {
            Issue.record("Expected a failure")
            return
        }
        #expect(error == .alreadyRunning(id))
    }

    @Test func roundTripsDisplayResizes() throws {
        let display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        let request = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(
                DaemonRequest.resizeDisplay(machine: "win", width: 2880, height: 1800, scale: nil)))
        guard case .resizeDisplay(let machine, let width, let height, let scale) = request.body else {
            Issue.record("Decoded \(request.body)")
            return
        }
        #expect(machine == "win" && width == 2880 && height == 1800 && scale == nil)

        let result = DisplayResizeResult(
            display: display, outcome: .pending(reason: .noDriver(reason: "the display driver has not started")),
            guest: GuestDisplayState(width: 2880, height: 1800, dpi: 96, scale: 2))
        let reply = try MessageEnvelope.decode(
            WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.displayResize(result)))
        guard case .displayResize(let decodedResult) = reply.body else {
            Issue.record("Decoded \(reply.body)")
            return
        }
        #expect(decodedResult == result)
        let forwarded = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.resizeDisplay(display)))
        guard case .resizeDisplay(let worker) = forwarded.body else {
            Issue.record("Decoded \(forwarded.body)")
            return
        }
        #expect(worker == display)
    }

    // Shares go as settings, and their statuses back from the worker (ADR-0043).
    @Test func roundTripsShareChangesAndStatuses() throws {
        let share = SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"), readOnly: true)
        let request = try MessageEnvelope.decode(
            DaemonRequest.self, from: MessageEnvelope.encode(DaemonRequest.changeSetting(.share(share), machine: "win"))
        )
        guard case .changeSetting(.share(let decoded), let machine) = request.body else {
            Issue.record("Decoded \(request.body)")
            return
        }
        #expect(decoded == share && machine == "win")
        let unshare = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.apply(.unshare(name: "work"))))
        guard case .apply(.unshare(let name)) = unshare.body else {
            Issue.record("Decoded \(unshare.body)")
            return
        }
        #expect(name == "work")
        let statuses = [ShareStatus(share: share, problem: "the worker cannot open it")]
        let reply = try MessageEnvelope.decode(
            WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.shares(statuses)))
        guard case .shares(let decodedStatuses) = reply.body else {
            Issue.record("Decoded \(reply.body)")
            return
        }
        #expect(decodedStatuses == statuses)
    }
}
