import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// Where Windows mounted the shares, and files dropped on its window and dragged off it (ADR-0043).
extension GuestAgentClientTests {
    static var info: [String: Any] {
        ["hostname": "win", "operatingSystem": "Windows 11", "kernel": "26100", "addresses": [Any]()]
    }

    @Test func readsTheSharesDrive() async throws {
        let agent = try ScriptedAgent { id, method, _, _ in
            #expect(method == "guest/info")
            return .send([ScriptedAgent.result(id, Self.info.merging(["sharesRoot": "Z:\\"]) { $1 })])
        }
        let client = try await agent.connect()

        #expect(try await client.info().sharesRoot == "Z:\\")
    }

    // The guest is untrusted: a shares' drive that is not a drive's root closes the connection.
    @Test(arguments: ["Z:", "\\\\host\\s", "Z:\\work", "ZZ:\\", ""])
    func refusesASharesDriveThatIsNoDrivesRoot(root: String) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, Self.info.merging(["sharesRoot": root]) { $1 })])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.info()
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }

    @Test func dropsFilesAtAPointAndReadsTheEffect() async throws {
        let agent = try ScriptedAgent { id, method, params, _ in
            #expect(method == "drop/files")
            #expect(params["paths"] as? [String] == ["Z:\\work\\a.txt", "C:\\Users\\dat\\b.png"])
            #expect(params["x"] as? Int == 400 && params["y"] as? Int == 300)
            #expect(params.count == 3)
            return .send([ScriptedAgent.result(id, ["effect": "link"])])
        }
        let client = try await agent.connect()

        let effect = try await client.dropFiles(
            ["Z:\\work\\a.txt", "C:\\Users\\dat\\b.png"], at: DisplayPoint(x: 400, y: 300))

        #expect(effect == .link)
    }

    @Test func refusesAnEffectItDoesNotKnow() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in .send([ScriptedAgent.result(id, ["effect": "teleport"])]) }
        let client = try await agent.connect()

        await #expect(throws: (any Error).self) {
            _ = try await client.dropFiles(["Z:\\a"], at: DisplayPoint(x: 1, y: 1))
        }
    }

    @Test func takesTheFilesOfADragAtAPoint() async throws {
        let agent = try ScriptedAgent { id, method, params, _ in
            #expect(method == "drag/files")
            #expect(params["x"] as? Int == 1599 && params["y"] as? Int == 300 && params.count == 2)
            return .send([
                ScriptedAgent.result(
                    id,
                    [
                        "files": [
                            ["path": "Z:\\work\\a.txt", "folder": false, "count": 1, "bytes": 3],
                            ["path": "C:\\Users\\dat\\b", "folder": true, "count": 4, "bytes": 1024],
                        ]
                    ])
            ])
        }
        let client = try await agent.connect()

        let files = try await client.takeDraggedFiles(at: DisplayPoint(x: 1599, y: 300))

        #expect(
            files == [
                GuestDraggedFile(path: "Z:\\work\\a.txt", isFolder: false, count: 1, bytes: 3),
                GuestDraggedFile(path: "C:\\Users\\dat\\b", isFolder: true, count: 4, bytes: 1024),
            ])
    }

    // The guest is untrusted: what is no absolute path of a file, or a name taken twice, closes the connection.
    @Test(arguments: [
        ["a.txt"], ["/Users/dat/a.txt"], ["C:\\a\u{0}b"], ["C:\\"], ["C:\\a\\.."], ["C:\\a\\x.txt", "D:\\X.TXT"],
    ])
    func refusesDraggedFilesThatAreNoPaths(paths: [String]) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.result(
                    id, ["files": paths.map { ["path": $0, "folder": false, "count": 1, "bytes": 1] as [String: Any] }])
            ])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.takeDraggedFiles(at: DisplayPoint(x: 1, y: 1))
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }
}
