import Foundation
import JavaScriptCore
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import Testing

@testable import OSMatesRemote

// The page's keys, commands and words, run in JavaScriptCore against the app's own (ADR-0048, ADR-0174).
@MainActor @Suite(.timeLimit(.minutes(1))) struct WebControlScriptTests {
    let context: JSContext

    init() throws {
        context = try #require(JSContext())
        context.evaluateScript(WebScript.source)
        #expect(context.exception == nil, "\(String(describing: context.exception))")
    }

    func run(_ script: String) -> JSValue {
        let value = context.evaluateScript(script)
        #expect(context.exception == nil, "\(script): \(String(describing: context.exception))")
        context.exception = nil
        return value ?? JSValue(undefinedIn: context)
    }

    func strings(_ script: String) -> [String] {
        (try? JSONDecoder().decode([String].self, from: Data((run(script).toString() ?? "[]").utf8))) ?? []
    }

    static func literal(_ text: String?) -> String {
        guard let text else { return "null" }
        return String(decoding: (try? JSONEncoder().encode(text)) ?? Data(#""""#.utf8), as: UTF8.self)
    }

    // MARK: - Keys

    // `flags` stands for a browser whose modifier state disagrees, as after a release that went to another window.
    enum Event {
        case down(Key, characters: String? = nil, flags: Set<KeyModifier>? = nil)
        case again(Key)
        case up(Key)
        case pointer(MouseButton?)
        case secondaryClick
        case buttonUp(MouseButton)
        case captureEnded
    }

    static func sides(_ modifiers: Set<KeyModifier>) -> Set<Key> {
        Set(
            modifiers.flatMap { modifier -> [Key] in
                switch modifier {
                case .shift: [.shift, .rightShift]
                case .control: [.control, .rightControl]
                case .option: [.option, .rightOption]
                case .command: [.command, .rightCommand]
                }
            })
    }

    static func describe(_ steps: [KeyRouter<String>.Step]) -> String {
        steps.compactMap { step in
            guard case .key(let transition, _) = step else { return nil }
            return (transition.isDown ? "↓" : "↑") + transition.key.rawValue
        }.joined(separator: " ")
    }

    // Each event's steps through the Swift router and the page's, with the browser's modifier flags at the event.
    func compare(style: ShortcutProfile?, system: GuestOperatingSystem?, _ events: [Event]) {
        var router = KeyRouter<String>(style: style, system: system, watchesReleaseChord: false)
        var down = Set<KeyModifier>()
        var expected: [String] = []
        let styleName = style.map { "'\($0.rawValue)'" } ?? "null"
        var script = """
            (() => { const r = OSM.keyRouter(\(styleName), \(Self.literal(system?.rawValue))), out = [];
              const said = (steps) => steps.map((s) => (s.kind === "keyDown" ? "↓" : "↑") + s.key).join(" ");

            """
        func flags(_ set: Set<Key>) -> String {
            "[" + set.sorted { $0.rawValue < $1.rawValue }.map { "'\($0.rawValue)'" }.joined(separator: ",") + "]"
        }
        for event in events {
            switch event {
            case .down(let key, let characters, let override):
                let modifierEvent = key.modifier != nil || key == .capsLock
                if let modifier = key.modifier { down.insert(modifier) }
                let mac = Self.sides(override ?? down)
                let routed: KeyRouter<String>.Event =
                    modifierEvent
                    ? .modifier(key, isDown: true)
                    : .keyDown(key, isRepeat: false, characters: characters ?? Self.typed(key))
                expected.append(Self.describe(router.route(routed, "", macModifiers: mac).steps))
                let js =
                    modifierEvent
                    ? "{ type: 'modifier', key: '\(key.rawValue)', down: true }"
                    : "{ type: 'keyDown', key: \(Self.literal(key.rawValue)), repeat: false, "
                        + "characters: \(Self.literal(characters ?? Self.typed(key))) }"
                script += "out.push(said(r.route(\(js), \(flags(mac))))); "
            case .again(let key):
                let mac = Self.sides(down)
                let routed = KeyRouter<String>.Event.keyDown(key, isRepeat: true, characters: Self.typed(key))
                expected.append(Self.describe(router.route(routed, "", macModifiers: mac).steps))
                script += "out.push(said(r.route({ type: 'keyDown', key: \(Self.literal(key.rawValue)), repeat: true, "
                script += "characters: \(Self.literal(Self.typed(key))) }, \(flags(mac))))); "
            case .up(let key):
                let modifierEvent = key.modifier != nil || key == .capsLock
                if let modifier = key.modifier { down.remove(modifier) }
                let mac = Self.sides(down)
                let routed: KeyRouter<String>.Event = modifierEvent ? .modifier(key, isDown: false) : .keyUp(key)
                expected.append(Self.describe(router.route(routed, "", macModifiers: mac).steps))
                let js =
                    modifierEvent
                    ? "{ type: 'modifier', key: '\(key.rawValue)', down: false }"
                    : "{ type: 'keyUp', key: \(Self.literal(key.rawValue)) }"
                script += "out.push(said(r.route(\(js), \(flags(mac))))); "
            case .pointer(let button):
                let mac = Self.sides(down)
                expected.append(Self.describe(router.route(.pointer(button), "", macModifiers: mac).steps))
                let name = button.map { "'\($0.rawValue)'" } ?? "null"
                script += "out.push(said(r.route({ type: 'pointer', button: \(name) }, \(flags(mac))))); "
            case .secondaryClick:
                let mac = Self.sides(down)
                let isSecondary = router.isSecondaryClick(eventModifiers: mac)
                expected.append(
                    "\(isSecondary) " + Self.describe(router.route(.secondaryClick, "", macModifiers: mac).steps))
                script += "out.push(r.isSecondaryClick(\(flags(mac))) + ' ' + "
                script += "said(r.route({ type: 'secondaryClick' }, \(flags(mac))))); "
            case .buttonUp(let button):
                router.buttonUp(button)
                expected.append("")
                script += "r.buttonUp('\(button.rawValue)'); out.push(''); "
            case .captureEnded:
                let held = router.captureEnded()
                expected.append(
                    (held.keys.map(\.rawValue) + held.buttons.map(\.rawValue)).joined(separator: " "))
                script += "{ const h = r.captureEnded(); out.push(h.keys.concat(h.buttons).join(' ')); } "
            }
        }
        script += "return JSON.stringify(out); })()"
        #expect(strings(script) == expected, "\(String(describing: style)) \(String(describing: system)) \(events)")
    }

    static func typed(_ key: Key) -> String? {
        key.rawValue.count == 1 ? key.rawValue : nil
    }

    @Test func keysGoAsTheMachineWindowsKeyRouterSendsThem() {
        let windows: [[Event]] = [
            // ⌘C is Ctrl+C, and C goes up with Command, since a Mac's browser gives no release for it.
            [.down(.command), .down(.c), .up(.command), .up(.c)],
            [.down(.command), .down(.tab), .up(.tab), .down(.tab), .up(.tab), .up(.command)],
            [.down(.command), .down(.space), .up(.space), .up(.command)],
            [.down(.command), .down(.q, characters: "q"), .up(.q), .up(.command)],
            [.down(.command), .down(.a, characters: "q"), .up(.a), .up(.command)],
            [.down(.command), .up(.command)],
            [.down(.control), .down(.a), .up(.a), .up(.control)],
            [.down(.control), .down(.option), .up(.option), .up(.control)],
            [.down(.shift), .down(.a), .again(.a), .up(.a), .up(.shift)],
            [.down(.command), .pointer(.left), .buttonUp(.left), .up(.command)],
            [.down(.command), .down(.c), .down(.x, flags: []), .up(.x)],
            [.down(.command), .down(.rightCommand), .down(.c), .up(.command), .up(.rightCommand)],
            [.down(.control), .down(.command), .down(.c), .up(.c), .up(.command), .up(.control)],
            [.down(.option), .down(.command), .down(.tab), .up(.tab), .up(.command), .up(.option)],
            [.down(.shift), .down(.a), .pointer(.left), .captureEnded],
        ]
        for events in windows {
            compare(style: .mac, system: .windows, events)
        }
        let linux: [[Event]] = [
            [.down(.command), .down(.q, characters: "q"), .up(.q), .up(.command)],
            [.down(.control), .up(.control)],
            [.down(.control), .secondaryClick, .buttonUp(.right), .up(.control)],
            [.down(.capsLock), .down(.a), .up(.a), .up(.capsLock)],
            [.down(.control), .down(.control, flags: []), .up(.control)],
        ]
        for events in linux {
            compare(style: .mac, system: .linux, events)
        }
        let pc: [[Event]] = [
            [.down(.command), .up(.command)],
            [.down(.command), .down(.e), .up(.e), .up(.command)],
            [.down(.command), .pointer(nil), .up(.command)],
            [.down(.control), .secondaryClick, .up(.control)],
        ]
        for events in pc {
            compare(style: .pc, system: .windows, events)
            compare(style: .pc, system: .linux, events)
        }
        compare(style: nil, system: .macOS, [.down(.command), .down(.c), .up(.command), .up(.c)])
        compare(style: nil, system: .macOS, [.down(.control), .secondaryClick, .up(.control), .down(.space)])
    }

    // A macOS machine gets Command as it is.
    @Test func theStyleIsTheRemoteWindowsOnAnAppleKeyboard() {
        for platform in ["MacIntel", "iPhone", "iPad"] {
            #expect(run("OSM.isApple('\(platform)')").toBool(), "\(platform)")
        }
        #expect(!run("OSM.isApple('Win32')").toBool() && !run("OSM.isApple('Linux x86_64')").toBool())
        for system in [GuestOperatingSystem.windows, .linux] {
            #expect(
                run("OSM.shortcutStyle('\(system.rawValue)', true)").toString()
                    == ShortcutProfile.effective(nil, for: system)?.rawValue)
            #expect(run("OSM.shortcutStyle('\(system.rawValue)', false)").toString() == "pc")
        }
        #expect(run("OSM.shortcutStyle('macOS', true)").isNull && run("OSM.shortcutStyle('macOS', false)").isNull)
    }

    // Browsers tell a key by its place and modifiers without their side; a Mac's tells each change of Caps Lock.
    @Test func browserEventsBecomeTheRoutersEvents() {
        func event(
            _ type: String, _ code: String, repeat isRepeat: Bool = false, typed: String = "", apple: Bool = true
        )
            -> String
        {
            run(
                "JSON.stringify(OSM.keyEvent('\(type)', '\(code)', \(isRepeat), \(Self.literal(typed)), \(apple)))"
            ).toString() ?? ""
        }
        #expect(
            event("keydown", "KeyA", typed: "a") == #"{"type":"keyDown","key":"a","repeat":false,"characters":"a"}"#)
        #expect(
            event("keydown", "KeyA", repeat: true, typed: "A")
                == #"{"type":"keyDown","key":"a","repeat":true,"characters":"A"}"#)
        #expect(
            event("keydown", "Enter", typed: "Enter")
                == #"{"type":"keyDown","key":"return","repeat":false,"characters":null}"#)
        #expect(event("keyup", "KeyA") == #"{"type":"keyUp","key":"a"}"#)
        #expect(event("keydown", "MetaRight") == #"{"type":"modifier","key":"right-command","down":true}"#)
        #expect(event("keydown", "ShiftLeft", repeat: true) == "null")
        #expect(event("keyup", "ControlLeft") == #"{"type":"modifier","key":"control","down":false}"#)
        #expect(event("keyup", "CapsLock") == #"{"type":"modifier","key":"caps-lock","down":false}"#)
        #expect(event("keyup", "CapsLock", apple: false) == "null")
        #expect(event("keydown", "CapsLock", apple: false) == #"{"type":"modifier","key":"caps-lock","down":true}"#)
        #expect(event("keydown", "Fn") == "null")
        let flags = run("JSON.stringify(OSM.flagKeys({ shiftKey: true, ctrlKey: false, altKey: true, metaKey: true }))")
        #expect(flags.toString() == #"["shift","right-shift","option","right-option","command","right-command"]"#)
        #expect(run("JSON.stringify(OSM.BUTTON_NAMES)").toString() == #"["left","right","middle","back","forward"]"#)
    }

    // MARK: - Commands

    // For each system, state and lease the page offers what the remote window's Machine menu does.
    @Test func theMachineMenuIsTheRemoteWindowsForEachStateAndLease() async throws {
        let leases: [ControlSummary?] = [
            nil, ControlSummary(holder: "“codex”", name: "codex", isPaused: false),
            ControlSummary(holder: "“codex”", name: "codex", isPaused: true),
        ]
        let states: [VirtualMachineState] = [.running, .paused, .stopped, .suspended, .failed, .starting, .stopping]
        for system in [GuestOperatingSystem.windows, .linux, .macOS] {
            for state in states {
                for lease in leases {
                    let channel = FakeViewChannel()
                    let model = RemoteMachineModel(
                        machine: RemoteMachine(id: VirtualMachineID(), name: "win", state: state, system: system),
                        on: "Studio",
                        connection: RemoteMachineModel.Connection(
                            open: { channel }, decoder: FakeFrameDecoder(admitting: true),
                            signIn: { _ in .verified }, control: { _ in }, sessionUndo: { nil },
                            undoAgentSession: { _, _ in }, power: { _ in }))
                    await model.open()
                    if let lease {
                        channel.workerSends(.lease(lease))
                        let deadline = ContinuousClock.now + .seconds(5)
                        while model.lease != lease, ContinuousClock.now < deadline {
                            try await Task.sleep(for: .milliseconds(2))
                        }
                    }
                    var expected = [
                        "\(model.startAction.rawValue)=\(model.canStart)", "suspend=\(model.canSuspend)",
                        "shutDown=\(model.canShutDown)", "takeControl=\(model.canTakeControl)",
                        "resumeAgent=\(model.canResumeAgent)", "endAgentSession=\(model.canEndAgentSession)",
                        "undoAgentSession=\(model.canUndoAgentSession)",
                    ]
                    if system == .macOS || system == .windows {
                        expected.append("signIn=\(model.canSignIn)")
                    }
                    let leaseJS =
                        lease.map { "{ holder: '“codex”', name: 'codex', paused: \($0.isPaused) }" } ?? "null"
                    let got = strings(
                        "JSON.stringify(OSM.machineCommands({ machine: { state: '\(state.rawValue)', system: "
                            + "'\(system.rawValue)' }, lease: \(leaseJS), open: true }).flat()"
                            + ".map((c) => c.action + '=' + c.enabled))")
                    #expect(got == expected, "\(system) \(state) \(String(describing: lease))")
                    model.close()
                }
            }
        }
        // Each command's title is the machine window's.
        for action in [
            MachineAction.start, .resume, .suspend, .shutDown, .takeControl, .resumeAgent, .endAgentSession,
            .undoAgentSession,
        ] {
            #expect(run("OSM.TITLES.\(action.rawValue)").toString() == action.title, "\(action)")
        }
        #expect(run("OSM.TITLES.signIn").toString() == RemoteMachineWords.signIn)
        // A view that isn't open offers only power.
        let closed = strings(
            "JSON.stringify(OSM.machineCommands({ machine: { state: 'stopped', system: 'windows' }, "
                + "lease: { name: 'c', paused: true }, open: false }).flat().filter((c) => c.enabled).map((c) => c.action))"
        )
        #expect(closed == ["start"])
    }

    // A refusal's alert is the remote window's.
    @Test func whatTheMacDidntDoIsWordedAsTheRemoteWindowWordsIt() {
        let actions: [(String, RemoteMachineModel.Action)] = [
            ("signIn", .signIn), ("takeControl", .takeControl), ("resumeAgent", .resumeAgent),
            ("endAgentSession", .endAgentSession), ("undoAgentSession", .undoAgentSession),
            ("start", .power(.start)), ("resume", .power(.start)), ("shutDown", .power(.shutDown)),
            ("suspend", .power(.suspend)),
        ]
        for (name, action) in actions {
            #expect(
                run("OSM.failureTitle('\(name)', 'win')").toString()
                    == RemoteMachineWords.failureTitle(.refused(action, ""), machine: "win"), "\(name)")
        }
        #expect(
            run("OSM.SIGN_IN_FAILED").toString() == RemoteMachineWords.failureMessage(.signInFailed, machine: "win"))
        #expect(
            run("OSM.noSessionSnapshot('win')").toString()
                == RemoteMachineWords.failureMessage(.noSessionSnapshot, machine: "win"))
    }

    // A screen that can't be sent says why and what to do, as the remote window says it, whatever the machine is named.
    @Test func aHeldViewSaysWhyAsTheRemoteWindowSaysIt() {
        for machine in ["win", "Ubuntu $& 'GNOME' $1"] {
            for reason in RemoteViewReason.allCases {
                let explanation = Explanation(ServiceError.remoteViewUnavailable(machine: machine, reason: reason))
                let got = strings(
                    "(() => { const w = OSM.heldWords(\(reason.code), \(Self.literal(machine))); "
                        + "return JSON.stringify([w.problem, w.suggestion]); })()")
                #expect(got == [explanation.problem.description, explanation.suggestion ?? ""], "\(reason)")
            }
        }
        let wayland = run("OSM.heldWords(21, 'gnome').problem").toString() ?? ""
        #expect(wayland.contains("Wayland") && wayland.contains("can't capture"))
        let login = run("OSM.heldWords(5, 'mac').problem").toString() ?? ""
        #expect(login.contains("login window") && login.contains("once someone signs in"))
    }

    // The question before Undo Agent Session is the machine window's, the copies named as the host's.
    @Test func theUndoQuestionIsTheMachineWindows() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let time = Formats.time(date)
        let cases: [(VirtualMachineState, String?, SavedBeforeRevert?)] = [
            (.running, "claude", .wholeMachine), (.stopped, "claude", .disk(runningWorkIsLost: false)),
            (.paused, nil, .nothing(.volumeFull(path: "/Volumes/A"))), (.stopping, "codex", nil),
            (.suspended, nil, .notAsked),
        ]
        for (state, agent, saved) in cases {
            let words = ConfirmationWords.undoAgentSession(
                agent: agent ?? "codex", machine: "win", returnsTo: date,
                isRunning: state == .running || state == .paused || state == .stopping, savedFirst: saved,
                host: "Studio")
            let undo =
                "{ agent: \(Self.literal(agent)), savedFirst: \(Self.literal(saved.map(WebSessionUndo.savedFirst))) }"
            let got = strings(
                "(() => { const q = OSM.undoQuestion(\(undo), { name: 'win', state: '\(state.rawValue)' }, 'Studio', "
                    + "\(Self.literal(time)), 'codex'); return JSON.stringify([q.title, q.message, q.action]); })()")
            #expect(got == [words.title, words.message, words.action], "\(state) \(String(describing: agent))")
        }
    }
}
