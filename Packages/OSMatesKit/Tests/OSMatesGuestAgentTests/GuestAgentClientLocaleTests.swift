import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesGuestAgent

// locale/get and locale/set of a macOS guest: only wrong types, more than 16 languages and strings past their bounds
// close the connection; other strings stay the guest's, which surfaces mark (ADR-0102, ADR-0125).
extension GuestAgentClientTests {
    static var dvorak: [String: Any] {
        [
            "timeZone": "Europe/London", "user": "ana", "languages": ["en-US", "en-GB"], "locale": "en_GB",
            "inputSource": "com.apple.keylayout.Dvorak", "inputSourceKind": "layout",
            "layout": "com.apple.keylayout.Dvorak", "keyboardType": 40, "keyboardKind": "ansi",
        ]
    }

    // The client's reading of a reply, and whether the connection stayed open.
    func locale(_ reply: [String: Any], method: String = "locale/get") async throws -> (GuestLocaleState?, Bool) {
        let json = try JSONSerialization.data(withJSONObject: reply)
        let agent = try ScriptedAgent { id, asked, _, _ in
            #expect(asked == method)
            return .send([ScriptedAgent.result(id, (try? JSONSerialization.jsonObject(with: json)) ?? [:])])
        }
        let client = try await agent.connect()
        let state =
            method == "locale/get"
            ? try? await client.locale() : try? await client.setLocale(FakeHostLocale.london).state
        return (state, client.isConnected)
    }

    @Test func readsTheLocale() async throws {
        let (state, connected) = try await locale(Self.dvorak)
        #expect(connected)
        #expect(
            state
                == GuestLocaleState(
                    timeZone: "Europe/London", user: "ana", languages: ["en-US", "en-GB"], locale: "en_GB",
                    inputSource: "com.apple.keylayout.Dvorak", inputSourceKind: .layout,
                    layout: "com.apple.keylayout.Dvorak", keyboardType: 40, keyboardKind: .ansi))
        let (zoneAlone, _) = try await locale(["timeZone": "Europe/London"])
        #expect(zoneAlone == GuestLocaleState(timeZone: "Europe/London"))
    }

    // Printable or not, within its bound a string stays the guest's; a kind OSMates does not know counts as none.
    @Test func keepsStrangeButBoundedValues() async throws {
        var reply = Self.dvorak
        reply["layout"] = "com.apple.keylayout.<b>\u{1B}[2J"
        reply["locale"] = "en_GB\u{202E}"
        reply["inputSourceKind"] = "palette"
        reply["keyboardKind"] = "dvorak"
        let (state, connected) = try await locale(reply)
        #expect(connected)
        #expect(state?.layout == "com.apple.keylayout.<b>\u{1B}[2J" && state?.locale == "en_GB\u{202E}")
        #expect(state?.inputSourceKind == nil && state?.keyboardKind == nil)
        #expect(state.map { MacKeyMap.isLayoutID($0.layout ?? "") } == false)
    }

    @Test func closesOnlyOnWrongTypesAndOversizeValues() async throws {
        let closing: [[String: Any]] = [
            Self.dvorak.merging(["languages": Array(repeating: "en", count: 17)]) { $1 },
            Self.dvorak.merging(["languages": "en-US"]) { $1 },
            Self.dvorak.merging(["timeZone": String(repeating: "Z", count: 65)]) { $1 },
            Self.dvorak.merging(["layout": String(repeating: "a", count: 129)]) { $1 },
            Self.dvorak.merging(["locale": String(repeating: "e", count: 65)]) { $1 },
            Self.dvorak.merging(["languages": [String(repeating: "e", count: 36)]]) { $1 },
            Self.dvorak.merging(["keyboardType": 300]) { $1 },
            Self.dvorak.merging(["user": ""]) { $1 },
            ["user": "ana"],
        ]
        for reply in closing {
            let (state, connected) = try await locale(reply)
            #expect(state == nil && !connected, "\(reply)")
        }
    }

    @Test func setsTheLocaleAndReportsWhatWasMissing() async throws {
        let asked = Mutex(Data())
        var reply = Self.dvorak
        reply["notSet"] = [
            "timeZone": NSNull(), "systemLanguage": "en", "keyboardLayouts": ["com.apple.keylayout.Dvorak"],
        ]
        let answer = try JSONSerialization.data(withJSONObject: reply)
        let agent = try ScriptedAgent { id, method, params, _ in
            #expect(method == "locale/set")
            let json = (try? JSONSerialization.data(withJSONObject: params)) ?? Data()
            asked.withLock { $0 = json }
            return .send([ScriptedAgent.result(id, (try? JSONSerialization.jsonObject(with: answer)) ?? [:])])
        }
        let client = try await agent.connect()
        let setting = try await client.setLocale(FakeHostLocale.london)
        #expect(setting.state.layout == "com.apple.keylayout.Dvorak")
        #expect(
            setting.notSet == MacOSLocale.NotSet(systemLanguage: "en", keyboardLayouts: ["com.apple.keylayout.Dvorak"]))
        let json = asked.withLock { $0 }
        let params = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(params["timeZone"] as? String == "Europe/London" && params["systemLanguage"] as? String == "en")
        #expect(params["languages"] as? [String] == ["en-US", "en-GB"] && params["locale"] as? String == "en_GB")
        #expect(params["keyboardLayouts"] as? [String] == ["com.apple.keylayout.Dvorak"])
        #expect(Set(params.keys) == ["timeZone", "systemLanguage", "languages", "locale", "keyboardLayouts"])

        var tooMany = Self.dvorak
        tooMany["notSet"] = ["keyboardLayouts": Array(repeating: "com.apple.keylayout.US", count: 9)]
        let (state, connected) = try await locale(tooMany, method: "locale/set")
        #expect(state == nil && !connected)
    }

    // -32601 from an agent before ADR-0125 and -32007 outside macOS: no answer, and the connection stays.
    @Test(arguments: [-32601, -32007])
    func anAgentWithoutTheMethodsCountsAsNoAnswer(_ code: Int) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: code, message: "there is no method \"locale/get\"")])
        }
        let client = try await agent.connect()
        await #expect(throws: ServiceError.self) { try await client.locale() }
        #expect(client.isConnected)
    }
}
