---
status: accepted
date: 2026-12-09
---

# ADR-0249: Windows apps show in Mac windows of their own, and each app gets a launcher in Applications

## Context

- A Windows machine on the engine has one display: viogpudo has one child and one view, and every guest window is in
  its one framebuffer ([ADR-0030](0030-virtio-gpu.md), [ADR-0188](0188-several-displays-on-the-engine.md)). The 2D
  GPU's frame is an image; an accelerated GPU's scanout is presented into a Metal texture
  ([ADR-0157](0157-accelerated-linux-graphics.md), [ADR-0193](0193-accelerated-gpu-on-the-engine.md)). The Mac's
  pointer wears the guest's cursor and frames leave it out ([ADR-0226](0226-displays-extend-one-desktop.md)). The
  display's size follows the machine window, at the machine's scale of 1 or 2 guest pixels a point
  ([ADR-0044](0044-display-follows-the-window.md)).
- [ADR-0202](0202-app-window-spike.md) built a Debug spike: the agent's `windows/watch` lists one app's windows with
  DWM's frames, a companion view crops the display to one window, and a keyed view clears a magenta desktop. Its
  decisive `app-window` run never happened, so its latency numbers are unmeasured.
- A Dock tile, the menu bar's app name, the app switcher, the Dock's and Window menu's window lists, Mission
  Control's app windows, Hide and ⌘` all belong to one process, and its name and icon come from its bundle.
  [ADR-0009](0009-per-vm-dock-identity.md) kept one worker per machine and generated no bundles.
- On 2026-12-09 the person who leads OSMates chose: each Windows app gets its own Dock icon, Launchpad and Spotlight
  entry through app bundles OSMates generates, as part of this work; the Mac windows are borderless and show the
  guest window with its own Windows title bar; the feature is Free.
- Apple silicon runs signed code only. A bundle's signature seals its `Info.plist` and resources, so a bundle with its
  own name and icon has to be signed after it is written. OSMates' Developer ID key is not on the person's Mac;
  `codesign(1)` ships with macOS and signs ad hoc. Gatekeeper assesses quarantined files, and a file a local program
  writes carries no quarantine unless that program asks for it. `LSRegisterURL` tells LaunchServices of a new bundle.
  Spotlight and the Apps view list bundles under `~/Applications`.
- `IOSurfaceCreateXPCObject` and `IOSurfaceLookupFromXPCObject` hand a surface to another process, and Metal makes a
  texture of one (`makeTexture(descriptor:iosurface:plane:)`). An anonymous `XPCListener` has an `XPCEndpoint`, which
  an `XPCDictionary` carries. `XPCReceivedMessage.senderSatisfies(_:)` checks each message's sender against a
  requirement, and LightweightCodeRequirements has `CodeDirectoryHash`.
- `NSWindow.windowNumbers(options: .allApplications)` lists the visible windows of every app, front to back. Since
  macOS 14 activation is cooperative: only the active app hands it on, by yielding to another that then calls
  `activate()`, or in one step with `NSRunningApplication.activate(from:options:)`. A borderless window does not
  become key unless its class says so. A window's clear pixels pass mouse events to what is under them
  unless `ignoresMouseEvents` is set to false.
- In Windows, `DWMWA_EXTENDED_FRAME_BOUNDS` is the frame a person sees and `GetWindowRect` adds the invisible resize
  borders. Windows 11 rounds a top-level window's corners by 8 pixels at 96 DPI and a menu's by 4, and not a maximised
  window's; Windows 10 rounds none. `SetForegroundWindow` works only for a process that may set the foreground, such
  as the one that sent the last input, and `SendInput` makes its caller that process. Until the window's thread takes
  the activation, `GetForegroundWindow` names no window. UIPI keeps a medium integrity process from moving or
  ordering an elevated window. The shell's `AppsFolder` lists the Start menu's apps by parsing name, which is the
  AppUserModelID for packaged apps and shortcuts that carry one. `IShellItemImageFactory` draws an item's icon. The
  elevation prompt shows on the secure desktop, and the agent answers -32008 there, on the lock screen and with
  nobody signed in.
