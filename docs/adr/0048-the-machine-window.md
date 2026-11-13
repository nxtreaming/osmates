---
status: proposed
date: 2026-10-12
---

# ADR-0048: A machine's window holds the keyboard while its display has focus, sizes the display on both engines, and carries the machine's controls

## Context

The worker shows a machine's display in a window it owns ([ADR-0011](0011-display-capture-and-input.md)), with the
machine's Dock icon ([ADR-0009](0009-per-vm-dock-identity.md)). Before this change:

- Virtualization.framework's view took the keyboard itself, Command shortcuts aside, which the main menu took. The
  engine's `FramebufferView` took the pointer while its window was key
  ([ADR-0043](0043-shared-folders.md)) and no keys: a person reached a Windows machine's keyboard only through
  `osmates vm` and MCP input actions.
- Virtualization.framework displays kept the spec's size; [ADR-0044](0044-display-follows-the-window.md) sized the
  engine's display from the window, asked for the fitted size on opening and deferred Virtualization.framework resizing. macOS guests ran at 80 pixels per inch.
- The window had no toolbar but [ADR-0045](0045-clipboard.md)'s Clipboard item, and no menus but Edit > Paste for a
  Windows guest. The worker ended when its machine stopped, and `osmatesd` stopped a machine by terminating its
  worker app.
- `FramebufferView` polled at 60 Hz while visible, and each poll could compare the ramfb's pixels in full.
- A machine paused only inside a snapshot, and for a full host volume ([ADR-0046](0046-hypervisor-disk-io.md)).

What the platform documents, and this change relies on:

- `NSEvent.addLocalMonitorForEvents` sees an app's events before they are dispatched, and a handler that returns nil
  stops one. `NSWindow.sendEvent(_:)` is never to be invoked directly, so keys the window keeps go to the display
  view's responder methods, as `InputSynthesizer` already does. `NSResponder.noResponder(for:)` beeps on an
  unhandled key-down.
- `VZGraphicsDisplay.reconfigure(sizeInPixels:)` and `reconfigure(configuration:)` pass a size or a configuration to
  the guest, which "may or may not respond", without an error. `VZMacGraphicsDisplayConfiguration(for:sizeInPoints:)`
  picks pixels and density from a screen. `VZGraphicsDisplayObserver.displayDidEndReconfiguration` tells when frames
  of the requested size arrive. `VZVirtualMachine` pauses and resumes.
- `NSApplication.PresentationOptions`: `hideMenuBar` needs `hideDock`; `autoHideMenuBar` needs `hideDock` or
  `autoHideDock`; `autoHideToolbar` needs `fullScreen` and `autoHideMenuBar`; an invalid combination raises. With
  `toggleFullScreen(_:)` the system places the content in the safe area, below a camera housing.
- `NSToolbar`s that share an identifier share their configuration. Cooperative activation hands focus from one app
  to another with `yieldActivation(to:)` and an activation of the target. `NSView.displayLink(target:selector:)`
  gives a view a display link that follows its screen. ScreenCaptureKit includes a captured window's child windows
  unless `includeChildWindows` is off.
- Human Interface Guidelines: use the system's full-screen experience; hide toolbars there when content comes first;
  except in games, let people reveal the Dock; make every toolbar item a menu command too; provide Edit, View and
  Window menus, the Edit menu even in apps without documents; alert before an uncommon destructive action.
- Windows opens Start on a Windows key tap and the sound flyout on Windows+Ctrl+V; GNOME opens the overview on a
  Super tap. Linux reboots on Ctrl+Alt+Delete unless init takes it.

Seen on this Mac on 2026-10-12, with the CLI only:

- The test guest's Linux console on Virtualization.framework: `reconfigure(sizeInPixels:)` from 1024 x 768 to
  1280 x 800 ends its reconfiguration in 0.8 seconds and `sizeInPixels` reads 1280 x 800, while the guest keeps its
  1024 x 768 framebuffer. The view pillarboxes the guest's image in the new size, screenshots have the bars, and the
  pointer still lands on the guest's pixel under it: the view maps it over the image and clamps it at the bars.
- windev, Windows 11 Pro 24H2 on the engine: paused for 30 seconds and resumed, its clock was within 0.2 seconds of
  the host's; a snapshot while paused took 0.08 seconds and is crash-consistent; `vm exec` was refused meanwhile. A
  shutdown from inside Windows kept the window with Start, its worker at 228 MB; `vm start windev` from the CLI closed
  it, and the new window opened in the same frame. `vm stop` closed the window.
- The idle window at windev's login screen, 10 seconds of `sample`: the main thread was busy in 238 of 6,294 samples
  before, 191 of them in `FramebufferView` and 158 comparing the ramfb, and in 5 of 7,656 after, 3 in
  `FramebufferView`. The worker's CPU over 30 seconds went from 12% to 7.7% while the host's load average was 11 to
  15.

Seen on this Mac on 2026-10-13, with the CLI and MCP input actions:

- The test guest on Virtualization.framework: `vm key cmd+q` arrives as KEY_LEFTMETA 1, KEY_Q 1, KEY_Q 0,
  KEY_LEFTMETA 0, so the view's `keyDown(with:)` passes a Command key-down to the guest, as the window's keys take
  it. `IntegrationTests.DisplayControl` keeps it as a canary.
- windev, Windows 11 Notepad in front: Control down, Alt down, Alt up, Control up shows the menus' key tips and puts
  the focus on File, and so does Alt, Control, Alt up, Control up. With Control let go before Alt, in either order of
  presses, and with a Control tap alone, the screen does not change.
- A library Debian 13 machine on Virtualization.framework, shut down from inside with `vm exec … systemctl poweroff`:
  the window stayed on screen in its frame, its worker at a 52 MB footprint, and the framework's process for the
  machine, 464 MB while it ran, exited. `vm start` from the CLI ended the old worker and opened the new window in the
  same frame; `vm stop` closed it.
