# ADR-0054: Keyboard shortcuts per machine, the Mac's system shortcuts, ISO and JIS keys, and no key left held

- Status: proposed. Amends point 4 of [ADR-0011](0011-display-capture-and-input.md): a Linux guest on
  Virtualization.framework gets events made from the window's key transitions. Amends point 6 of
  [ADR-0020](0020-hypervisor-devices.md): the keyboard declares usages up to `0xFF`, and the engine's view takes no keys
  itself. Amends point 4 of [ADR-0035](0035-frames-events-and-input.md): `hold_key` lets its keys go when its call is
  cancelled, and a pause or the end of the worker's session with `osmatesd` lets go of what callers' actions left down.
  Amends points 1, 5, 7, 9, 12 and 19 of [ADR-0048](0048-the-machine-window.md): `KeyRouter` emits key
  transitions and applies the machine's keyboard shortcuts, Shift, Option and Control no longer wait behind Command,
  capture's end lets go of buttons too, Send Keys has more keys, the engine's view takes no keys itself, the Mac's
  system shortcuts while the window holds the keyboard are this ADR's, captured full screen turns the app switcher
  off, and the display's accessibility value says where the system shortcuts go. Closes the path that, as the code
  and the probes suggest, left WE-11's Windows key held. Point 6 and its consequence on `hold_key` are amended by
  [ADR-0074](0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md): the runner books each
  key and button by its caller, and what only a caller holds goes up when its session with osmatesd ends; a pause and
  osmatesd's end leave what only the window holds to capture's end. Point 8 is amended by
  [ADR-0081](0081-macos-accessibility-tree.md): later picks name System Settings > Privacy & Security > Device Control
  and Data Access, the list's name from macOS 27, which every host OSMates runs on has.
  Decision 2 is amended by
  [ADR-0113](0113-engine-wheels-turn-by-parts-of-a-notch-and-capture-pointer-holds-a-relative-mouse.md): in Mac Style a
  lone Control waits for the next event, and Control-click is the secondary click; ⌃⌘P is Machine > Capture Pointer on
  engine windows.
  Point 4 is amended by
  [ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md):
  on Windows, letter and digit keys held with Control, Alt or the Windows key go to the key with that letter on the
  guest's layout.
  Point 13 is amended by
  [ADR-0125](0125-a-new-macos-machine-takes-its-language-region-time-zone-and-keyboard-in-its-set-up.md):
  text on a macOS machine is typed on the guest's layout through the Mac's copy of it. Point 4 is amended by the same
  ADR: on macOS, agents' and clients' letter and digit keys held with Command or Control go to the key that gives that
  letter on the guest's layout, and so does the paste shortcut.
  Point 6 is amended on 2026-11-07 (roadmap FX-146): `hold_key` lets its keys go also when the cancel or a failure
  lands during its key-down, which may have reached the guest, and the call reports the key-down's error. Evidence:
  `VirtualMachineToolboxTests` (`aHoldCancelledDuringItsKeyDownStillLetsItsKeysGo`,
  `aHoldWhoseKeyDownFailsStillSendsItsRelease`).
  Points 1 and 8 and decision 2's amendment above are amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 part 15): the window's Keyboard Shortcuts submenu, with Mac Style, PC Style and Allow
  System Shortcuts…, and Capture Pointer (⌃⌘P) move from Machine to the new I/O menu, which holds the person's input;
  the Keys toolbar menu still ends with the styles. Capture Keyboard's help tag and the announcement at a capture say
  which system shortcuts stay with the Mac, the capture notice being gone (ADR-0048 point 19). Evidence:
  `KeyboardShortcutsUITests.testSwitchingInIOKeyboardShortcutsTakesEffectAtTheNextPress`,
  `MachineWindowSubtitleTests.theAnnouncementAndTheHelpTagSayWhatStaysWithTheMac`.
