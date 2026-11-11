import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// What a helper reads of another Mac, and the app and `remote pair --to` of their own helper (ADR-0103).
enum PairingMessageFuzz {
    static let nonce = String(repeating: "ab", count: 32)

    static let target = FuzzTarget(
        name: "pairing-message", maximumSize: 4096,
        tokens: [
            #"{"hello":{"name":"#, #""commitment":""#, #"{"reveal":{"_0":""#, #"{"nonce":{"_0":""#, #""host":"#,
            #"{"paired":{"as":"#, #"{"kept":{"_0":true}}"#, #"{"refused":{"_0":{"code":"#, #""message":"#,
            #""version":"#, #"{"code":{"_0":"#, #""fingerprint":""#, #"{"hostPaired":{"#, #"{"keep":{"_0":"#,
            #"{"failed":{"_0":"#, nonce,
        ].map { Array($0.utf8) },
        seeds: [
            FuzzSeed("hello", Array(#"{"hello":{"commitment":"\#(nonce)","name":"Laptop"}}"#.utf8)),
            FuzzSeed("nonce", Array(#"{"nonce":{"_0":"\#(nonce)","host":"Studio"}}"#.utf8)),
            FuzzSeed("reveal", Array(#"{"reveal":{"_0":"\#(nonce)"}}"#.utf8)),
            FuzzSeed("paired", Array(#"{"paired":{"as":"Laptop"}}"#.utf8)),
            FuzzSeed("kept", Array(#"{"kept":{"_0":false}}"#.utf8)),
            FuzzSeed(
                "refused",
                Array(#"{"refused":{"_0":{"code":"deviceProtocolMismatch","message":"m","version":2}}}"#.utf8)),
            FuzzSeed(
                "progress-code", Array(#"{"code":{"_0":"042917","fingerprint":"\#(nonce)","host":"Studio"}}"#.utf8)),
            FuzzSeed("progress-keep", Array(#"{"keep":{"_0":true}}"#.utf8)),
        ]
    ) { bytes in
        let data = Data(bytes)
        if let message = try? DeviceFrames.pairing(data) {
            guard message.isWithinBounds, (try? DeviceFrames.pairing(DeviceFrames.encode(message))) == message else {
                fatalError("pairing-message: a message that does not write back as itself")
            }
        }
        if let progress = try? DeviceFrames.progress(data) {
            guard (try? DeviceFrames.progress(DeviceFrames.encode(progress))) == progress else {
                fatalError("pairing-message: progress that does not write back as itself")
            }
        }
    }
}

enum DeviceMessageFuzz {
    static let target = FuzzTarget(
        name: "device-message", maximumSize: 8192,
        tokens: [
            #"{"opened":{"host":"#, #"{"machines":{"_0":["#, #""id":""#, #""name":"#, #""state":"running""#,
            #""system":"linux""#, #""control":{"holder":"#, #""isPaused":false"#, #"{"questions":{"_0":["#,
            #"{"answered":{"_0":"#, #""failure":"#, #"{"caughtUp":{}}"#, #"{"answer":{"_0":"#, #""_1":{"deny":{}}"#,
            #"{"allow":{"duration":"session","scopes":["observe"]}}"#, #"{"open":{"_0":{"client":"#,
            #""kind":"team""#, #""key":"#, #""profile":"full""#, #""resuming":"#,
            #"{"opened":{"session":"#, #"{"refused":{"_0":"#, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
            #""viewReason":"#, #"{"signIn":{"machine":"#, #""assumingLocked":true"#, #"{"signedIn":{"machine":"#,
            #""status":"verified""#, #"{"control":{"machine":"#, #""change":"pause""#, #"{"controlled":{"machine":"#,
            #""change":"end""#, #"{"sessionUndo":{"machine":"#, #""undo":{"snapshot":"#, #""createdAt":"#,
            #""agent":"#, #""savedFirst":{"nothing":{"_0":{"volumeFull":{"path":"#, #"{"undoAgentSession":{"#,
            #""expecting":"#, #"{"undone":{"machine":"#, #""snapshot":"#, #"{"power":{"machine":"#,
            #""action":"shutDown""#, #"{"powered":{"machine":"#, "\n", "\r",
        ].map { Array($0.utf8) },
        seeds: [
            FuzzSeed("opened", Array(#"{"opened":{"host":"Studio"}}"#.utf8)),
            FuzzSeed(
                "machines",
                Array(
                    #"{"machines":{"_0":[{"control":{"holder":"“claude-code” by Anthropic PBC","isPaused":false,"name":"claude-code"},"id":"0E6A1C2B-3D4E-4F50-8A6B-7C8D9E0F1A2B","name":"dev","state":"running","system":"linux"}]}}"#
                        .utf8)),
            FuzzSeed("answered", Array(#"{"answered":{"_0":"apr-0123456789ab","failure":null}}"#.utf8)),
            FuzzSeed("caught-up", Array(#"{"caughtUp":{}}"#.utf8)),
            FuzzSeed("answer", Array(#"{"answer":{"_0":"apr-0123456789ab","_1":{"deny":{}}}}"#.utf8)),
            FuzzSeed(
                "mcp-open",
                Array(
                    #"{"open":{"_0":{"client":{"key":"cdhash:ab","kind":"adHoc","name":"agent"},"profile":"operator"}}}"#
                        .utf8)),
            FuzzSeed(
                "mcp-opened", Array(#"{"opened":{"host":"Studio","session":"0123456789abcdef0123456789abcdef"}}"#.utf8)),
            FuzzSeed("mcp-line", Array(#"{"id":1,"jsonrpc":"2.0","method":"tools/list","params":{}}"#.utf8)),
            FuzzSeed(
                "view-refused",
                Array(
                    #"{"refused":{"_0":{"code":"remoteViewUnavailable","message":"dev","viewReason":"tooManyViews"}}}"#
                        .utf8)),
            FuzzSeed("sign-in", Array(#"{"signIn":{"assumingLocked":true,"machine":"win"}}"#.utf8)),
            FuzzSeed("signed-in", Array(#"{"signedIn":{"failure":null,"machine":"win","status":"verified"}}"#.utf8)),
            FuzzSeed("control", Array(#"{"control":{"change":"pause","machine":"win"}}"#.utf8)),
            FuzzSeed("controlled", Array(#"{"controlled":{"change":"resume","failure":null,"machine":"win"}}"#.utf8)),
            FuzzSeed("end", Array(#"{"control":{"change":"end","machine":"win"}}"#.utf8)),
            FuzzSeed("session-undo", Array(#"{"sessionUndo":{"machine":"win"}}"#.utf8)),
            FuzzSeed(
                "session-undo-answer",
                Array(
                    #"{"sessionUndo":{"failure":null,"machine":"win","undo":{"agent":"claude-code","createdAt":"2033-05-18T03:33:20Z","savedFirst":{"nothing":{"_0":{"volumeLow":{"path":"/Volumes/VMs","resumesAt":1073741824}}}},"snapshot":"0E6A1C2B-3D4E-4F50-8A6B-7C8D9E0F1A2B"}}}"#
                        .utf8)),
            FuzzSeed(
                "undo",
                Array(
                    #"{"undoAgentSession":{"expecting":"0E6A1C2B-3D4E-4F50-8A6B-7C8D9E0F1A2B","machine":"win"}}"#.utf8)),
            FuzzSeed(
                "undone",
                Array(
                    #"{"undone":{"failure":{"code":"sessionSnapshotChanged","message":"m"},"machine":"win","snapshot":"0E6A1C2B-3D4E-4F50-8A6B-7C8D9E0F1A2B"}}"#
                        .utf8)),
            FuzzSeed("power", Array(#"{"power":{"action":"shutDown","machine":"win"}}"#.utf8)),
            FuzzSeed("powered", Array(#"{"powered":{"action":"start","failure":null,"machine":"win"}}"#.utf8)),
        ]
    ) { bytes in
        let data = Data(bytes)
        if let event = try? DeviceFrames.event(data) {
            guard event.isWithinBounds, (try? DeviceFrames.event(DeviceFrames.encode(event))) == event else {
                fatalError("device-message: an event that does not write back as itself")
            }
        }
        if let request = try? DeviceFrames.eventRequest(data) {
            guard (try? DeviceFrames.eventRequest(DeviceFrames.encode(request))) == request else {
                fatalError("device-message: an answer that does not write back as itself")
            }
        }
        if let control = try? DeviceFrames.viewControl(data) {
            guard control.isWithinBounds, (try? DeviceFrames.viewControl(DeviceFrames.encode(control))) == control
            else {
                fatalError("device-message: a view's opening that does not write back as itself")
            }
        }
        if let control = try? DeviceFrames.mcpControl(data) {
            if case .open(let hello) = control, hello.checked == nil {
                fatalError("device-message: an open whose client is not a program's")
            }
        }
        if DeviceFrames.isMCPLine(data) {
            guard !data.contains(UInt8(ascii: "\n")), String(data: data, encoding: .utf8) != nil else {
                fatalError("device-message: a line passed on that is not one line of UTF-8")
            }
        }
    }
}