- The test guest's 1024 x 768 window opened at 80% of a 1920 x 1080 point screen, 954 x 715 points: screenshots
  blended the pattern's edges across a pixel and `screenshotsShowTheGuestDisplayPixelForPixel` failed. Opened at the
  display's size it passes.
- At a host load average of 12 to 17, `longTextArrivesWholeAndInOrder` lost keys in the guest, where evtest reported
  SYN_DROPPED, on this build and on main's alike; at a load of 3 it passed.
- A new macOS machine and the test guest on Virtualization.framework, paused by `vm pause`: with ScreenCaptureKit's
  default, `vm screenshot` showed the dimmed paused overlay with Resume, and the test guest's also the window's title
  bar, its image shifted. With child windows left out, the test guest's shows only its display.
- `vm stop` of a machine the person paused, which resumes it first. windev, signed in a minute earlier: the agent took
  `power/off` and the machine stopped in 7.3 seconds, with no `running` report between, and its window closed. A
  second after a sign-in, Windows took the call but was still starting the user's services 30 seconds later, paused
  or not, and was turned off: ADR-0049's grace, not the pause. A library Debian machine: the agent declined, Debian
  powered off at the press, stopped 4 seconds after the request. The engine's firmware ignored the press and was turned
  off after 30 seconds.

Not seen on a guest yet, with UI tests and manual checks planned: which mode a macOS guest picks
at 160 pixels per inch and for a configuration made for a Retina screen; whether presentation options set inside full
screen take effect at once; whether the local monitor sees the key-up of a key pressed with Command; whether
Spotlight takes the key window from the machine's, so that ⌘Space leaves no Windows key tap; whether the Linux console
of the library's cloud images keeps its mode inside a new size, as the test guest's does.

## Decision

1. **Layers.** The window's rules are pure types in `OSMatesPresentation`, tested with Swift Testing: `KeyRouter`,
   `CaptureState`, `FullScreenPresentation`, `MachineCommands` with `MachineTraits`, `StopPolicy`, `DisplayLayout`,
   ADR-0044's `DisplayWindowSizing`, and `MachineWindowModel`, which follows the runner's `MachineReport` stream.
   The worker target keeps the AppKit side: the window and its controller, the display area, input capture, the
   toolbar, the menus, the overlays, the snapshot sheet and the stopped view. The window keeps the runner for what
   the worker does itself, and `VirtualMachineService` on the worker's own connection for what `osmatesd` owns:
   snapshots, setting changes, the machine's information and a start once it has stopped. `MacKeyCodes`, one table
   of the Mac's virtual key codes by place, with each modifier's device-dependent flag, is in `OSMatesDomain`, for the
   engine's view, `InputSynthesizer` and the window. `PersonInput` in `OSMatesVirtualization` hands the framework's
   view the person's input, tested there; the engine's view takes it at once.
2. **Window.** The title is the machine's name. The subtitle says what is not plain running: Starting, Paused,
   Paused: the Mac's disk is full, Shutting Down, Shut Down or Stopped. The frame is saved per machine. Closing hides
   the window; a click on the Dock icon shows it again. Window tabbing is off. The Dock menu has Pause or Resume,
   Shut Down and Take Snapshot.
3. **Menus.** The app menu (About, Hide, Hide Others, Show All, Quit with ⌘Q, which
   asks first as [ADR-0091](0091-quitting-a-machine-asks-first.md) says), File (Close Window), the standard Edit menu
   for every guest, View (Show or Hide Toolbar, Customize Toolbar, Enter or Exit Full Screen), Machine (Start, Pause
   or Resume, Shut Down, Force Stop, Take Snapshot, Send Keys, Clipboard for a Windows guest, Capture or Release
   Keyboard) and Window (Minimize, Zoom, Bring All to Front). Start and Shut Down keep the library's ⌘R and ⇧⌘R.
   Paste with the display focused is ADR-0045's paste; text fields keep their own.
4. **Toolbar.** Unified, customizable and saved by the system, with one identifier per guest system, so customizing a
   Linux window leaves Windows windows their Clipboard item: Start, Pause or Resume as the state needs, Shut Down,
   Take Snapshot, then Keys, and Clipboard for a Windows guest; Force Stop and Keyboard in the palette.
   `MachineCommands` enables each for the state: Take Snapshot needs a library machine that runs or that the person
   paused; Send Keys needs a running machine; a full host volume leaves only Force Stop.
5. **Keyboard.** The keyboard belongs to the guest while the display has focus in the key window and the machine
   runs: after a click into it, Machine > Capture Keyboard, or when the window becomes key with the display focused,
   as when it opens. A local event monitor routes key events through `KeyRouter`:
   - captured: every key goes to the display view's responder methods, ⌘Q and ⌘W too, past the menus;
   - Command waits for the next event when the guest is Windows or Linux: a key, button or scroll sends it first; ⌘V
     while ADR-0045's setting carries to the guest never sends it and goes to Edit > Paste; Command let go alone is a
     Windows or Super tap; capture ending first sends nothing, so ⌘Tab, which takes the key window, leaves no tap in
     the guest, and so does ⌘Space if Spotlight takes it too. A macOS guest does nothing on Command alone and gets it
     at once;
   - a key's release goes where its press went, and keys pressed with Command go up with Command in case AppKit
     never delivers their key-up;
   - released, the display area keeps the focus and drops keys without a beep: they reach the menus, not the guest;
   - a display that keeps the focus while the machine starts, pauses or stops takes no keys either;
   - when capture ends, keys the person still presses go up in the guest.

   On Virtualization.framework `PersonInput` hands them to the view in order with `InputSynthesizer`'s pacing: one key
   per turn of the run loop, 1 ms apart, and 50 ms when input moves between the keyboard and the pointer, as when a
   button follows a held-back modifier (ADR-0011 point 4, ADR-0035 point 4); a pointer event goes back to AppKit in its
   turn, and a modifier event without its key's device-dependent flag gets it. Capture ends at the release chord, at
   Machine > Release Keyboard, when the window stops being key and when the machine pauses or stops; it comes back with
   focus unless the person released. A notice, "Press ⌃⌥ to release the keyboard", shows for 2.5 seconds at the first
   capture and after each release by the person, and VoiceOver reads it. macOS keeps ⌘Tab, ⌘Space and Mission Control
   until keyboard profiles are implemented, on both engines.