- Date: 2026-10-14
- Evidence: `KeyRouterTests` (`aMenuOrWindowDragLetsGoOfKeysAndButtons`), `SystemShortcutPolicyTests`,
  `SystemShortcutsTests` (`popsAtReleaseResignKeyPauseStopAndClose`, `pushesOncePerCapture`,
  `readsTrustAtEachCaptureStart`), `FullScreenPresentationTests`, `MachineCommandsTests`,
  `MacKeyCodesTests`, `SendKeysTests`, `ShortcutProfileTests`, `KeystrokeTests` (`namesTheISOAndJISKeys`,
  `keystrokesTakeTheNewKeys`), `MachineSettingChangeTests`, `MachineConfigurationTests`
  (`decodesAConfigurationWithoutShortcuts`), `MacKeyEventTests`, `USBInputTests` (`reportsTheISOAndJISUsages`,
  `descriptorDeclaresUsagesUpTo0xFF`, `everyKeysUsageIsInTheDeclaredRange`), `FramebufferKeyTests`,
  `FramebufferDropTests`, `PersonInputTests`, `InputSynthesizerTests`, `MachineWindowModelTests`
  (`aMacOSBootWithoutASystemHasNoShortcuts`), `HeldInputTests`, `VirtualMachineRunnerTests`
  (`shortcutsChangeReachesTheReports`, `letsGoOfCallersKeysAndButtonsBeforeThePersonsPause`,
  `letsGoOfCallersKeysAndButtonsWhenTheHostHoldsTheGuest`, `letsGoOfWhatAnInputInFlightPressesOnceItIsDone`,
  `letsGoOfCallersKeysAndButtonsWhenOsmatesdGoesAway`, `letsGoOfAButtonWhereThePointerIs`),
  `VirtualMachineSupervisorTests` (`shortcutsChangeGoesToTheWorkerThenTheLibrary`,
  `shortcutsChangeOfAStoppedMachineIsRecorded`, `shortcutsChangeIsRefusedForMacOS`), `VirtualMachineToolboxTests`
  (`keysAreSentAsNamed`, `aCancelledHoldStillLetsItsKeysGo`, `describeNamesTheShortcutsForWindowsAndLinuxOnly`);
  `IntegrationTests.HypervisorEngine` (`reportsISOAndJISKeysToUbuntu`), `IntegrationTests.DisplayControl`
  (`isoKeysReachALinuxGuestAndTheOthersAreRefused`), `IntegrationTests.Windows` (`checksTheKeyboardLayouts`);
  `KeyboardShortcutsUITests` on the Linux test guest on Virtualization.framework, before and after the worker is
  trusted for Accessibility, with the engine's key path left to `EngineWindowUITests`
  (`testTypesIntoTheShellAfterAClick`) and the unit tests; the probes below; on
  2026-10-14 on a clone of windev, Windows 11 24H2 on the engine, the steps of `checksTheKeyboardLayouts` by hand
  ("zy<>|@^" with the German layout, "|_" and the hook's scan codes and virtual keys with the Japanese 106/109 one, no
  key injected), `vm set --shortcuts` stopped and running, and a cancelled `hold_key` whose Left Windows Windows saw go
  up; on the Linux test guest on Virtualization.framework, `grave` and `intl-backslash` as `KEY_GRAVE` and
  `KEY_102ND`, the keys its USB keyboard drops refused, and `cmd+q` as `KEY_LEFTMETA`; after the runner's book of
  what callers hold, on a clone of windev, an agent's Left Windows key went up at `vm pause`, after which Windows saw
  no input for 10 seconds, and an agent's Shift and left button at a restart of `osmatesd`, `GetAsyncKeyState`
  showing none; on an Ubuntu 26.04 machine on Virtualization.framework, an agent's Shift and left button went up after
  `vm pause` was asked and before it returned, and at a restart of `osmatesd`

## Context

- A Mac keyboard has Command where a PC has Control for shortcuts and Alt for the app switcher, and no Insert, Print
  Screen, Pause, Scroll Lock or menu key. A Mac user expects ⌘C to copy, ⌘Tab to switch apps and ⌘Space to search.