- Other apps' window modes are known for dialogs that open behind their window, drop-downs that take several clicks,
  and launchers named with codes that break automation tools
  (osmates-internal `research/2026-12-07-desktop-vm-apps.md`).

## Decision

1. **What it is.** The apps-only view (`Seamless` in the code) shows each window of the guest's apps as a Mac window of its own, at the place it
   has in the guest, and hides the machine window. It serves Windows machines on the engine whose agent answers; it is
   Free. Linux and macOS agents answer its methods with -32007, and their windows offer none of it.
2. **Entering and leaving.** View > Show Apps Only (⌃⌘A) and the toolbar's Apps Only item in the machine window;
   View > Show Desktop (⌃⌘A) in the worker's and each launcher's menus and the worker's Dock menu;
   `osmates vm apps-only <machine> on|off`; the MCP tool `vm_apps_only` (operation `input`); and any launcher (point
   12), which starts the machine in the apps-only view when it is off. The worker refuses, with the reason, when no
   agent answers, nobody is signed in, or the screen's visible area is under 1,024 by 720 points; for an app a
   launcher opens, whose machine it may have just started with the machine window hidden, nobody signed in shows the
   sign-in screen whole at the desktop's place instead, as point 14 has it, and the app opens once someone signed in.
   A machine in full screen leaves it first. Leaving closes every app window, quits
   launchers that have none left, and shows the machine window, whose display follows it again. The mode is not
   saved: a machine starts in it only from a launcher.
3. **The guest's desktop on the Mac's screen.** One screen: the one holding the machine window, or the main screen
   when a launcher starts the machine, since Windows on the engine has one display. The worker asks for the display
   size whose work area is the screen's visible frame at the machine's scale, so the menu bar and the Dock stay the
   Mac's, and a maximised window fills what a Mac window would. The taskbar lies outside the work area, past the visible
   frame, and is never shown. The size keeps the rule of [ADR-0206](0206-retina-and-hdr-displays-for-windows.md)
   (a width that is a multiple of 8, up to 8,184 pixels a side and 16,777,216 in all); a screen past that gets the
   largest size the rule allows, centred. `SeamlessLayout` maps a guest pixel (x, y) on
   the display to the Mac point (originX + x / scale, originY - y / scale) and back; it is recomputed when the
   screen's parameters change, and the display is resized again.
4. **Which windows.** Every visible top-level window of the person's desktop that is on the GPU's display and not
   cloaked, minimised ones included, except the shell's desktop and taskbar (`Progman`, `WorkerW`, `Shell_TrayWnd`,
   `Shell_SecondaryTrayWnd`). Main windows, windows owned by another (dialogs), popups, tool windows, menus and
   tooltips each become one. The Start menu, Search and the shell's other windows sit in bands of their own, which
   neither `GetTopWindow`'s chain nor `EnumWindows` reaches; the one that holds the foreground is listed first, above
   every desktop window, so the Start menu shows while Windows has it open. A window with no frame is left out. The
   agent lists at most 128; the worker shows the 64 nearest the top and logs the rest.