6. **Release chord.** Control and Option, either side, pressed together and let go with no other key, button or
   scroll in between. The guest sees the two modifiers go down and up, Option's release after Control's whichever the
   person let go first: Windows shows its menus' key tips when Alt goes up while Control is down (Context). While
   VoiceOver runs the chord is VoiceOver's, and the Machine menu releases.
7. **Send Keys.** The toolbar's Keys and Machine > Send Keys send, as input actions through the runner, keys the Mac
   keyboard lacks or macOS keeps: Windows: Ctrl+Alt+Delete, Windows, Windows+V, Alt+Tab, Windows+Tab, Print Screen;
   macOS: ⌘Tab, ⌘Space, Mission Control, Force Quit, Screenshot, Lock Screen; Linux: Ctrl+Alt+Delete, whose effect
   is the guest's (a console usually restarts), Ctrl+Alt+F1 to F6, Super, Alt+Tab. Virtualization.framework's list
   leaves out keys its keyboard lacks. The test guest's init takes Ctrl+Alt+Delete instead of rebooting.
8. **Pointer.** Absolute on both engines and never confined. The click that makes the window key only does that, on
   both engines; a click into the display of the key window captures the keyboard. Over an engine display the host
   pointer stays hidden, as the guest draws its own (ADR-0043).
9. **The engine's keys.** `FramebufferView` takes key-downs, key-ups and modifier changes, maps them by place through
   `MacKeyCodes`, drops auto-repeat, which the guest makes itself, and turns Caps Lock into a press. They go through
   the window's input turns of ADR-0043 and ADR-0046, so they keep their order with the pointer and a paused guest
   gets only releases. The keyboard's report descriptor declares Logical and Usage Maximum `0x73`, so keypad = and
   F13 to F24 arrive (HID 1.11 section 5.10).
10. **Display area and sizes.** `DisplayContainerView` keeps the view at the shown size's aspect ratio, centred on
    whole backing pixels with black bars, on both engines. `DisplayWindowSizing` runs in the window for both engines
    and asks only when a person's live resize ends, and 250 ms after a zoom, a full-screen change, a toolbar shown or
    hidden, or a move to a screen of another scale. A window that opens takes its saved frame, or the display's size
    fitted to the screen and shows the guest at its own size: an engine window to 80% of it, and a
    Virtualization.framework window, whose screenshots are taken of it, to all of it, so that a display that fits the screen
    opens pixel for pixel. Requests go through the runner into
    `DisplayResizing`. A pending request letterboxes; a failed one returns the window to the shown size.
    `displayRequested` goes. On the engine the window asks at the machine's scale, a Virtualization.framework scanout
    at scale 1 and a Mac display at its screen's scale.
11. **Virtualization.framework sizes.** Virtio scanouts take `reconfigure(sizeInPixels:)`. A Mac display the window
    resizes takes `reconfigure(configuration:)` with `VZMacGraphicsDisplayConfiguration(for:sizeInPoints:)` for the
    window's screen, so macOS can draw it sharp on a Retina screen; `vm resize` keeps the machine's density. A size
    counts as shown only at `displayDidEndReconfiguration` within `DisplayResizing`'s 5 seconds, with what
    `sizeInPixels` and `pixelsPerInch` read; until then screenshots, waits, the frame stream and input use the last
    shown size, and a request with no end fails: "keeps its mode". The test guest's Linux console keeps its own mode
    inside the new size, which the framework does not tell; the view shows it pillarboxed. `DisplaySpec.pixelsPerInch`
    keeps a Mac display's density for the next boot. Only Windows has `display/set`, so other guests skip it.
    `vm resize` and `vm_resize` take these machines, without a scale. The frame stream follows the view's frame in
    the window and the shown size with `SCStream.updateConfiguration(_:)`. A new macOS machine's display is 2880 x
    1800 at scale 2, 160 pixels per inch: a Retina window of 1440 x 900 points, as Windows' of ADR-0044, sharp
    before its window is first resized. The creator offers it, 1920 x 1200 at scale 1, and the main screen at its
    scale.
12. **Full screen.** The system's, from the green button, View > Enter Full Screen or ⌃⌘F, in the safe area. The
    toolbar is hidden for the session; its commands stay in the Machine menu, and View > Show Toolbar brings it back.
    While the keyboard is captured the menu bar and the Dock are hidden; released, they show at the screen's edges.
    The content size is the same either way, so a capture or a release never resizes the guest.
13. **Pause.** The person's pause is a second reason of ADR-0046's paused state, `PauseReason.person` beside
    `volumeFull(path:)`, and a pause of the engine's vCPUs whose guest time stands still like the volume's; on
    Virtualization.framework it is `VZVirtualMachine.pause()`. The runner reports `paused` with the reason, refuses
    agents' input and new guest requests with `machinePaused`, and sets the guest's clock after the resume. A full
    volume is the reason shown while both apply, and `VirtualMachineStatus` carries it. Resume lifts only the person's
    pause: the host's answers `notPausedByPerson`. Snapshots, pauses and resumes take turns in the runner, so a resume
    waits for a snapshot that saves the paused machine; the framework ignores a resume while it saves, and
    `VirtualizationMachine` says so instead of returning. A lost network leaves a paused machine paused. The window, the
    Dock menu, `osmates vm pause` and `osmates vm resume` pause and resume; there is no MCP tool, and the pause is
    advisory until permissions and input arbitration are enforced.