- [ADR-0048](0048-the-machine-window.md)'s window holds the keyboard: a local monitor feeds `KeyRouter`, which holds
  Command until the next event and sends it as the GUI key, the Windows or Super key. macOS kept ⌘Tab, ⌘Space and
  Mission Control. The owner decided that every key goes to the guest while the window holds the keyboard, Mac Style
  is the default for Windows and Linux machines, captured full screen takes ⌘Tab with no permission, and Accessibility
  is asked for only when the person picks it, after an alert that says what it costs.
- macOS names keys by virtual key code. Its layouts put the key left of 1 at code 50 on ANSI keyboards and at code 10
  on ISO ones, where 50 is the key next to left Shift (German: 10 gives ^, 50 gives <). JIS keyboards add ¥ (`0x5D`),
  ろ (`0x5E`), the keypad's comma (`0x5F`), 英数 (`0x66`) and かな (`0x68`). `KBGetLayoutType` tells an event's
  keyboard kind from `kCGKeyboardEventKeyboardType`.
- HID names keys by place: Non-US \ (`0x64`), International1 (`0x87`, ろ), International2 (`0x88`), International3
  (`0x89`, ¥), International4 and 5 (`0x8A`, `0x8B`), the keypad's comma (`0x85`), LANG1 (`0x90`) and LANG2 (`0x91`).
  The engine's keyboard declared usages up to `0x73`, so a guest ignored them (HID 1.11, 5.10).
- Carbon's `PushSymbolicHotKeyMode` turns the Mac's system hot keys off while the app that asks is frontmost and
  trusted for Accessibility; they come back when it deactivates or exits. `NSApplication`'s `disableProcessSwitching`
  turns the ⌘Tab switcher off and needs the Dock hidden, which captured full screen does. `VZVirtualMachineView` has
  `capturesSystemKeys`, whose way to the guest is undocumented. Accessibility trust lets a process post events and
  press controls in any app; the engine's devices run in the worker, Virtualization.framework's in Apple's service.
- `NSEvent.addLocalMonitorForEvents` sees what `sendEvent(_:)` dispatches, not what a nested event loop takes: the
  Dock's app switcher, a menu being tracked, a window drag. `NSEvent.modifierFlags` reads the modifiers the Mac has
  down whichever app got their events. AppKit hands a key event to the key window's first responder whatever window
  the event names. AppKit posts `NSMenu.didBeginTrackingNotification` when the main menu or a pop-up menu starts
  tracking, and `NSWindow.willMoveNotification` when a window is about to move; on this Mac on 2026-10-15 a window
  moved by `setFrameOrigin`, `setFrame` or `center()` posted no `willMove`.
- On 2026-10-14 WE-11's verification found windev holding Left Windows (VK `0x5B`), repeated by Windows at 30 Hz, while
  its window was on the owner's screen and the pointer outside it, so Windows' idle timer never ran out. Nothing in the
  suite pressed the Windows key before that step. The window server's log of the run shows other apps coming to the
  front around the worker, which got a lone modifier change after it came to the front and before the next app did;
  the log names no key.

Seen on this Mac and windev on 2026-10-14, in the probes:

- On windev, `KeyRouter` let go of every key it had sent when the window stopped being key or the machine paused: a
  Command sent before a click went up at the resign and at the pause. So a press that stayed down after the next app
  came to the front was one the router never booked.
- A Command held back whose release went to another event loop reached the guest at the next key or click, and stayed
  down there while the window stayed key. A button down in the guest when the window stopped being key stayed down. An
  agent's key-down stayed down through a pause, a restart of `osmatesd` and a restart of Windows, whose keyboard then
  reported it again, and a `hold_key` whose call ended before its duration left its key down.
- Windows 11 on the engine, with the new usages: LANG1 and LANG2 give `VK_IME_ON` and `VK_IME_OFF` (scan codes `0xF2`,
  `0xF1`) down and up; with the Japanese 106/109 hardware layout set through i8042prt's `LayerDriver JPN` and a
  restart, International3 is scan code `0x7D` and `VK_OEM_5`, International1 `0x73` and `VK_OEM_102`, International4
  and 5 `VK_CONVERT` and `VK_NONCONVERT`; Shift with them gives | and _. With the German layout, Non-US \ gives < and
  >, and AltGr on it |.
