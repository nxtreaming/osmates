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
        let reply = DaemonReply.assignment(
            MachineAssignment(spec: spec, sharedNetwork: NetworkLease(networkName: "lab")))

        let decoded = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(reply, attachment: object))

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
}