14. **Snapshots.** Take Snapshot opens a sheet with a name, empty for the library's default, and Include Memory, on
    by default on Virtualization.framework and unavailable on the engine until memory snapshots are implemented. It calls `createSnapshot` on
    `osmatesd`, which admits a machine the person paused. The worker refuses the host's pause, as before; for the
    person's pause it skips the guest's flush, so a snapshot without memory is crash-consistent, which the sheet says
    first. The machine stays paused through it on both engines.
15. **Stops.** The window's Shut Down asks the guest, resuming the person's pause first, and never forces: on the engine
    it presses the power button and sends no `power/off`. The machine stays `running` and usable with the detail "The
    guest was asked to shut down." until it stops, or for 2 minutes. Force Stop asks first, where Escape cancels and
    Return does not confirm, then stops at once. `vm stop`, `vm_stop` and a controlling process's exit end the worker with
    [ADR-0049](0049-shut-down-through-the-guest-agent.md)'s shutdown; a person's Quit asks first
    ([ADR-0091](0091-quitting-a-machine-asks-first.md)). That shutdown lifts a person's pause first, without a `running`
    report, and asks the guest as for a running machine; it waits for a pause still being applied and lifts it too, and
    refuses pause and resume once it has started. A machine the host pauses is turned off at once, as ADR-0049 point 5
    says, and so is one whose pause cannot be lifted, with the person's cause. The lift waits for a snapshot in progress
    within the 30-second grace; a snapshot that outlasts it leaves the machine paused and turned off with ADR-0049 point
    4's detail for a machine still taking a snapshot. A Virtualization.framework machine runs while it restores, pauses
    and saves, and refuses a stop request meanwhile, so the shutdown asks once `canRequestStop` says the guest can be
    asked; the engine's press waits out a pause of its vCPUs.
16. **The window after a stop.** `StopPolicy` keeps a window on screen after a stop from the window, its Dock menu or
    the guest itself, for a machine osmatesd says is a library machine but no throwaway clone, or one from a spec file.
    The window asks osmatesd after its check-in, again after a rejoin and at the stop, and keeps no Start until it
    knows. It shows that the machine is shut down, or why it stopped, and Start; the display view goes and the runner
    lets the machine go, so its memory and the engine's objects go too: an engine vCPU does not keep its machine, and
    the agent's serial connection ends with the guest. Start asks `osmatesd`; once the machine runs in a new worker the
    old one yields activation to it, activates it, and quits, and the new window opens in the saved frame. A start from
    the CLI or the library closes the old window the same way without the hand-off. A stop through `osmatesd`, a hidden
    window or a throwaway clone ends the worker as before.
17. **Drawing.** `FramebufferView` draws from its `NSView.displayLink`. While the GPU shows, the link runs only
    when a frame waits: the GPU's flushes and cursor moves wake it once, and the ramfb is sampled twice a second for
    ADR-0030's fallback. While the ramfb shows, which tells of no change, the link runs at 30 frames a second. A hidden
    window does nothing. Screenshots and waits read the display as before. The display and the ramfb keep their
    handlers in a struct: an optional closure held as a `Mutex`'s value gains two reabstraction thunks at each
    `withLock`, in Debug and Release, and at the 8,261st wake a call took 16,524 thunk frames, 528,768 bytes of the
    GPU queue's 536,576-byte stack, where the rest of the path takes under 8 KiB.
18. **Overlays.** The capture notice ignores the mouse; the paused overlay takes clicks for its Resume button, which
    has no key equivalent, since the overlay cannot become key, and shows only over a window on screen. Both are
    child windows, which the window's ScreenCaptureKit captures and frame stream leave out, so screenshots and frame
    counts show only the guest. The stopped state is ordinary window content.
19. **Accessibility.** The display area is a group named after the machine, whose value says whether the keyboard is
    captured, with help on the chord and the identifier `machine-display`, and which reports focus while the display
    has it. Toolbar items and menu items have labels; the strings are in the worker's String Catalog.
20. **UI tests.** `VirtualizationWindowUITests` on the test guest and `EngineWindowUITests` on the engine's firmware
    join ADR-0047's `UITests.xctestplan`. Every worker has one bundle identifier, so they run only while no other
    worker does, and reach theirs through a proxy of the worker's bundle. `make uitest` builds the test guest and
    passes it on.

## Consequences

- A person can use a Windows machine from its window: type, click, scroll, press Command shortcuts in it, and paste
  from the Mac with ⌘V. Control-Option leaves no menu cue in Windows. Agents and the person share the devices;
  input arbitration is planned.
- ⌘Q, ⌘W, ⌘H and ⌘M reach the guest while it has the keyboard. After Control-Option, ⌘W, ⌘H and ⌘M work in the
  worker, and ⌘Q asks before it turns the machine off
  ([ADR-0091](0091-quitting-a-machine-asks-first.md)).
- A Command press reaches a Windows or Linux guest with the next key, so a Command held alone shows nothing there
  until it is let go.
- ⌘Tab, ⌘Space and Mission Control stay with macOS until keyboard profiles are implemented; Send Keys covers them meanwhile.
- Every machine's display follows its window when the person resizes it, and only then. A guest that does not
  follow is shown at its own size, letterboxed, with the window returned to it.
- A new macOS machine opens one guest pixel to a screen pixel on a Retina screen. On a screen of scale 1 its window
  scales the 2880 x 1800 pixels down to 1440 x 900 points until the person resizes it, which asks for a display made
  for that screen. Which mode macOS draws in is the guest's choice, at 160 pixels per inch and after a resize.
- The test guest's Linux console on Virtualization.framework keeps its mode inside the size asked for: `vm resize`
  answers that the display shows it, and screenshots have the guest's image with bars, on which the pointer still
  lands right. A desktop that follows its display changes mode.
- A stopped machine's window stays until it is closed or started again, and costs a small idle process, not the
  machine's memory: windev's worker went from 8.8 GB to 92 MB once Windows shut down. Agent-driven stops close windows
  as before, and so does a stop before osmatesd described the machine.