- Virtualization.framework's USB keyboard, the test guest's: code 10 gives `KEY_102ND` and 50 `KEY_GRAVE`, whatever
  keyboard type the event carries (none, 40, 41, 42); 0x5D, 0x5E, 0x5F, 0x66, 0x68, Help and the context menu key give
  nothing. A click or scroll whose flags hold Command or Control gives no modifier: the view reads modifiers from
  modifier changes only.
- `CopySymbolicHotKeys` lists 233 hot keys here; `disableProcessSwitching` with `hideDock` is accepted, without it it
  raises.
- Since Windows 8 `LoadKeyboardLayout` does nothing unless the calling process owns the window with the keyboard
  focus. On a clone of windev on 2026-10-15, a form that loaded the German layout while another program held the
  foreground read it back with `GetKeyboardLayout`, then typed in the user's input language once a click gave it the
  focus. The integration test's first recorder loaded its layout once when shown, and typed US characters in the ISO
  suite, inferred to be the same case. The recorder now activates its layout while its form has the foreground, and
  the test types once the form reports it.

Seen in the verification of this ADR's first build on 2026-10-14: on a clone of windev, an agent's Left Windows key
kept Windows' idle timer from running out, its last input changing 277 times in 10 seconds, as in WE-11, and stayed
down through a restart of `osmatesd`; an agent's Shift and left button stayed down through a pause. On an Ubuntu 26.04
machine on Virtualization.framework, an agent's Shift went up at `vm pause`, before the guest stopped, and its left
button stayed down through the pause, a resume and a restart of `osmatesd`.

Inferred from the code before this ADR, the probes and the window server's log, not seen: the engine's
`FramebufferView` turned every key event AppKit handed it into the guest's key, and the monitor passed on a key event
that named another window or none, which AppKit still dispatches to the key window's first responder, that view. Such
a press reached the guest past the router, and nothing let it go. The probes did not reproduce it: an event posted to
the window while it was not key reached neither the view nor the keyboard. That is the path this ADR closes for
WE-11's held key; the owner's ⌘Tab check below would confirm it.

## Decision

1. **Keyboard shortcuts.** A Windows or Linux machine has `shortcuts`, `mac` or `pc`, in `config.json` and its spec,
   unset meaning Mac Style. It changes live as the clipboard setting does ([ADR-0045](0045-clipboard.md)): Machine >
   Keyboard Shortcuts, the end of the Keys toolbar menu, and `osmates vm set --shortcuts`; `vm info` and `vm_info` say
   which. macOS machines refuse one: they get the Mac's keys as they are. A change applies at the next Command press.
2. **Mac Style.** Command waits as in ADR-0048; Shift, Option and Control go to the guest at once and do not decide it.
   The next key, click or scroll does:
   - Tab, with or without Shift: Command holds left Alt, so Tab cycles and letting Command go picks.
   - Space alone: a tap of the Windows key, Super on Linux.
   - the key that types Q with Command, alone, on Windows: Alt+F4.
   - anything else: Command holds left Control.

   A role holds until the last Command goes up; after Space or Q, Command is undecided again. Both Commands take
   left-hand roles. A lone Command sends nothing. ⌘V stays the Mac's paste while the clipboard carries to the guest.
   ⌘Q and ⌘V go by the character the Mac's layout types with Command, as its key equivalents do, so on AZERTY ⌘A, the
   key in Q's place, is Ctrl+A; every other key goes by its place. Option is Alt and right Option AltGr.
   Option+arrows, ⌘+arrows, ⌘H, ⌘M and ⌥⌘Esc are not translated.
3. **PC Style.** Command is the GUI key of its side once the next event comes, and a lone tap taps it, as ADR-0048 sent
   it.
4. **The person's keys only.** Agents' keys through MCP, the CLI and Send Keys are input actions and go as named:
   `cmd`, `super` and `win` are the GUI key.