5. **The agent's methods** (Windows, through the resident helper; unknown fields refused):
   - `windows/watch`: params `after` (a generation) and `waitMs` up to 10,000, parked as ADR-0202 point 3 has it. It
     answers `generation`, `woke`, `display` (the GPU source's rectangle and DPI), `workArea`, `foreground` and
     `windows`: handle, process, `image` (the program's file name), `app` (the window's AppUserModelID: the window's
     own, else its packaged process's, else the id of the Start menu shortcut whose target is its program, else its
     program's path with a known folder's GUID in place of the folder, the form `AppsFolder` uses; the shortcut's id
     reaches apps such as Squirrel's Electron apps, which set it for their whole process, and paths compare without
     case, a program in Squirrel's `app-<version>` folder matching its root's), title cut to 256 UTF-16 units with
     `titleCut`, `frame` (DWM's extended frame bounds), `outer` (`GetWindowRect`), z in the chain, DPI, state,
     `ownedBy`, kind (`main`, `owned`, `popup`, `tool`, `menu` or `tip`), `topmost`, `activates` (false for
     `WS_EX_NOACTIVATE`, menus and tooltips), `enabled`, `corners` (`round`, `small` or `square`, from the build, the
     state and `DWMWA_WINDOW_CORNER_PREFERENCE`) and `elevated` (above the helper's integrity, which UIPI keeps from
     moving or ordering it). The lock screen, the elevation prompt and no
     one signed in answer -32008 as `accessibility/tree` does. It replaces ADR-0202's `windows/watch`.
   - `windows/arrange`: `order`, at most 128 handles front to back, placed with `SetWindowPos` after one another
     without activating; it answers the generation after. Before it moves a window, here and for `place`, the helper
     sends its thread `WM_NULL` with a limit of 250 ms, once a thread; a window whose thread does not answer is placed
     with `SWP_ASYNCWINDOWPOS`, so a busy app never holds the helper.
   - `windows/act`: `handle` and `action`: `focus` (point 9's mouse input that moves nothing, then
     `SetForegroundWindow`, answering whether the window is the foreground once Windows names one, within 250 ms),
     `place` with an `outer` frame (`SetWindowPos` without activating or reordering), `minimize`, `restore`,
     `maximize` or `close` (`WM_SYSCOMMAND` with `SC_CLOSE`, as the close button sends). The helper acts only on a
     visible top-level window of the person's desktop that point 4 would list.
   - `apps/list`: params `after` (a digest) and `waitMs`; it answers `digest` and `apps`, at most 512: `id` (the
     parsing name in `AppsFolder`), `name` cut to 128 units, and `icon`, the SHA-256 of its pixels. Only programs and
     packaged apps, not documents or links, and File Explorer (`Microsoft.Windows.Explorer`), whose item names the
     shell location it opens (`::{52205FD8-...}`) rather than its program, explorer.exe in the Windows folder. That
     program's windows carry no AppUserModelID of their own and take File Explorer's, also before the helper read
     `AppsFolder`, as the taskbar groups them; a Control Panel window, which is one of them, goes with File Explorer
     too. The helper reads `AppsFolder` again on a change to the Start menu's folders or every 60 seconds while a call
     is parked.
   - `apps/icon`: `id` and `size` 256; it answers the width and height and, beside the JSON, 256 by 256 premultiplied
     BGRA pixels from `IShellItemImageFactory`.
   - `apps/open`: `id`; `ShellExecuteExW` of `shell:AppsFolder\<id>` in the person's session.
6. **What the host trusts.** `GuestWindowList`, `GuestAppList` and `GuestAppIcon` refuse, as a protocol violation that
   ends the connection, what no Windows gives: more than 128 windows or 512 apps, a coordinate past 32,767 either way,
   a frame turned inside out or not inside its `outer`, more than 64 pixels of border on a side, a DPI outside 96 to
   480, a text past its length (title 256, name 128, image 260, app and id 512 units), a z or a handle that repeats,
   a handle of 0, a window owned by itself or in a loop, a work area without a display, an app id listed twice (by its
   UTF-16 units, as Windows compares ids, so two ids that differ only in their Unicode form are two apps), a digest or
   hash that is not 64 lowercase hexadecimal digits, an icon whose bytes are not exactly its pixels or whose hash is
   not theirs. A window's place on the Mac is the part of its `outer` rectangle on the display the host shows, never
   the size the guest names, as ADR-0202 point 4 had it, and in the screen's visible frame, so an app window covers
   neither the menu bar nor another screen; a window with no part there, as one over the taskbar's place, gets no Mac
   window. Titles and names shown on the Mac are escaped and cut by `HostText` (128 bytes for a title).
   `agent-replies` fuzzes the three.
7. **Frames.** `SeamlessFrames` in the worker keeps three IOSurfaces at the display's size. For each new frame it fills
   the next one that no host is still reading: the 2D GPU's image is copied in, an accelerated scanout is presented
   into a texture made on it without the cursor. It tells every host the surface, its frame number and the display's
   size; a host crops its windows' rectangles out of it with one Metal blit each and answers when its GPU is done with
   it. A window shows its last frame until a newer one has its rectangle, so a restore, a move or a resize never shows
   black. A host holds the newest frame it got and lets an older one go once its GPU drew a newer one; one that still
   holds two gets no newer frame, and once it lets one go the display's frame is filled again, so every host ends on
   the latest. A host that still holds a frame a second after a newer one came is hung or gone: it stops holding any,
   checked every 250 ms while frames go and whenever a frame finds every surface held, so one hung launcher never
   stops the other windows' frames. Frames go while an app window is visible, and while the guest restored a window
   its host still has minimised, so that a frame waits for it as the Mac shows it; they stop while no app window is
   visible, and a present the GPU ends after they stopped goes to no host, so no host holds its surface.
8. **App windows.** Each Mac window that shows a guest window is a borderless `NSWindow` whose frame is the part of the
   guest window's `outer` rectangle that point 6 keeps. Its content is the crop of `frame` in that part, inset by the
   borders, with corners of 8 or 4 pixels at the window's DPI for `round`
   and `small`; the borders stay clear and take the pointer (`ignoresMouseEvents` set to false), so Windows' own resize
   borders work from the Mac. The window is not opaque and has a shadow, which macOS draws from its pixels. All are at
   the normal level, so no guest window covers another app's window by being topmost, the menu bar, or anything of
   the system. A window that `activates` and is enabled, of kind `main`, `owned` or `popup`, can become key and main;
   the agent reports dialogs as popups and drop-down lists as tool windows, so menus, tooltips, tool windows and
   windows that do not activate never become key, and a press on them goes to the guest without any other step, so a
   drop-down opens and picks with one click each. A `main` or `owned` window that activates is in the Window and Dock
   menus under its escaped title. Tooltips ignore input and pass the pointer through. Full screen and tab joining are
   off.
9. **Order and focus.** The Mac's order wins, and the guest's foreground follows the person.
   - Order: whenever the order changes among app windows (a window becomes key or main, an app activates or hides),
     the worker reads it with `windowNumbers(options: .allApplications)` and sends it with `windows/arrange`. A window
     owned by another is always ordered right above it on the Mac, so a dialog never opens behind its window. A press
     on a window that another guest window covers at that point in the latest list waits for `windows/arrange` to
     answer before it reaches the guest. UIPI keeps the helper from ordering elevated windows, which stay where they
     are in the guest.
   - Focus from the Mac: the worker asks `windows/act focus` when the guest's foreground is another window and an app
     window becomes key on the Mac (as ⌘Tab, the Dock, ⌘` or a click makes it), is restored from the Dock, has its app
     opened, or gets a key or a paste. Windows lets only the process that sent the last input set the foreground, so
     the helper first sends one relative mouse move of 0 by 0 (`SendInput`), which moves nothing and makes it that
     process, then calls `SetForegroundWindow`. Windows names no foreground while the window's thread takes the
     activation, so the helper waits up to 250 ms for `GetForegroundWindow` to name one and answers whether it is the
     window. The helper sends that input only inside `focus`, and only when the window is not the foreground already;
     it never sends one on its own. An elevated window takes the focus as any other does.
   - Keys: a key reaches the guest only while the guest's foreground is the key Mac window's guest window, one it
     owns, or a window of its process. Else the worker asks `focus` and holds keys for up to one second, then drops
     them with the system's beep, which a hung window or one Windows still refuses gets.
   - Focus from the guest: when the guest's foreground moves on its own (an app opened a window, a dialog came up),
     the window's host orders it to the front of its app's windows. If a launcher or the worker is the active app,
     that app activates the window's host itself with `NSRunningApplication.activate(from:options:)`, in one step, so
     no activation races another, and the window is key once its host is active; otherwise the window's host bounces
     its Dock tile once (`requestUserAttention(.informationalRequest)`), as macOS has background apps do, and nothing
     activates.
10. **Moving, resizing, minimising, closing.** The guest's own title bar and borders move and resize its windows, and
    each Mac window follows the next list with the frame it came with. A frame the Mac changes itself, such as window
    tiling, goes to the guest with `windows/act place`. A window minimised in the guest is miniaturised on the Mac with
    its last frame; a window restored from the Dock asks `restore`, then `focus`. ⌘M and Window > Minimize ask
    `minimize`. A window that leaves the list closes. Window > Close, which has no key equivalent as ⌘W is the guest
    app's, and a launcher's Quit ask `close`, which lets the app ask to save.
11. **Pointer, keys and clipboard.** A host sends its pointer in screen points, and the worker maps them through the
    desktop's layout, not the window's, so a drag past a window's edge and a moving title bar stay where the person
    points. Keys go through the worker's `KeyRouter` for that host, as the machine window's do with the keyboard
    captured, and the host's menus keep ⌘Q, ⌘H, ⌥⌘H, ⌘M, ⌘` and ⌘V. The guest has one keyboard: when the key app
    window moves to another host's, or no app window is key as another Mac app became active, every key the earlier
    host's router holds in the guest goes up, as the machine window's capture lets go when it resigns. The clipboard keeps ADR-0045: guest changes
    cross to the Mac while an app window is key; ⌘V in a launcher reads the pasteboard in that action, as the
    machine window's paste does, and hands text, images and file URLs to the worker, which puts them in the guest and
    presses paste.
12. **Launchers.** OSMates.app holds `Contents/Helpers/OSMates App.app`, a signed template that links only system
    frameworks and two static modules of OSMates (`OSMatesSeamlessWire`, `OSMatesSeamlessHost`), one program in a
    Debug build too (`ENABLE_DEBUG_DYLIB` off), as the code library Xcode splits a Debug program into keeps OSMates'
    team ID, which an ad hoc launcher may not load. For each app in the
    guest's list, osmatesd writes a copy to `~/Applications/OSMates/<machine name>/<app name>.app`:
    - its bundle identifier is `com.osmates.OSMates.App.` and 32 hexadecimal digits of the SHA-256 of the machine's
      identifier and the app's id, so no guest text is in it; its `Info.plist` names the app (`CFBundleName` and
      `CFBundleDisplayName`, both its cleaned name below), the machine and the app id, written with
      `PropertyListSerialization`;
    - its file name is the app's name with `/`, `:`, control characters and a leading dot taken out, runs of dots made
      one, cut to 64 characters, and a number after it when another app or a bundle that is not the machine's launcher
      has that name; never a code;
    - its icon is the guest's 256 pixel icon with OSMates' icon at a third of its size over the lower trailing corner,
      as the Dock shows a minimised window's app, so a guest app never looks like a Mac app; osmatesd draws it and
      writes the `.icns` with ImageIO from pixels it checked, and decodes nothing the guest sent;
    - its files are written anew from the template's data, modes and links, as a program writes its own files. A
      copy through FileManager or copyfile(3) would carry the quarantine of the download OSMates came in, and
      Gatekeeper would refuse the copy as an app no one notarized; written anew, a launcher is code made on this Mac,
      as a local build is, and its code is the template's, which Gatekeeper checked with OSMates when the person first
      opened it. It is signed ad hoc with
      `/usr/bin/codesign --force --sign - --preserve-metadata=entitlements,flags --identifier <bundle identifier>`,
      which keeps the template's hardened runtime and Enhanced Security entitlements, then registered with
      `LSRegisterURL`. osmatesd keeps each launcher's code directory hash, its app and its build in the library
      (`launchers.json`).

    A machine's launchers are in the folder of its cleaned name, with " 2", " 3" after it while another machine's
    launchers are in that folder; a rename that changes only the letters' case moves the folder too. osmatesd reads
    `launchers.json` as it wrote it: a folder that is not a clean name counts as no launchers, and a record whose file
    is not a clean name, whose identifier is not the machine's for its app, or whose hash is not 40 lowercase
    hexadecimal digits is left out. Every path it moves, writes or deletes is one entry right inside
    `~/Applications/OSMates` or the machine's folder there, never a link, and it never writes over or removes a bundle
    whose `Info.plist` does not name the machine.

    At most 256 launchers a machine. osmatesd writes them when the apps-only view starts and when `apps/list` answers
    a new digest while it runs; the worker sends a machine's list at most once each 30 seconds, the latest one, so a
    guest that keeps changing its apps does not keep osmatesd writing. osmatesd removes the launchers whose app left the
    list, moves the folder with the machine's name, removes the launchers with the machine or when the setting goes
    off, and writes every launcher again when its build is not osmatesd's.
13. **Launcher sessions.** osmatesd serves `com.osmates.OSMates.Daemon.launcher`, which takes any process; each
    message must satisfy `CodeDirectoryHash` of a launcher in `launchers.json` as last saved, read without waiting for
    launchers being written, else the session ends. A launcher sends its machine, app and build. osmatesd starts the
    machine if it is off, has the worker show apps only, and hands back an endpoint of the worker's for that app.
    Started by the person, the launcher asks the worker to open the app (`apps/open`) unless it has windows, which come
    to the front. When a window of an app with a launcher appears and the launcher is not running, the worker asks
    osmatesd to open it (`NSWorkspace`, without activating, with `--shown-by-osmates`) and gives it that app's windows;
    windows of an app without one, or whose launcher has not answered within 2 seconds, stay in the worker under the
    machine's Dock tile, as with the setting off. A launcher quits 2 seconds after its app's last window closes, and
    when the apps-only view ends or the machine stops. Quit asks `close` for each main window and quits once they are
    gone, or cancels after 10 seconds while one still shows. A launcher that cannot host its app, as osmatesd refused
    it, did not answer or is not installed, says why in an alert when the person opened it, and quits; one osmatesd
    opened for windows the guest shows quits with the reason in its log and no alert, as nobody waits on it, an alert
    would take the activation from the app the person is in, and those windows stay in the worker.
14. **When the desktop is not the person's.** On the lock screen, the elevation prompt and the sign-in screen, when
    `windows/watch` has not answered for 5 seconds, and when the agent does not answer or its connection closed, as
    point 6's refusals close it, the worker shows the whole display in one borderless window at the desktop's place
    and asks again until the agent lists windows. While the worker or a launcher is the active app, that window comes
    over the app windows and is key, a launcher first handing the activation to the worker; while another app is
    active, it goes right above the front-most app window, under that app's windows, and the worker's Dock tile
    bounces once. App windows keep their last frames meanwhile. Only a machine that pauses, suspends or stops, or the
    person, ends the apps-only view; it ends its launchers' sessions with it.
15. **The setting.** Each Windows machine on the engine has `appLaunchers`, on unless set off: `osmates vm set
    --app-launchers on|off`, Settings > Machine > Display, and `vm_info`. Off, every window stays in the worker and the
    launchers go.
16. **What the guest checks measure.** On a clone of the current Windows base: Notepad and File Explorer each in Mac
    windows of their own, under their own Dock tiles; typing and clicks reach the window under the pointer; a drag of
    each title bar and border, a minimise and a restore show no black frame; a drop-down opens and picks with one
    click each; a dialog opens above its window; ⌘Tab between the two, to and from an elevated window, and right after
    the lock screen moves the guest's foreground (`focus` answers true), and a key typed into an app window that is not
    the foreground reaches it without a beep; the elevation prompt and the lock screen show the whole display; input
    to frame in an app window, median and p95, against the machine window's, as ADR-0202 point 10 set the bar: at most
    one refresh of the Mac's screen more.

## Consequences

- Each guest app is a Mac app to the person: Dock tile, ⌘Tab, Hide, ⌘`, the Window menu and Mission Control work per
  app, and Spotlight and the Apps view find it by its name, with OSMates' corner on its icon.
- Launchers are code the person's Mac signs ad hoc. They are not Developer ID signed or notarized, and cost about
  2 MB each. They keep the hardened runtime and Enhanced Security's entitlements, which macOS 27 takes from ad hoc
  code: measured on 2026-12-09, a template so signed started, and a copy with a restricted entitlement was killed as it
  started. osmatesd knows them by their code directory
  hash, so a changed launcher no longer reaches a machine. A launcher can do what the person's command line can do to
  its machine's display and input, nothing on others.
- The guest draws pixels anywhere on the Mac's screen below the menu bar, without OSMates' chrome, inside windows
  that macOS names after guest apps. The OSMates corner on the Dock icon and the menu bar's app name tell them apart;
  a guest can still draw something that looks like a Mac dialog inside its window. The threat model lists it.
- Every frame is copied once into a surface, 22 MB at 2,940 by 1,838, which costs about one core's tenth at 60 frames
  a second on the 2D GPU; an accelerated scanout costs one GPU present more. Hosts blit only their windows' crops.
- Focus that starts on the Mac rests on Windows letting the process that sent the last input set the foreground. On
  a clone of the Windows base on 2026-12-10, each try right after a click made another app window the foreground:
  `SetForegroundWindow` alone was refused for every window that was not the foreground already, so after ⌘Tab keys
  waited 1 second and were dropped until a click. With the input first, `focus` answered true 30 times in 30 over
  Notepad, File Explorer and Edge, 10 each; 10 in 10 each way to and from Registry Editor run as administrator; and
  10 in 10 right after the lock screen. A key typed into Notepad while another app had the foreground reached it 10
  times in 10, input to frame median 33 ms and p95 73 ms. Read at once after the call, `GetForegroundWindow` named no
  window in 26 of 30 tries, which the 250 ms wait covers. A window whose thread does not take the activation within
  it still gets the beep.
- Measured on that clone, with keys through Notepad's launcher: input to frame on the Mac's screen (ScreenCaptureKit)
  median 16 ms and p95 49 ms, against median 80 ms and p95 122 ms in the machine window with the view off; the worker
  took 14% of a core with two app windows idle and 81% while typing, guest included, and each launcher 0 and 3%.
  No frame of any window was black. Frames stop while every app window is covered on the Mac, as by another app's
  window, and go again once one shows.
- A launcher's keys reach the guest whole and in order, and Notepad keeps them as long as its text box paints faster
  than keys come. Notepad (11.2605 on Windows 26H2) handles the WM_CHAR of a space with a COM call to another of its
  threads. While it waits, COM's modal loop paints the text box, Notepad's message filter takes the next key press out
  of the queue and posts it again, and COM's loop takes the key messages after it and drops them. A spy in Notepad on
  a clone of the Windows base with 3D on, on 2026-12-12, found the WM_KEYDOWN of every lost letter taken there by
  combase, and a Win32 edit box, a RichEdit and a WPF text box of Notepad's 3840 by 1934 pixels lost none. That paint
  takes 14 ms on the 2D display. On the accelerated GPU it took 74 to 77 ms (median), 42 to 56 ms at 2600 by 1600:
  its 20 or so requests to the GPU each waited for the renderer's thread, which copied the 5120 by 2724 scanout twice
  a frame (ADR-0193), 41 ms of each paint, so keys queued 79 ms behind it and, typed through the launcher at 15 keys a
  second, 11 of 70 phrases lost 29 letters. With the scanout shown in place and the Dock tile drawn small, the paint
  takes 45 ms (31 ms at 2600 by 1600), keys reach Notepad 0.4 ms after the press, and 133 of 140 phrases came whole
  in 20 runs through the launcher, 7 letters lost, at a load average of 7 to 26; the machine window's 2880 by 1800
  typed 21 of 21 whole. The drop is Notepad's and COM's. The 31 ms the paint still takes over the 2D display's is the
  3D driver's, which maps Notepad's whole window out of the GPU and back at each paint, and the render server's copy
  of it each way.
- A restore the guest makes reaches the Mac after the guest round trip. Measured on a clone of the Windows base on
  2026-12-12 with Notepad in its launcher, the Mac's load average at 8: the agent answered `restore` 9 to 21 ms after
  the request (the helper lists the desktop's windows before it acts), the list with the window restored came 30 to
  38 ms after it, the first frame with the window 34 to 162 ms after it (median 55 ms, 2 to 10 refreshes of a 60 Hz
  screen), and AppKit's animation out of the Dock showed the Mac window 584 to 602 ms after it with its last frame.
  As the list alone takes about 2 refreshes, a new frame within 2 is the fastest case, not the rule; a restore from
  the Dock shows the window's last frame at once, as AppKit restores it before the guest does.
- An app a launcher opens at a cold start opens after the sign-in: the worker sends `apps/open` with the first list
  after it, and the helper answers once it read every app of the Start menu and drew its icon, 4 to 13 s later on a
  clone of the Windows base. Notepad showed 7 to 11 s after the sign-in began in 12 cold starts of 12 on 2026-12-12.
  An open sent without that read, 0.35 s after the first list, failed with "Class not registered", as the shell had
  not registered its handlers yet.
- A launcher's window made while another app's window covers it wholly is black for 33 to 150 ms when it first comes
  forward, until the host draws it once it shows. On 2026-12-12 a host that drew the window's first frame while it was
  covered, into a drawable, a drawable presented with Core Animation's commit, or a layer's contents, still had it come
  forward black, and a picture of the covered window was black; a window that drew while it showed kept its frame
  through a later cover (osmates-internal `orchestration/evidence/apps-only-win/fix-1212`).
- Windows' taskbar, its system tray and notification area are not shown; their windows show only if they open as
  windows of their own.
- The spike's Debug code (`AppWindowSpike`, the companion and keyed views, `KeyColour`, `InputLatency`,
  `FrameDifference`, `WindowPixel`, `DisplayCut`, `AppWindowList`) and its `app-window` step are removed; the guest
  checks of point 16 replace them.

## Alternatives

- The keyed desktop of ADR-0202: one Mac window for every guest window, so no app of its own in the Dock, no order
  between guest and Mac windows, and the guest painting over everything.
- Windows kept in the worker and launchers that only own a Dock tile: the menu bar, ⌘Tab, Hide, ⌘` and Mission
  Control would all be the worker's, and a launcher's tile would yield to the worker on every click.
- A launcher that loads OSMates' framework from the app: library validation refuses an ad hoc program's Developer ID
  framework under the hardened runtime, and without it every app update would have to rewrite every launcher before
  one could start.
- Copying the signed template unchanged and changing the name and icon at run time: the Dock, Spotlight and the Apps
  view read the bundle on disk, and a changed bundle's signature no longer holds.
- Each window captured in the guest (Windows.Graphics.Capture): covered windows would show their own pixels, at a
  guest copy of each window every frame over the agent's channel.
- A UIAccess helper, `AttachThreadInput`, or a shorter foreground lock (`ForegroundLockTimeout` in the registry or
  `SPI_SETFOREGROUNDLOCKTIMEOUT`) for focus: the first lets other programs of the person reach a process that drives
  elevated windows, unless it is installed and signed as Windows requires; the second works around the foreground
  rules; the third changes a setting of the person's whole session, so any program could take the foreground.
- Copying the template with its quarantine: Gatekeeper would refuse every launcher, and nothing on the person's Mac
  can notarize one.
- Mac title bars around the guest's client area: many apps draw tabs and ribbons in their own title bars.
- Topmost guest windows at the floating level: a guest window would cover every Mac app.

## Amendments

None yet.