- The library's Shut Down stops a machine at once only while the host's volume keeps it paused.
- A Shut Down that the guest declines leaves the machine running and usable.
- An idle engine window that shows the GPU costs two ramfb samples a second and no drawing: its main thread went
  from 3.8% of the time busy to 0.07% at windev's login screen.
- The UI tests need Automation Mode, the signed app, and no other machine running; they run on a Mac, not in CI.
- The window's Shut Down stays a request the guest may decline, a press of the power button on the engine. A Windows
  whose power plan has turned its display off takes that press as a request to turn the display on and keeps running
  ([ADR-0049](0049-shut-down-through-the-guest-agent.md)), with the window's Shutting Down until the 2 minutes end; a
  second Shut Down finds the display on. `vm stop`, Quit and a controlling process's exit shut it down through the agent.

## Alternatives

- `NSWindow.sendEvent(_:)` for keys the window keeps: Apple says never to invoke it.
- `automaticallyReconfiguresDisplay`: the framework's rule is not documented, it cannot take a size from
  `vm resize`, and the engine needs ADR-0044's rule anyway.
- A request on opening: it would change the size an agent chose every time a window opens.
- New macOS machines at scale 1 and 80 pixels per inch, as before: a Retina screen shows them magnified and soft
  until their window is resized.
- An event tap or `capturesSystemKeys` for Cmd-Tab, Cmd-Space and Mission Control: one engine only, or every app's
  events. Keyboard profiles decide which to send.
- Confining the pointer: an absolute pointer needs none. A relative pointer needs it.
- `autoHideToolbar` in full screen: it is valid only with an auto-hidden menu bar, so the toolbar would attach on
  each capture and detach on each release, and the guest would change size each time.
- Holding back Control and Option until the chord resolves: on Virtualization.framework a delayed modifier can land
  after the click it belongs to (ADR-0035). Only Command collides with the Mac's own shortcuts, so only Command is
  held back; of the chord, only Option's release waits, and only for Control's.
- A mask key between Alt's press and release, as some remappers send to keep Windows' menus shut: the guest would get
  a key nobody pressed, where moving Option's release after Control's is enough.
- Keeping the window after a stop through `osmatesd`: agent-driven stops would leave windows behind.
- The guest agent's `power/off` of [ADR-0049](0049-shut-down-through-the-guest-agent.md) for the window's Shut Down:
  it closes the apps of every session without asking to save, so the guest could not decline.
- A module of its own for the window: the app's views live in the app target and its models in
  `OSMatesPresentation` ([ADR-0047](0047-library-window-and-machine-creator.md)); the worker's window does the same.

## Amendments

- Amends point 3 of [ADR-0005](0005-process-model.md): a worker may keep its window after its machine stops.
- Amends points 1 and 3 of [ADR-0011](0011-display-capture-and-input.md) for Virtualization.framework machines: their display takes the size
  the window or `vm resize` asks for, and screenshots, the frame stream and input use the size it shows.
- Amends point 4 of [ADR-0017](0017-macos-machines.md): a new macOS machine's display is 2880 x 1800 at scale 2.
- Amends points 2 and 6 of [ADR-0020](0020-hypervisor-devices.md): the window draws only new frames, the keyboard declares usages up
  to `0x73`, and the person's keys reach the engine's keyboard.
- Amends point 2 of [ADR-0028](0028-windows-guest-agent.md): the agent's connection also ends when the machine stops.
- Amends point 4 of [ADR-0035](0035-frames-events-and-input.md): the person's keys are one more caller of the window's input turns.
- Amends point 11 of [ADR-0043](0043-shared-folders.md): the engine's view takes the person's keys, modifiers among them, in those
  turns.
- Amends [ADR-0044](0044-display-follows-the-window.md) points 1, 5, 8, 9 and 12: a macOS guest takes scale 2 and a Mac display keeps its
  density (1), only a Windows guest gets `display/set` (5), window sizing moves to `OSMatesPresentation`, covers both
  engines and asks for nothing on opening, and `displayRequested` goes (8, 9), and Virtualization.framework
  machines resize (12).
- Amends point 10 of [ADR-0045](0045-clipboard.md): every guest gets the Edit menu, and the window changes the setting
  through `VirtualMachineService`.
- Amends point 10 of [ADR-0046](0046-hypervisor-disk-io.md): the person's pause is a second reason of the paused state, a machine the
  person paused takes snapshots, and Shut Down and `vm stop` resume it first.
- Amends point 5 of [ADR-0049](0049-shut-down-through-the-guest-agent.md): its shutdown lifts the person's pause first and asks the guest as for a
  running machine; only the host's pause turns the machine off at once. Its point 4's "once it runs" is once
  the guest can be asked, since a paused machine still runs.
- Point 13 is amended by [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md): a TPM state that cannot be saved is a host reason too, ranked with
  the full volume above the person's pause. It amends point 16 too: a stopped window also goes when the
  machine's start in another worker fails, and when the machine is deleted.
- Point 15 is amended by [ADR-0053](0053-disk-image-cloning-and-compaction.md): a stop during a snapshot waits for it, up to 2 minutes, and the
  guest's grace starts after it.
- Points 1, 5, 7, 9, 12 and 19 are amended by [ADR-0054](0054-keyboard-shortcuts-and-layouts.md): `KeyRouter` emits key transitions after the
  machine's keyboard shortcuts, Shift, Option and Control no longer wait behind Command, capture's end lets
  go of buttons too, Send Keys has more keys, and the engine's view takes no keys itself; the Mac's system
  shortcuts while the window keeps the keyboard are ADR-0054's, which hands them to the guest only for a
  macOS guest on Virtualization.framework, in captured full screen (⌘Tab) or with the worker trusted;
  captured full screen turns the app switcher off (12); the display's accessibility value says where the
  system shortcuts go (19). ADR-0054's `USBInputTests.descriptorDeclaresUsagesUpTo0xFF` replaces `keyboardDescriptorCoversUsagesUpTo0x73`.