5. **One path.** Every key event AppKit dispatches while the machine's window is key goes through the monitor to
   `KeyRouter`, whatever window it names. The router emits key transitions, with the person's own event when a
   transition is that event. The engine's view takes no keys itself; the transitions go to its keyboard through the
   window's input turns. A Linux guest on Virtualization.framework gets events made from them, in the ANSI codes of
   the keys' places, each carrying the modifiers the person and agents hold, so neither lets go of the other's. A
   macOS guest gets the person's own events; a release the router makes for one of them is the press turned into a
   key-up, with its code and keyboard type, which on ISO differ from the ANSI ones of the key's place.
6. **Nothing stays held.** When capture ends (a release, the window resigning key, a pause, a stop, a close) the guest
   lets go of every key, modifier and button it holds of the person's. A modifier whose release went to another event
   loop goes up at the next event the window sees, whose flags tell, or once `NSEvent.modifierFlags` has said twice,
   a quarter of a second apart, that it is up; a Command that never reached the guest goes nowhere. When a menu
   starts tracking or the window starts to move, which may take the releases, the guest lets go of the person's other
   keys and buttons at once, and their later releases go nowhere.
   The runner books the keys and buttons callers' actions leave down (agents' through MCP and the CLI, and Send Keys)
   and lets them go when the machine pauses and when the worker's session with `osmatesd` ends, since every caller's
   session ends with it. Before the person's pause, when no input runs, they go while the guest still takes them:
   Virtualization.framework lets go of its keyboard at a pause but not of its pointer. Otherwise they go once the input
   in turn is done, and the engine's guest takes them as it runs again. A button goes up where the pointer is.
   `hold_key` lets its keys go when its call is cancelled.
7. **System shortcuts.** While the window holds the keyboard:
   - a macOS guest on Virtualization.framework: the view's `capturesSystemKeys`;
   - every other window: captured full screen adds `disableProcessSwitching`, with no permission, so ⌘Tab reaches
     the router; with the worker trusted for Accessibility, each capture pushes
     `kHIHotKeyModeAllDisabledExceptUniversalAccess` and its end pops it, so ⌘Tab, ⌘Space and Mission Control reach
     the router too. Zoom, invert and contrast keys stay with the Mac. Trust is read at each capture.
   - Media keys, the Globe key, Touch ID and the power key stay with the Mac.
8. **Permission.** Machine > Keyboard Shortcuts > Allow System Shortcuts… shows while the worker is untrusted. Its
   first pick shows an alert that says the cost: any app allowed there can press buttons and type in other apps, and
   machines on the engine run their devices inside OSMates. Continue asks macOS, which prompts once; later picks name
   System Settings > Privacy & Security > Accessibility. Until then the capture notice says what stays with the Mac:
   ⌘Tab, ⌘Space and Mission Control in a window, ⌘Space and Mission Control in full screen; the display's
   accessibility value says that system shortcuts stay with the Mac.
9. **Positions.** A key event becomes a key from its code and its keyboard's kind: on ISO, 10 is the key left of 1 and
   50 the key next to left Shift. New keys, named by W3C UI Events codes: `intl-backslash`, `intl-ro`, `kana-mode`,
   `intl-yen`, `convert`, `non-convert`, `keypad-comma`, `lang1` (かな) and `lang2` (英数), with aliases such as `yen`,
   `eisu`, `henkan` and xdotool's names. `kana` is none: it is `lang1` on a Mac's keyboard and `kana-mode` on a PC's.
10. **The engine's keyboard.** Its key array declares usages 0 to `0xFF`; the boot report stays.
11. **Virtualization.framework's keyboards.** Agents' keys go in the ANSI codes of their places. Linux guests' USB
    keyboard refuses what it drops: `intl-yen`, `intl-ro`, `keypad-comma`, `lang1`, `lang2`, `insert` and `menu`, as
    keys no Mac code names (`kana-mode`, `convert`, `non-convert`, Print Screen) are. Every key and button of a list
    of actions is checked before any goes, so `shift+insert` leaves no Shift down.
12. **Send Keys.** Windows: Ctrl+Alt+Delete and Ctrl+Shift+Esc; then Windows, Windows+Tab, +V, +L, +R, +E, +D,
    +Shift+S and Alt+Tab. Engine windows add a Keys a Mac Keyboard Lacks submenu: Print Screen, Alt+Print Screen,
    Insert, Pause, Break, Scroll Lock, Num Lock and Menu.
