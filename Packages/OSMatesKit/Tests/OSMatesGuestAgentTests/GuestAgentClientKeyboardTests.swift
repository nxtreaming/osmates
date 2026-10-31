import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// keyboard/layout, which the worker types on; the guest is untrusted, so only what a layout's keys can be is kept
// (ADR-0115).
extension GuestAgentClientTests {
    static func key(_ scan: Int, _ vk: Int, _ text: String, altgr: Bool = false, dead: Bool = false) -> String {
        let escaped = String(decoding: (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8), as: UTF8.self)
        return #"{"scan":\#(scan),"vk":\#(vk),"shift":false,"altgr":\#(altgr),"text":\#(escaped),"dead":\#(dead)}"#
    }

    static let space = key(0x39, 0x20, " ")

    static func reply(_ layout: String, _ keys: [String]) -> String {
        #"{"layout":"\#(layout)","source":"foreground","keys":[\#(keys.joined(separator: ","))]}"#
    }

    // The client's reading of a reply, and whether the connection stayed open.
    func layout(_ reply: String) async throws -> (GuestKeyboardLayout?, Bool) {
        let agent = try ScriptedAgent { id, method, _, _ in
            #expect(method == "keyboard/layout")
            let object = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) ?? [:]
            return .send([ScriptedAgent.result(id, object)])
        }
        let client = try await agent.connect()
        let layout = try? await client.keyboardLayout()
        return (layout, client.isConnected)
    }

    @Test func readsTheGuestsLayout() async throws {
        let (read, _) = try await layout(
            Self.reply(
                "040c040c",
                [
                    Self.key(0x10, 0x41, "a"), Self.key(0x0B, 0x30, "@", altgr: true),
                    Self.key(0x1A, 0xDD, "^", dead: true), Self.space,
                ]))
        let layout = try #require(read)
        #expect(layout.layout == "040C040C" && layout.keys.count == 4)
        #expect(
            try layout.runs(typing: "a@")
                == [KeystrokeRun(keys: [.q]), KeystrokeRun(modifiers: [.control, .rightOption], keys: [.digit0])])
    }

    // Entries no key of the map gives are dropped, not the map.
    @Test func dropsEntriesAndKeepsAtMost256() async throws {
        let (dropped, _) = try await layout(
            Self.reply(
                "04090409",
                [
                    Self.key(0x01, 0x1B, "a"), Self.key(0x1C, 0x0D, "b"), Self.key(0x1E, 0, "c"),
                    Self.key(0x1F, 0x53, "ss"), Self.key(0x20, 0x44, "\u{1B}"), Self.space,
                ]))
        #expect(dropped?.keys.count == 1)
        let (tooMany, connected) = try await layout(Self.reply("04090409", Array(repeating: Self.space, count: 257)))
        #expect(tooMany == nil && !connected)
    }

    @Test(arguments: ["0409", "zzzzzzzz", "040904090"])
    func refusesALayoutThatIsNotEightHexDigits(_ identifier: String) async throws {
        let (read, connected) = try await layout(Self.reply(identifier, [Self.space]))
        #expect(read == nil && !connected)
    }

    @Test func refusesAMapWhoseSpaceTypesNoSpace() async throws {
        let (read, connected) = try await layout(Self.reply("040C040C", [Self.key(0x39, 0x20, "^", dead: true)]))
        #expect(read == nil && !connected)
    }

    // -32007, as Linux's agent and a Windows agent that cannot tell answer.
    @Test func anUnavailableLayoutIsAFeatureTheGuestLacks() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.error(
                    id, code: -32007, message: "the agent reads the keyboard layout in Windows guests only")
            ])
        }
        let client = try await agent.connect()
        await #expect {
            _ = try await client.keyboardLayout()
        } throws: { error in
            if case .guestFeatureUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(client.isConnected)
    }
}