- Points 15 and 16 are amended by [ADR-0060](0060-stops-wait-for-windows-servicing.md): Shut Down turns a Windows display on with the pointer before
  its press, its notice stays while Windows shows its update work and then says the guest did not shut down,
  Force Stop warns while Windows works on its shutdown, a Quit that meets such a wait is refused, a forced
  stop through osmatesd ends the worker, Force Quit's SIGTERM turns the machine off as a forced stop does,
  and the library shows the window of a machine that shuts down and can force its stop.
- Point 16 is amended by [ADR-0063](0063-creation-workers-end-with-creation.md): an installation's window knows it from its assignment and never
  stays.
- Point 14 is amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md): Include Memory is on by default on the engine too.
- Points 2, 3, 15 and 16 are amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md): the Machine menu and the Dock menu have Suspend, the
  subtitle says Saving Memory and Suspended, a suspended machine's window offers Resume, Quit suspends a
  machine that can, and `vm stop` and a controlling process's exit stop the machine through the worker's
  session instead of a Quit.
- Point 5 is amended by [ADR-0066](0066-keys-at-a-measured-pace.md): on Virtualization.framework the person's keys take the keyboard's
  turns with agents' keys, a key interval apart where they went 1 ms apart.
- Point 15 is amended by [ADR-0072](0072-guest-side-faults.md): a machine whose guest answers Shut Down reports `stopping` before
  it stops.
- Points 5 and 16 are amended by [ADR-0074](0074-input-lifetime-and-background-windows.md): a window opened without the person's request opens released
  and takes no keys, the menus' included, until the person comes to it, also once its machine stopped, and
  the Start of a stopped window the person came to asks osmatesd to show the new worker's window before it
  hands the person over.
- [ADR-0077](0077-agent-permissions-approvals-and-leases.md) gives the worker a Mach service of its own, shows an agent's lease below the title bar and in
  the Machine menu, and pauses the agent at the person's click, scroll or key in the display.
- Points 5, 8 and 18 are amended by [ADR-0085](0085-the-agents-pointer-and-taking-control.md): while an agent drives, the person's keys and pointer reach
  nothing and a press on the display, also in a window that is not key, takes control; the Mac's pointer
  shows over the display; the agent's pointer is one more child window.
- Points 3 and 15 and the consequence on ⌘Q are amended by [ADR-0091](0091-quitting-a-machine-asks-first.md): the worker's Quit has ⌘Q, which
  reaches it while the keyboard is released, and asks before it turns the machine off, or follows the
  setting, instead of shutting down as `vm stop` does.
- Point 3 is amended by [ADR-0092](0092-publishing-docs-with-each-release.md): About OSMates shows the library's panel without credits: the name
  OSMates, the version once, "beta" after it in a beta, and the app's copyright.
- Points 3 and 4 are amended by [ADR-0099](0099-engine-uses-usb-audio.md): Machine > Sound and the window's Sound item, a default of
  engine machines' toolbars, mute the machine and turn its microphone on or off.
- Amended by [ADR-0104](0104-shared-errors-and-recovery-actions.md): the window's alerts offer the explanation's actions, OK staying the default, and
  a start that waits for a macOS machine shows Cancel Start.
- Point 11 is amended by [ADR-0108](0108-input-coordinates-reference-display-frames.md): from a reconfiguration's begin to its end, at most 5 seconds,
  screenshots wait and pointer input that names a frame is refused, and the frame stream counts a sample
  only under the configuration made for the shown size.
- Points 13 and 15 are amended by [ADR-0109](0109-machine-sleep-and-wake-behavior.md): the Mac's sleep is one more reason of the paused state,
  after the host's volume and TPM and the person's pause; Resume, the window's Shut Down and Quit end it.
- Point 13 is amended by [ADR-0111](0111-running-machines-in-menu-bar.md): Resume lifts the pauses `PauseReason.personCanLift` names, the person's and the
  Mac's sleep (ADR-0109), and the menu bar extra pauses and resumes too.
- Points 5, 6, 8 and 19 and "Confining the pointer" are amended by [ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md): Machine > Capture Pointer
  keeps the Mac's pointer for a relative mouse on engine windows of Windows and Linux, ⌃⌘P reaches the menus
  while the keyboard is captured, the chord releases both, and mouse motion spoils it while the pointer is
  held.
- Amended by [ADR-0114](0114-windows-driver-updates-and-display-recovery.md): Start with Basic Display is Start's Option alternate, and the window's subtitle
  says Basic Display and Installing Windows Drivers.
- Point 11 is amended by [ADR-0136](0136-debian-desktop-creation-with-xfce.md): a Linux X11 desktop takes the window's size through the agent, the
  display counts as resizing until the agent answers, at most 10 seconds, and a Linux display on
  Virtualization.framework takes widths in steps of 8.
- Points 2 and 3 are amended by [ADR-0086](0086-worker-enforces-network-egress-policy.md) on 2026-11-03: the Machine menu gains Restart and a Network
  Access submenu, without key equivalents, and Show Network Activity, and the subtitle says "Network off
  until you choose Machine > Restart" for a detached allowlist run and Network Blocked for a blocked one.
- Points 3 and 4 are amended by [ADR-0144](0144-macos-audio-configuration-at-startup.md) (2026-11-03): Machine > Sound and the Sound item on macOS
  machines on Virtualization.framework, whose changes apply from the next start and whose lines say what
  this run plays and records; a spec file's machine there shows them with Mute and Microphone off, as its
  spec file decides both.
- Amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-06): the window's subtitle, agent accessory, paused and stopped page,
  menus (Machine and I/O) and toolbar items come from the shared engine and standard controls, the capture
  notice's HUD goes, and the toolbar stays in full screen while the machine keeps the keyboard and pointer.