13. **Text.** Typing text on the guest's layout is WG-05's; this gives its scan code map the keys above.

Not chosen:

- `capturesSystemKeys` for Linux guests: its way to the guest is undocumented, and keys it hands the guest past the
  router would skip the keyboard shortcuts and the router's book of what to let go.
- An event tap: it needs the same trust and sees every key of the session.
- Setting an ANSI keyboard type on the framework's events: the framework's table ignored the event's type.
- A submenu of keys a Mac keyboard lacks on Virtualization.framework: of its keys, only Num Lock reaches a Linux guest,
  and a Mac's full keyboard has it as Clear.

## Consequences

- A Mac user copies, pastes, switches apps and searches in Windows and Linux as on the Mac; PC Style is one click away.
  Option+Left stays Alt+Left, which is Back in a browser, and ⌘C in a Linux terminal is an interrupt.
- In a Windows or Linux machine's window, ⌘Tab, ⌘Space and Mission Control reach the guest only after the person
  trusts the worker. That trust lets every machine's worker press buttons and type in every app, OSMates' approval
  sheets included, and the engine's devices run in the worker, so a guest that broke out of them would have it too.
  The worker asks only when the person picks the menu item, after the alert. If the worker hangs while frontmost with
  the hot keys off, they stay off until another app comes to the front.
- Capture's end lets go of every key the person holds in the guest. A modifier released while the Dock's switcher or
  a menu had the keyboard lingers up to half a second. Another key or a button held when a menu opens or a window drag
  starts goes up in the guest then, even while the person still holds it; the guest gets it again at its next press.
- `hold_key` waits in the `osmates mcp` process. One killed during a hold, or one that ends after a `key_down` or a
  `left_mouse_down` it never let up, leaves them down until another caller lets them go, the machine pauses or
  `osmatesd` restarts: requests reach the worker without their caller, and a key one caller holds may be another's. FX-24 on the roadmap
  takes this.
- ¥ and ろ need Windows' Japanese 106/109 hardware layout. A Linux guest on Virtualization.framework gets no JIS key
  from an ANSI Mac; whether a JIS Mac's own keys reach it is the owner's hand check.
- Agents' keys never change with the style.

`IntegrationTests.HypervisorEngine` (`reportsISOAndJISKeysToUbuntu`) and `IntegrationTests.DisplayControl`
(`isoKeysReachALinuxGuestAndTheOthersAreRefused`) passed on 2026-10-18. The first sends one `vm key` per key: the 66
input events of one call with all 11 keys overflow a slow evdev reader's 64-event buffer.

Not seen on a guest yet, with `KeyboardShortcutsUITests` and the owner's checks as their canaries: that WE-11's held key
took the path above, which ⌘Tab through a captured engine window several times, then `GetAsyncKeyState` showing no key
down in Windows, confirms; whether captured full screen with `disableProcessSwitching` hands ⌘Tab to the app as a key
event, and whether its hidden Dock leaves Mission Control with the Mac; which shortcuts the pushed hot key mode leaves
with the Mac on macOS 27; how a hung worker in captured full screen gives the Mac back; the name System Settings shows
for the worker; a macOS guest's window on Virtualization.framework getting ⌘Tab and ⌘Space while captured through
`capturesSystemKeys` and giving them back on release, with no Keyboard Shortcuts submenu; with the worker trusted, ⌘Tab
going back to the Mac at the release, which `KeyboardShortcutsUITests` checks; that a context menu, which Apple's page
for the notification does not name, starts with `didBeginTracking` and a drag of the title bar with `willMove`, so that
a key held while the Machine menu, the toolbar's context menu or a title bar drag starts, then let go, leaves nothing
down or repeating in Windows (`GetAsyncKeyState`); ISO and JIS keyboards of Apple's and of PCs on the engine, on
Virtualization.framework and in a macOS guest, where a key let go of with Command keeps its press's code; a Linux guest
on Virtualization.framework letting go of the person's keys at a pause, where the router's releases reach the view while
the machine is paused (only the engine on windev was seen).
