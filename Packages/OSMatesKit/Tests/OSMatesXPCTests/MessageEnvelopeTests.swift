import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing
import XPC

@testable import OSMatesXPC

@Suite struct MessageEnvelopeTests {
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
            protectedFolders: [URL(filePath: "/Users/me/Library/Application Support/OSMates/Machines")])
        let reply = DaemonReply.assignment(assignment)

        let decoded = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(reply, attachment: object))

        guard case .assignment(let carried) = decoded.body else { throw XPCTransportError.malformedMessage("") }
        #expect(carried == assignment)
        let attachment = try #require(decoded.attachment)
        #expect(xpc_equal(attachment, object))
    }

    // ADR-0093 point 3: the other build's enums are never read, so a body that does not decode is no error here.
    @Test func aMessageOfAnotherBuildIsAnsweredBeforeItsBodyIsRead() throws {
        var dictionary = XPCDictionary()
        dictionary[UpdateBootstrap.buildKey] = "other"
        dictionary[MessageEnvelope.bodyKey] = xpc_data_create([0xFF, 0x00], 2)

        #expect(MessageEnvelope.peek(dictionary, build: MessageEnvelope.testBuild) == .otherBuild("other"))
        #expect(MessageEnvelope.peek(XPCDictionary(), build: MessageEnvelope.testBuild) == .otherBuild(""))
    }

    @Test func twoReplacedProcessesAreNotOneBuild() {
        var dictionary = XPCDictionary()
        dictionary[UpdateBootstrap.buildKey] = AppBuild.replacedSignature

        #expect(
            MessageEnvelope.peek(dictionary, build: AppBuild.replacedSignature)
                == .otherBuild(AppBuild.replacedSignature))
    }

    @Test func aBootstrapMessageIsReadWhateverItsBuild() throws {
        let message = BootstrapMessages.message(.identity, build: "other")

        #expect(MessageEnvelope.peek(message, build: MessageEnvelope.testBuild) == .bootstrap("identity"))
        let ours = try MessageEnvelope.encode(DaemonRequest.status)
        #expect(MessageEnvelope.peek(ours, build: MessageEnvelope.testBuild) == .ours)
    }

    @Test func rejectsAMessageWithoutBody() {
        var dictionary = XPCDictionary()
        dictionary[UpdateBootstrap.buildKey] = MessageEnvelope.testBuild

        #expect(throws: XPCTransportError.self) { try MessageEnvelope.decode(DaemonRequest.self, from: dictionary) }
    }

    @Test func carriesServiceErrors() throws {
        let id = VirtualMachineID()
        let dictionary = try MessageEnvelope.encode(DaemonReply.failure(.alreadyRunning("dev")))

        guard case .failure(let error) = try MessageEnvelope.decode(DaemonReply.self, from: dictionary).body else {
            Issue.record("Expected a failure")
            return
        }
        #expect(error == .alreadyRunning("dev"))
    }
}

// A file handed to osmatesd travels as a descriptor (ADR-0047).
extension MessageEnvelopeTests {
    @Test func carriesAFileDescriptorAttachment() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-handed-\(UUID().uuidString)")
        try Data("installation media".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = HandedFile(handle: try FileHandle(forReadingFrom: url), name: "Win11_Arm64.iso")
        let request = DaemonRequest.inspectDiskImage(name: file.name)

        let decoded = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(request, attachment: MessageEnvelope.attachment(for: file)))
        let received = try MessageEnvelope.handedFile(from: decoded.attachment, name: "Win11_Arm64.iso")

        #expect(received.handle.fileDescriptor != file.handle.fileDescriptor, "the receiver has a duplicate")
        try received.handle.seek(toOffset: 0)
        #expect(try received.handle.readToEnd() == Data("installation media".utf8))
        #expect(received.name == "Win11_Arm64.iso")
    }

    @Test func refusesAnAttachmentOfAnotherType() throws {
        #expect(throws: XPCTransportError.self) {
            try MessageEnvelope.handedFile(from: xpc_string_create("not a file"), name: "Win11_Arm64.iso")
        }
        #expect(throws: XPCTransportError.self) {
            try MessageEnvelope.handedFile(from: nil, name: "Win11_Arm64.iso")
        }
    }
}

// A stream to a guest's port comes back in a reply as its socket's descriptor (ADR-0084).
extension MessageEnvelopeTests {
    @Test func carriesASocketInAReply() throws {
        var descriptors: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let sent = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)

        let decoded = try MessageEnvelope.decode(
            DaemonReply.self,
            from: MessageEnvelope.encode(DaemonReply.guestStream, attachment: MessageEnvelope.attachment(for: sent)))
        let received = try MessageEnvelope.socket(from: decoded.attachment)

        #expect(received.fileDescriptor != sent.fileDescriptor, "the receiver has a duplicate")
        try received.write(contentsOf: Data("SSH-2.0".utf8))
        #expect(try peer.read(upToCount: 7) == Data("SSH-2.0".utf8))
    }

    @Test func refusesADescriptorThatIsNoSocket() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-not-a-socket-\(UUID().uuidString)")
        try Data("x".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forReadingFrom: url)
        #expect(throws: XPCTransportError.self) {
            try MessageEnvelope.socket(from: MessageEnvelope.attachment(for: file))
        }
        #expect(throws: XPCTransportError.self) { try MessageEnvelope.socket(from: xpc_string_create("socket")) }
        #expect(throws: XPCTransportError.self) { try MessageEnvelope.socket(from: nil) }
    }
}

// Another app's machine travels as an array of descriptors in its files' order, with its entries (ADR-0117).
extension MessageEnvelopeTests {
    static func source(_ count: Int) throws -> HandedSource {
        let files = try (0..<count).map { index in
            let url = FileManager.default.temporaryDirectory.appending(path: "osmates-source-\(UUID().uuidString)")
            try Data("file \(index)".utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            return HandedFile(handle: try FileHandle(forReadingFrom: url), name: "disk-\(index).vmdk")
        }
        return HandedSource(
            folder: "/Users/me/Windows 11", chosen: files.first?.name,
            entries: files.map(\.name) + ["Windows 11.vmx.lck"], files: files)
    }

    @Test(arguments: [3, 1024]) func carriesASourceOfDescriptors(_ count: Int) throws {
        HandedFiles.raiseOpenFileLimit()
        let source = try Self.source(count)
        defer { source.closeAll() }
        let shape = HandedSourceShape(source)
        let request = DaemonRequest.startJob(.resumeCreation("win"), source: shape)
        let decoded = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(request, attachment: MessageEnvelope.attachment(for: source)))
        let received = try MessageEnvelope.handedSource(from: decoded.attachment, shape: shape)
        defer { received.closeAll() }
        #expect(received.entries == source.entries && received.chosen == source.chosen)
        #expect(received.folder == source.folder && received.files.map(\.name) == source.files.map(\.name))
        try received.files[count - 1].handle.seek(toOffset: 0)
        #expect(try received.files[count - 1].handle.readToEnd() == Data("file \(count - 1)".utf8))
    }

    @Test func refusesMoreThan1024DescriptorsOrAnotherCount() throws {
        let source = try Self.source(2)
        defer { source.closeAll() }
        var shape = HandedSourceShape(source)
        shape.files = (0...1024).map { "d\($0)" }
        #expect(throws: XPCTransportError.self) {
            try MessageEnvelope.handedSource(from: MessageEnvelope.attachment(for: source), shape: shape)
        }
        shape.files = ["one"]
        #expect(throws: XPCTransportError.self) {
            try MessageEnvelope.handedSource(from: MessageEnvelope.attachment(for: source), shape: shape)
        }
    }

}