- Points 2 to 4, 12, 14, 18 and 19 are amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-07), and so is ADR-0086's line
  above. Point 2: while the machine keeps the keyboard or pointer the subtitle says how to release it, over
  any status; otherwise it says the shared status word when the machine does not simply run (Stopped, not
  Shut Down; Failed, not Stopped), else the agent, else "Click to type" for a window the person has not come
  to, with a copy joining as a second clause; the Dock menu is the engine's `dockMenu`: Start, Pause or
  Resume, Suspend, Shut Down and Take Snapshot…. Point 3: the menus split so none runs past one screen. View
  adds Always Show Toolbar in Full Screen. Machine is the engine's `machineWindowMenu` in groups: Start, Pause or
  Resume with ⌘R, which never pauses, and Start with Basic Display (⌥⌘R) as its Option alternate, Suspend,
  Shut Down (⇧⌘R), Restart and Force Stop…; Take Snapshot… and Show Snapshots; Machine Settings… (⌥⌘,); Show
  in Library, Show Agent Activity and Show Recordings; Take Control, Resume Agent, End Agent Session and
  Undo Agent Session…. A new I/O menu keeps the person's input and the machine's devices: Capture or Release
  Keyboard, Capture Pointer (⌃⌘P), Send Keys, Keyboard Shortcuts, Clipboard, Sound, Disc and Network Access,
  which ADR-0086 put in Machine. Help has OSMates Help (⌘?). Point 4: the toolbar's items come from the
  engine's `machineWindowToolbar`: Start, Pause or Resume, Shut Down and Take Snapshot, then Keys, Clipboard for
  Windows and Sound; Force Stop, Restart and Capture Keyboard are in the palette. Point 12: full screen
  keeps the toolbar, with the title and subtitle, while View > Always Show Toolbar in Full Screen is on, the
  worker's defaults key `AlwaysShowsToolbarInFullScreen`, on by default; turned off, the toolbar goes for the session as before;
  `autoHideToolbar` is never used, and a capture or a release still never resizes the guest. Point 14: the sheet
  is `TakeSnapshotForm` (Name, Include Memory) with Take Snapshot and Cancel, following the machine's state while
  it shows; a stopped library machine's window takes a snapshot of its disks only, and a paused one without
  memory says its disks are saved as after a power cut. Point 18: the capture notice and the paused overlay
  are gone, and only the agent's pointer is a child window. Paused, stopped, failed and suspended are one
  state page in the display's place, window content: a paused page says why, with Resume where the person
  can lift the pause, and Return resumes; Virtualization.framework's screenshots and the library's
  thumbnails of a paused machine show the page, not the guest. Point 19: while the keyboard is held the
  subtitle says "Press ⌃⌥ to release the keyboard", or with the pointer "Keep the mouse still and press ⌃⌥
  to release the pointer and keyboard"; while VoiceOver runs, which keeps that chord, it and the display's
  help name I/O > Release Keyboard; VoiceOver hears it as an announcement at the first capture and after the
  person's release, and the Capture Keyboard item's help says what stays with the Mac. A detached allowlist
  run's subtitle says "Network Off Until Restart".
- Points 10 and 11 are amended by [ADR-0157](0157-accelerated-linux-graphics.md) (2026-11-09): a Linux window asks
  at the machine's scale, which Machine Settings > Display's Retina, `vm resize` and `vm_resize` change, where a
  virtio scanout asked at scale 1; only a Mac display keeps the scale its window gave it.
- Point 10 is amended by [ADR-0170](0170-host-memory-heat-and-displays.md) on 2026-11-10: outside full screen, what
  AppKit does to a window while the Mac's displays change asks the guest for nothing, and once they settle a window
  larger than its screen, or one AppKit resized, takes its display's size fitted into the screen.
- Points 1, 5 and 6 are amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-10: the remote window on a paired Mac
  takes input by the same rules, `KeyRouter`, `CaptureState` and the release chord, keys by place and only text typed
  on the guest's layout; its points are the guest display's pixels, mapped from the video it shows (`ViewGeometry`);
  a view's input counts point 5's 50 ms between the keyboard and the pointer in its allowance.
