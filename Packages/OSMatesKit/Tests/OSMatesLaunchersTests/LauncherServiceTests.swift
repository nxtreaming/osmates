import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
@testable import OSMatesLaunchers
import OSMatesSeamlessWire
import Security
import Synchronization
import Testing
import XPC

// The launcher service over a real XPC session, on an anonymous listener: this test's own process stands for a
// launcher, known by its code directory hash, as a launcher's message reaches osmatesd (ADR-0249 point 13).
@Suite(.timeLimit(.minutes(1))) struct LauncherServiceTests {
    let machine = LauncherMachine(
        id: VirtualMachineID(UUID(uuidString: "6F1C2B4E-0000-4000-8000-0000000000D4")!), name: "win",
        bundle: URL(filePath: "/library/win.osmate"), launchersOn: true)
    let notepad = TestApp("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", name: "Notepad", shade: 0x40)
    let files = FakeLauncherFiles()
    let opened = Opened()

    final class Opened: Sendable {
        let calls = Mutex<[String]>([])
        let logged = Mutex<[String]>([])
    }
    // An endpoint the fake worker hands out.
    let worker = XPCListener(incomingSessionHandler: { $0.reject(reason: "a test's") })

    static func ownCodeDirectoryHash() throws -> String {
        var running: SecCode?
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
            SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code,
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &information)
                == errSecSuccess,
            let unique = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
        else { throw CocoaError(.featureUnsupported) }
        return unique.hexText
    }

    func service(hash: String, build: String = "b1") throws -> LauncherService {
        let record = LauncherRecord(
            app: notepad.app.id, name: "Notepad", file: "Notepad",
            identifier: LauncherNaming.bundleIdentifier(machine: machine.id, app: notepad.app.id),
            codeDirectoryHash: hash, build: build, icon: notepad.app.icon)
        try files.saveIndex(LauncherIndex(folder: "win", launchers: [record]), in: machine.bundle)
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let launchers = Launchers(files: files, machines: FakeLauncherMachines([machine]), build: "b1")
        let (opened, endpoint) = (opened, worker.endpoint)
        return try LauncherService(
            service: nil, launchers: launchers,
            open: { id, app, wasOpened in
                opened.calls.withLock { $0.append("\(id) \(app) \(wasOpened)") }
                return SeamlessEndpoint(endpoint)
            }, log: { line in opened.logged.withLock { $0.append(line) } })
    }

    // As a launcher sends it: the request's JSON under `m`, through XPC's coder.
    func connect(to service: LauncherService, build: String = "b1") async throws -> LauncherReply {
        let session = try XPCSession(endpoint: service.endpoint)
        defer { session.cancel(reason: "done") }
        let request = LauncherRequest.connect(
            machine: machine.id.description, app: notepad.app.id, build: build, opened: true)
        let message = LauncherMessage(m: String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try session.send(message) { (result: Result<LauncherReply, any Error>) in
                    continuation.resume(with: result)
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    // The reply, or why the service ended the session.
    func reply(from service: LauncherService, build: String = "b1") async throws -> LauncherReply {
        do {
            return try await connect(to: service, build: build)
        } catch {
            Issue.record("\(error): \(opened.logged.withLock { $0 })")
            throw error
        }
    }

    func answer(of reply: LauncherReply) throws -> LauncherAnswer {
        try JSONDecoder().decode(LauncherAnswer.self, from: Data(reply.m.utf8))
    }

    @Test func theLauncherItNamesGetsTheWorkersEndpoint() async throws {
        let service = try service(hash: try Self.ownCodeDirectoryHash())
        let reply = try await reply(from: service)
        #expect(try answer(of: reply) == .endpoint)
        #expect(reply.e != nil)
        #expect(opened.calls.withLock { $0 } == ["\(machine.id) \(notepad.app.id) true"])
    }

    @Test func anotherProcessEndsItsSession() async throws {
        let service = try service(hash: String(repeating: "0", count: 40))
        await #expect(throws: (any Error).self) { _ = try await connect(to: service) }
        #expect(opened.calls.withLock { $0 }.isEmpty)
    }

    @Test func aLauncherOfAnotherBuildIsWrittenAgainAndToldSo() async throws {
        let service = try service(hash: try Self.ownCodeDirectoryHash(), build: "b0")
        let reply = try await reply(from: service, build: "b0")
        #expect(try answer(of: reply) == .rewritten)
        #expect(files.writes.map(\.build) == ["b1"])
        #expect(opened.calls.withLock { $0 }.isEmpty)
    }

    @Test func theWiresKeysAreTheServicesAndTheBootstraps() throws {
        #expect(WireKeys.launcherService == UpdateBootstrap.launcherService)
        let keys = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(LauncherMessage(m: "x"))) as? [String: String]
        #expect(keys == [WireKeys.message: "x"])
        #expect(LauncherStore.templateName == "OSMates App.app")
    }
}