- [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: while a paired Mac or a browser views the machine, the
  window shows "Viewed from" and the devices' names with the `eye` symbol in an accessory under the toolbar, from the
  runner's report, on the display and the stopped page alike.
- [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: a paired Mac's window of the machine offers Start or
  Resume, Shut Down, Take Control, Resume Agent, End Agent Session, Undo Agent Session…, Sign In and Send Keys in its
  toolbar, and Suspend too in the app's Machine menu while it is in front, with this window's keys and groups. Send
  Keys' words are `SendKeysWords` in OSMatesInterface, which this window reads too.
- Points 1, 5 and 7 are amended by [ADR-0175](0175-accelerated-linux-input-through-the-agent.md) on 2026-11-11: a
  Linux machine with 3D acceleration has no `PersonInput`. Its window's input goes as on the engine, keys from the
  router and the pointer from `AcceleratedInputView`, through the runner's input turns. Its Send Keys offers every key
  and the Keys a Mac Keyboard Lacks submenu, since the guest agent's keyboard has them all.
- Point 17 is amended by [ADR-0189](0189-120-hz-on-the-engine.md) (2026-11-12): while the GPU's frames come the
  link runs at the screen's rate, 120 Hz on ProMotion and 60 where the screen gives none, and runs on for 250 ms
  after the last frame before it pauses.
- Points 1, 2, 4 and 10 are amended by [ADR-0188](0188-several-displays-on-the-engine.md) (2026-11-12): a Windows
  machine's displays after the first each have a window of their own, "<machine> (Display N)", with this window's
  toolbar, decided by `DisplayWindowSet`; they take no input and ask the guest for no size.
- Point 17 is amended by [ADR-0202](0202-app-window-spike.md) (2026-11-13): a Debug worker's app window spike shows
  companions of the engine's display view, which the display wakes once per frame each has not taken, as it wakes this
  window's view, and which share one image a frame with it while any exist. This window's view is unchanged.
- Points 3 and 4 are amended by [ADR-0198](0198-usb-camera-on-the-engine.md) (2026-11-13): the toolbar's Camera item,
  filled and green while the Mac's camera reaches the guest, and I/O > Camera, both with the camera's switch and its
  state.

Tests: `KeyRouterTests`, `CaptureStateTests`, `FullScreenPresentationTests`, `MachineCommandsTests`, `StopPolicyTests`, `DisplayLayoutTests`, `DisplayWindowSizingTests`, `MachineWindowModelTests`, `PersonInputTests`, `DisplayCaptureTests`, `MacKeyCodesTests`, `SendKeysTests`, `VirtualMachineStateTests`, `DisplayTests`, `MachineTemplateTests`, `DisplayPresetTests`, `macOSDefaultsToRetina`, `fitsTheMainScreen`, `FramebufferKeyTests`, `USBInputTests`, `keyboardDescriptorCoversUsagesUpTo0x73`, `f13ReachesTheKeyboardReport`, `RedrawScheduleTests`, `MachineDisplayTests`, `wakesTheViewOncePerFrameItHasNotTaken`, `wakesTheViewAtTheSameStackDepthFrameAfterFrame`, `VirtioGPUTests.tellsOfEachFlushAndCursorMove`, `MachineHoldsTests`, `VirtualCPUTests.aStoppedMachineGoesWithItsVCPUs`, `USBSerialPortTests.aResetEndsTheConnection`, `VirtualMachineRunnerTests`, `pausesAndResumesTheMachine`, `snapshotsAPersonPausedMachineWithoutAFlush`, `aResumeWaitsForASnapshotInFlight`, `aLostNetworkKeepsThePause`, `shutDownOfAPersonPausedMachineResumesAndAsks`, `aRequestKeepsTheMachineRunning`, `releasesTheMachineWhenItStops`, `aStopThroughOsmatesdResumesThePersonsPauseFirst`, `turnsOffAMachineTheHostHoldsThoughThePersonPausedIt`, `liftsAPauseInFlightWhenTheShutdownStarts`, `refusesThePersonsPauseDuringTheShutdown`, `turnsOffAPausedMachineWhoseSnapshotOutlastsTheGrace`, `turnsOffAPersonsPauseThatCannotBeLifted`, `asksARestoringMachineOnceItCanBeAsked`, `asksAMachineOnceItsSnapshotEnds`, `forceStopEndsTheShutdown`, `aStopThroughOsmatesdAfterTheWindowsShutDown`, `reportsNothingAfterTheGuestHasStopped`, `VirtualMachineRunnerDisplayTests`, `resizesAVirtualizationDisplay`, `aVirtualizationRequestWithoutAnEndFails`, `asksAMacDisplayAtTheWindowsScale`, `MachineLibraryTests.stagesAMacOSMachineFromTheNewestRestoreImage`, `VirtualMachineToolboxTests`, `infoSaysWhyAMachineIsPaused`, `resizeOfAVirtualizationMachineSaysShownOrKept`, `VirtualMachineSupervisorTests`, `forwardsPauseAndResume`, `forwardsResumeOfAPausedMachine`, `snapshotsAMachineThePersonPaused`, `resizesVirtualizationMachinesWithoutAScale`, `resizesAMacDisplayAtItsDensity`, `MessageEnvelopeTests.roundTripsPauseAndResume`, `VirtualizationWindowUITests`, `EngineWindowUITests`, `IntegrationTests.DisplayControl`, `pausesAndResumes`, `resizesTheDisplayAndInputFollowsTheShownSize`, `typedTextArrivesAsKeystrokesWithShift`, `IntegrationTests.HypervisorEngine.pausesAndResumes`, `IntegrationTests.Snapshots.snapshotsAPausedMachine`, `IntegrationTests.Windows`, `IntegrationTests.MacOS`, `MachineWindowSubtitleTests`, `theStatusComesBeforeTheAgentAndTheAgentBeforeClickToType`, `saysHowToReleaseWhileTheKeyboardIsHeldOverAnyStatus`, `namesTheMenuWhileVoiceOverRuns`, `aCopyJoinsAsASecondClause`, `theNetworkShowsOnlyWithTheModelsNotice`, `CaptureStateTests.announcesAtTheFirstCaptureAndAfterAPersonsRelease`, `FullScreenToolbarPreferenceTests`, `MachineStatePageTests`, `thePersonsPauseHasResume`, `aFullDiskSaysWhyWithoutResume`, `MachineWindowChromeViewsTests.theToolbarTakesTheEnginesActions`, `MachineWindowMenusTests`, `theMachineMenuIsTheEnginesInItsGroups`, `theMachineMenuKeepsItsKeys`, `theDockMenuSaysWhatTheToolbarSays`, `SnapshotSheetModelTests`, `readsTheEnginesMemory`, `followsTheMachine`, `MachineActionsParityTests.theWindowTakesEverySnapshotTheEngineAllows`, `MachineSettingsNetworkWordsTests.aNetworkOffUntilRestartReadsAlikeEverywhere`, `MachineWindowScreenshots`, `MachineWindowMenusScreenshots`, `testAPausedMachinesScreenshotShowsItsPage`, `testReturnResumesFromThePage`, `testTheSubtitleSaysHowToReleaseWhileCaptured`, `EngineWindowUITests.testViewMenuTurnsAlwaysShowToolbarInFullScreenOver`, `VirtualizationMenuUITests`, `testCommandRResumesAndNeverPauses`, `testTheIOMenuHoldsTheWindowsInput`, `testShowInLibrarySelectsTheMachine`, `RemoteMachineWordsTests.everySendKeysEntryHasItsOwnTitle`, `RemoteMachineModelTests.sendKeysGoesAsTheViewsKeysAndOffersWhatTheEngineTakes`.
