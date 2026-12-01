---
status: accepted
date: 2026-10-26
---

# ADR-0081: Agents read a macOS guest's controls through AX, in a helper app a person allows once

## Context

ADR-0058 gave agents a Windows guest's controls through UI Automation and kept the surface for AT-SPI and AX. In a
macOS guest an agent still had only pixels and OCR. macOS's answer is the AX API: a process trusted for
Accessibility reads any app's elements and acts on them.

What Apple documents:

- `AXIsProcessTrustedWithOptions` says whether the process is a trusted accessibility client, and with
  `kAXTrustedCheckOptionPrompt` macOS informs the user, asynchronously.
- The trust is a privacy decision a person makes in System Settings > Privacy & Security > Accessibility (Device
  Control and Data Access from macOS 27, below). It is recorded for the responsible code: an app, or the app a helper is
  embedded in. A launchd job that is not attributed to its app should name it with `AssociatedBundleIdentifiers` (Apple
  DTS, forum threads 678819 and 694948).
- macOS recognises code across versions by its designated requirement. codesign's default requirement keeps a
  privilege across new versions and keeps other teams out; one made by hand is easy to get wrong. An Apple
  Development build and a Developer ID build have different defaults, so the second asks again. Ad hoc code's
  requirement is tied to that version (TN3127).
- Nothing grants it without a person in the guest. The Privacy Preferences Policy Control payload needs user-approved
  MDM and cannot be installed by hand. macOS 27 deprecates its Accessibility key for the declarative app settings,
  which need supervised enrollment, not local, and show a consent prompt even then. `tccutil` only resets.
  `VZMacGuestProvisioningOptions` creates an account and turns on Remote Login, nothing else. The privacy database is
  on the guest's disk, behind SIP.
- AX calls are messages answered on the app's main thread. An app that does not answer fails them with
  `kAXErrorCannotComplete` after the messaging timeout, which `AXUIElementSetMessagingTimeout` sets for the process
  through the system-wide element, or for one element until reset. `AXUIElementCopyMultipleAttributeValues` reads
  several attributes in one message. `AXUIElementPerformAction` may fail with that error although the app did it.
- Positions are top-left screen coordinates, in points. `CGWindowListCopyWindowInfo` gives the windows of the GUI
  session front to back with the owning process, layer and bounds. Their names need Screen Recording, which AX makes unnecessary.
  A display's modes say which one is native.
- A daemon should link only daemon-safe frameworks: CoreFoundation, Security and SystemConfiguration are, and
  ApplicationServices is not (TN2083).
- `LimitLoadToSessionType` runs a LaunchAgent in each login session of a type.

What OSMates had:

- The macOS agent was one executable, run by a LaunchDaemon as root and signed with Xcode's identity, or ad hoc in CI
  (ADR-0019, ADR-0040). A program it starts in the user's session with `launchctl asuser` has the daemon as its
  responsible code, a daemon that is no app.
- ADR-0058's walk, refs, queue and limits were plain Rust, but its source and its element properties were UI
  Automation's. Windows' resident helper speaks framed calls on a pipe, in a wire that is not Windows-specific.
- A new macOS machine's display is 2880 x 1800 at scale 2, and which mode the guest draws in is its choice
  (ADR-0048).

What macOS 27 does, from guest checks and the probe of 2026-10-27 on macOS 27.2:

- System Settings lists the apps allowed to control the Mac under Privacy & Security > Device Control and Data
  Access, the list that was Accessibility. The host's macOS 27.0.1 names it the same in System Settings' own strings.
  The URL `x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility` opens it. The request reads
  "Device Control and Data Access" over '"OSMates Agent" would like to control this Mac and access your data.', with
  no word "accessibility", and its Open System Settings shows the list.
- After the switch and the password, tccd published the change for `com.osmates.agent` and no sheet followed. The
  running helper had asked tccd once, at its start, and its `AXIsProcessTrusted()` still answered false 105 seconds
  later, so `vm info` said not allowed in both suite runs. A new process with the same responsible code answered
  true, and a helper launchd started after `launchctl kickstart -k` was allowed at once and read the tree.
- In System Settings on 27.2 (26B123), each sidebar row, `AXRow` with subrole `AXOutlineRow`, has no title, no
  description and no text below it. The one element listed below it is an `AXButton` titled with the pane, such as
  Appearance, with an identifier such as `com.apple.settings.appearance`. The row carries the selection, the button
  the name. The window had no title in three reads, all with General showing.

The defaults are: macOS's request shows at the first
element read while OSMates Agent is not allowed, once per helper life and never at login; and the grant shows in the
machine's details, `vm info`, `vm_info` and the error's text, with no notice in the machine's window.

## Decision

1. **Grant.** A person allows OSMates Agent once per machine installed from an IPSW. The guest records it with the
   bundle id and the designated requirement, on its own disk, so a clone, a snapshot, a reinstall and every later
   build signed the same way keep it. A template allowed once makes every clone ready. OSMates never writes the
   privacy database, never turns SIP off and never answers macOS's request itself.
2. **Asking.** The helper reads `AXIsProcessTrusted()` at every call, which on macOS 27.2 keeps the process's first
   answer. While it is false, the first read or action in the helper's life calls `AXIsProcessTrustedWithOptions` with
   the prompt, and every read and action answers `-32011`, `data {permission: "accessibility"}`. A helper that started
   untrusted learns of a grant from a new process of its code, `osmates-agent session trusted`, which it starts as a
   child, so with its responsible code, and which answers in its exit status within 2 seconds: at each read and
   action, and every 2 seconds for 10 minutes after asking. A state read answers at once with the helper's own
   answer, since the daemon waits only a second for it, and starts that process on a thread of its own at most every
   10 seconds. Once its own answer or a new process says yes, the helper ends with 0 before it touches AX, and
   launchd's `KeepAlive` starts the next within its `ThrottleInterval`, as for a changed executable. The agent sends
   what was pending to the new one. The helper never asks at login.
3. **The helper app.** The package installs `/Library/Application Support/OSMates/OSMates Agent.app`, bundle id
   `com.osmates.agent`, named OSMates Agent, with OSMates' icon compiled from `Icon/OSMates.icon` (ADR-0061), and
   `LSUIElement`. Its one executable runs as the LaunchDaemon `com.osmates.agent` (root, no argument, as before) and
   as the LaunchAgent `com.osmates.agent.session` with `session`, in every Aqua session (`KeepAlive`,
   `ThrottleInterval` 1). Both plists name the bundle in `AssociatedBundleIdentifiers`. launchd starts the helper, so
   the bundle is its own responsible code, and macOS's request and the list in Privacy & Security name OSMates Agent.
   One file means one build for both.
4. **Signing.** The build signs the bundle with the hardened runtime and codesign's default designated requirement.
   Development builds of one developer's certificate share a grant, and Developer ID builds of the team share one; a
   guest moved between the two asks once. Ad hoc builds ask after every build. `make agent-variant` signs its package
   with the identity the app's last build used, which `build-guest-agent.sh` records. The set-up's binary on the share
   is built from the same source and signed on its own as a bare executable, since a bundle's executable copied out
   of it fails codesign's strict check. Its SHA-256 is not the one `GuestAgents.json` names, and the set-up does not
   check its build.
5. **Package and updates.** The payload holds the bundle and both plists. The component plist makes the bundle not
   relocatable, not version-checked (updates also go back) and replaced whole. postinstall restarts the daemon and
   the console user's helper, which also loads the helper at the first install; it does not fail for the helper. An
   update is staged in the folder that holds the bundle, never inside it, at the path it had.
6. **Channel.** The daemon listens on `/var/run/com.osmates.agent/session`. It remakes the folder unless it is a
   directory of root's with mode 0755, since group daemon may write `/var/run`, and sets it up and binds in it
   through a descriptor opened without following a link. It takes a connection only from a user (not root) whose
   code, found by its audit token, passes `SecCodeCheckValidity` against the daemon's own designated requirement and
   is where the daemon's code is (`SecCodeCopyPath`): `setValue` carries what the agent types, passwords too. The
   connection carries the Windows resident helper's frames and calls, from a module both systems use. The helper says
   `hello` with its build and permission, which the daemon logs. A helper whose executable changed on disk exits
   before it connects again, and launchd starts the new file; a refused one waits longer each time, up to 30
   seconds. Requests go to the console user's helper: `-32008` with nobody there, `-32000` when that user's helper is
   not running within 5 seconds. The daemon waits the request's time plus 3 seconds.
7. **Helper process.** One thread reads the socket and answers `state` from `AXIsProcessTrusted()`. One AX thread
   serves ADR-0058's queue: four waiting, a deadline from arrival, a call stuck 2 seconds past it answered and the
   helper ended, for launchd to start again. The helper lives for the login session and drops its refs 10 minutes
   after the last accessibility request. It keeps its queue across connections and answers a call only on the
   connection that sent it, since a daemon that starts again numbers its calls anew. It loads AX and CoreGraphics
   with `dlopen`, so the daemon links only daemon-safe frameworks; a missing symbol answers every read, action and
   `state` with `-32000` naming it, and `session/state` then leaves the permission out.
8. **Roots.** The window list, front to back, orders everything. A `loginwindow` window at the shielding level that
   covers the display answers `-32008` locked to every scope and action, before any app is messaged. Apps come in the
   order of their front window. Another user's windows are `denied` and never messaged, also when that app has the
   focus. An app whose first AX message does not answer in 250 ms has its windows listed `unresponsive`, with frame
   and app. AX windows are matched to the list by frame, and one the list does not show is left out unless
   `offscreen`. An open menu is a root in front of its app's windows.
   - `screen`: every root, then the front app's menu bar (first while one of its menus is open), then the Dock.
   - `focused`: the focused app (`AXFocusedApplication`, or the app with the front window when that does not answer),
     its open menus, its windows from the front down to the one holding the focused element, then its menu bar.
     With no focused app it takes `screen` and says so.
   - A window with a sheet, or behind a modal window of its app, is `blocked` and walked.
9. **Walk.** One `AXUIElementCopyMultipleAttributeValues` and one `AXUIElementCopyActionNames` per element, and at
   most three settable checks chosen by role. The one read takes the title element and `AXModal` too. Children come
   in chunks of 64 within the element budget. Tables and outlines walk `AXVisibleRows` (`AXRows` with `offscreen`),
   then `AXHeader`, and columns never. Their other children are not read: finding them in `AXChildren` would read
   every row. An element outside its window, its scroll area or the display is left out with its subtree unless
   `offscreen`, and so is a closed menu with everything in it. Only the process's messaging timeout is set: the time
   left, from 1 millisecond to 2 seconds.
   - Names: `AXTitle`, else `AXDescription`, else the title element's value, else the placeholder. Static text and
     headings are named by their value. An unnamed row, tree item, list item or tab takes the name of the first text
     listed within three levels below it. When its children end without one, it takes the name of the first named button
     or link listed there, as System Settings' sidebar on 27.2 needs; a row the walk stops inside, or whose read fails
     or is cut at the depth limit within those three levels, also inside an unlisted cell, takes none. Either name has
     its bytes counted, and the row keeps no name when that would pass the size limit. Its ref keeps the row's own name,
     so an action on it is not stale, and the action's result shows the row read again, without the derived name.
   - Values: a field's text, never a secure field's, as the one read gives it, cut at 1024 characters as ADR-0058
     cuts. A check box, switch or radio gives `checked` or `mixed`. A slider gives its number and range.
   - `kAXErrorInvalidUIElement` drops the element. `kAXErrorCannotComplete` marks it `unresponsive`, unless the
     deadline cut it. `kAXErrorAPIDisabled` ends the request with `-32011`. `app` is the name of the app bundle that
     holds the process's executable.
10. **Coordinates.** A box is the AX frame times the native display mode's pixels per point, rounded outward and
    clipped, and `display` is the native mode's pixel size: the screenshot's pixels, also when the guest draws a
    scaled mode. Without a mode marked native the current mode counts. The worker does not change, so a tree read
    across a resize is read again as before.
11. **Actions.** `invoke` is AXPress, else selecting the element (`AXSelected`, else its container's
    `AXSelectedRows` or `AXSelectedChildren`), else disclosing or collapsing it, else AXPick, else AXConfirm.
    `toggle` presses a check box, switch or radio. `expand` and `collapse` set `AXDisclosing` or `AXExpanded`;
    `expand` shows a pop-up's menu, and `collapse` cancels an open menu. `setValue` focuses a field first, outside
    menus and popovers, then sets `AXValue`, and a number must be inside the range. `focus` sets `AXFocused`, or
    raises a window and makes its app frontmost. `scrollIntoView` is AXScrollToVisible. Before acting the element is
    read again (stale when gone, or another role or name), and after acting again for the effect. An action that
    cannot complete is `answered` false. The result names ADR-0058's pattern for what ran: Invoke, Toggle,
    SelectionItem, ExpandCollapse, Value, RangeValue, SetFocus or ScrollItem. No synthesized input.
12. **Roles.** OSMates' own table from AXRole and AXSubrole, by what each is in AppKit's controls:

    | AX role (subrole) | Role |
    | --- | --- |
    | AXWindow, AXSheet | `window`, `dialog` for AXDialog, AXSystemDialog, a modal window or a sheet |
    | AXButton, AXMenuButton, AXDisclosureTriangle, AXColorWell, AXDockItem | `button` |
    | AXCheckBox (AXToggle); AXCheckBox (AXSwitch) | `checkbox`; `switch` |
    | AXRadioButton | `radio`, `tab` in an AXTabGroup |
    | AXTabGroup | `tablist` |
    | AXPopUpButton, AXComboBox | `combobox` |
    | AXTextField, AXTextArea, AXDateField, AXTimeField | `textbox` |
    | AXStaticText; AXHeading | `text`; `heading` |
    | AXImage; AXLink; AXWebArea | `img`; `link`; `document` |
    | AXList; AXOutline; AXTable; AXGrid | `list`; `tree`; `table`; `grid` |
    | AXRow | `treeitem` in an outline, else `row` |
    | AXMenuBar; AXMenu; AXMenuBarItem, AXMenuItem | `menubar`; `menu`; `menuitem` |
    | AXToolbar; AXHelpTag | `toolbar`; `tooltip` |
    | AXSlider; AXIncrementor; AXScrollBar | `slider`; `spinbutton`; `scrollbar` |
    | AXProgressIndicator, AXBusyIndicator, AXLevelIndicator, AXRelevanceIndicator | `progressbar` |
    | AXValueIndicator, AXHandle; AXSplitter | `thumb`; `separator` |
    | AXGroup, AXRadioGroup, AXBrowser, AXDrawer, AXPopover | `group` |
    | AXCell, AXScrollArea, AXSplitGroup, AXLayoutArea, AXLayoutItem, any other | `generic` |

    `heading` and `switch` join the shared vocabulary; UI Automation's table never gives them. `native` is the AX
    role, with `:` and the subrole when there is one.
13. **Shared code.** The walk becomes system-neutral: each source fills an element's role, native type, states and
    the actions it takes, returns its roots with their check, and names the pattern of the call an action makes. UI
    Automation's rules move to `uia.rs` and AX's to `ax.rs`, both plain Rust and tested on the Mac with fake trees.
    The resident helper's wire moves to `helper/wire.rs`. Linux keeps `-32007` until AT-SPI is added to the same
    walk.
14. **Host.** `-32011` with exactly that data is `ServiceError.guestAccessibilityNotAllowed`, which tells the person
    where to allow OSMates Agent and that clones keep it; other data closes the connection. It names the pane the
    guest's macOS shows, `MacAccessibilityPane`, from the version the guest's agent names: System Settings > Privacy &
    Security > Device Control and Data Access from macOS 27, Accessibility before, and both while the version is not
    known. The agent's error does not carry it, so the host's read and action ask the guest's info once they meet
    it. `session/state` says whether it is allowed, read live from the helper within a second, and `vm info`,
    `vm_info` and the machine's details show it for a macOS guest, naming the same pane. The domain takes the two
    roles.
15. **Surfaces.** `screen_elements` and `element_action` describe Windows and macOS, and tell agents to leave macOS's
    request to the person. No tool, flag or setting is added.
16. **Suite.** `IntegrationTests.MacOS` has the step `elements`. It allows OSMates Agent through the screen as a
    person, in the pane of the guest's version, and knows the request by OSMates Agent with "would like to control
    this" or the title Device Control and Data Access. It reads Finder's and System Settings' trees against OCR, sets
    System Settings' search field and reads it back, invokes a sidebar row and checks a closed window's ref is stale.
    The update step installs a variant signed the same way after the grant, and its helper is allowed; the reinstalled
    package is too. The lock step answers locked, the resize step checks boxes, and a clone of the stopped machine is
    allowed without asking.
17. **Clipboard and desktop programs.** The same helper and connection take the clipboard and desktop programs, replacing
    ADR-0041's and ADR-0045's macOS paths.

## Consequences

- An agent finds a macOS control by role and name and acts on it without pixels, after one person's yes per
  installed machine. Clones of an allowed machine are ready, and so are machines made from a template.
- Until then a read fails saying what the person does, and macOS's request shows in the machine's window once per
  helper life. A person who answers Deny turns OSMates Agent on in System Settings.
- An ad hoc build, or a move between development and Developer ID builds, asks again.
- The helper is a process in every login session of every macOS machine, idle until asked. Login Items lists both
  jobs under OSMates Agent, which both plists name; what that entry's switch turns off is the probe's to
  record.
- The status items of apps other than the front one, and Notification Center, are not listed; `screen_capture` and
  `input_actions` cover them.
- Apps built on Chromium may give a shallow tree to an AX client that does not ask for their full one. This decision sets
  no app-specific switch, and the probe records Google Chrome's tree.
- An app that does not answer AX costs its probe, 250 ms, and is listed `unresponsive`. One that blocks past the
  messaging timeout ends the helper and its refs, as on Windows.
- `session/state`, the worker's heartbeat, waits up to a second for the helper of the user at the screen.
- A helper that started untrusted starts a process of about 10 ms at each read, every 2 seconds for 10 minutes after
  asking, and at most every 10 seconds while the host reads its state. A grant shows within about 15 seconds, also
  one a person makes in System Settings with no request on the screen: the state read that starts the process says
  not allowed, and a later one reads the next helper. The read or action that meets the grant goes to the next
  helper.
- A read refused for the permission costs one more request for the guest's info.
- The helper reads a process's user and executable with libproc's `proc_pidinfo` and `proc_pidpath`, which the SDK
  documents in its header only, as the agent's `session/state` already does with `proc_listallpids` and `proc_name`.
  The daemon's peer check uses only Security's documented calls.
- The package carries the compiled icon, about 1.7 MB.
- Windows' behaviour does not change: its rules moved to `uia.rs` and its wire to a shared module.
- An agent finds a System Settings pane on macOS 27.2 by its row's name. The button below the row has the same name,
  so a search by name meets the row first.

## Alternatives

- A configuration profile, MDM or declarative management: the payload needs user-approved MDM, privacy defaults
  need supervised enrollment and still ask, and running an MDM needs registrations OSMates does not make.
- Writing the privacy database, from the agent or from the host into a stopped machine's disk: a private format
  behind SIP (ADR-0002).
- OSMates answering macOS's request with the guest's keyboard and pointer: it answers for the person a consent
  macOS asks of a person.
- A hand-written designated requirement shared by development and Developer ID builds: Apple advises against it,
  and only developers' machines meet both.
- A helper the daemon starts with `launchctl asuser`: the daemon would be its responsible code.
- A Swift helper: a second walk, refs and queue beside the Rust ones.
- XPC between the daemon and the helper: blocks from Rust; a socket keeps the resident helper's wire.
- AX's own names as patterns: fourteen more names in the host for what ADR-0058's eight say.
- Scaling a tree of the frame's aspect in the worker: a tree read before a resize would be scaled, not read again.
- Window names through Screen Recording: a second permission, for what AX gives.
- Telling the lock in `session/state` from the shield window: a wrong guess there would type a password.
- Executing the helper again in its own process, as point 2 first did: a new process and a helper launchd started again
  read the grant, but an image executed again in the same process was not measured, and one that kept the old answer
  would restart at every check.
- A new process at every state read: the daemon reads the state every 2 seconds, and each check costs a process.
- Waiting for that process within the state read: it can take longer than the daemon's second, and the read would
  then lose its answer.
- Waiting for macOS to tell the helper: no documented notification follows a privacy decision.
- One text naming both panes: the person reads the name the guest's System Settings shows.
- A long value through `AXStringForRange`: the one read already carries `AXValue`, so a second call would read again
  what is in hand.
- The first named text, button or link below a row, in order: a row whose first control is a button, such as play or
  flag, would take the control's name instead of its label.
- Switches, check boxes and fields: a row of settings holds them beside its label, and their names are the control's.
- Naming a row by its button's identifier, such as `com.apple.settings.appearance`: not what a person reads, and
  System Settings' identifiers are not documented.
- Leaving the row unnamed for agents to use its button: the selection is the row's, so a reader would pair an unnamed
  selected row with the button below it by depth.
- The same rule for UI Automation: its providers name list and tree items, as Settings' navigation items show
  ([ADR-0058](0058-windows-accessibility-tree.md) point 14).

## Amendments

- Amends [ADR-0058](0058-windows-accessibility-tree.md): point 1 (macOS answers both methods, and `-32011`), point 2 (where macOS reads
  them), points 7 and 11 (AX's actions and roles, and two roles more), point 9 (the macOS helper lives for the
  login session), point 10 (the permission's error and `GuestSessionState`) and point 12 (the tools' text).
- Amends [ADR-0019](0019-macos-guest-agent.md) point 2 (the package installs an app bundle and a LaunchAgent) and its consequence that
  accessibility needs an app, and [ADR-0040](0040-guest-agent-updates-itself.md): point 3's macOS path is the bundle's executable, the staging
  file stays where it was, and point 7's postinstall restarts the console user's helper. Nothing is released,
  so the bootstrap still changes.
- Adds `-32011` to the errors of [ADR-0032](0032-agent-protocol-2.md) point 7 and `accessibility` to the `session/state` of [ADR-0034](0034-signing-in.md)
  point 3.
- Amends [ADR-0080](0080-macos-creation-installs-guest-agent.md) point 5: the set-up's binary on the share is built from the same source and signed on
  its own as a bare executable, not a copy of the package's.
- Points 2, 14 and 16 were amended on 2026-10-27, after guest checks on macOS 27.2: macOS 27 lists OSMates
  Agent under Device Control and Data Access, which the host's text names for that version, and a process
  keeps its first answer to `AXIsProcessTrusted()`, so the helper learns of a grant from a new process of its code and
  ends for launchd to start the next. That amendment also amends [ADR-0054](0054-keyboard-shortcuts-and-layouts.md) point 8: the worker's alert
  names the host's list the same way, Device Control and Data Access, since every host runs macOS 27 or later.
- A comparison measured `objc2-core-foundation` 0.3.2 for `cf.rs` on 2026-11-02 and kept `cf.rs`: the crate's
  package has no license file, so the build stops ([ADR-0087](0087-open-source-notices-and-sbom.md) point 4), and upstream does not plan one
  (madsmtm/objc2#836). Without default features it links only CoreFoundation and adds `bitflags`, and it
  would replace about 280 lines; the read bounded by `MAX_UNITS` would stay. Nothing was ported, so there is
  no size or `otool -L`. A release that carries its license files reopens the trial, with servo's
  `core-foundation`, which carries them and was not measured.
- [ADR-0081](0081-macos-accessibility-tree.md): Point 9 was amended after checks on macOS 27.2 (26B123): System Settings' sidebar rows have no
  name of their own and carry their pane's name in a button, so an unnamed row whose children end without a
  text takes the name of its first named button or link.
- Points 7 and 17 are amended on 2026-11-10: the helper also serves `watch`, `read` and `set` of the clipboard on a
  pasteboard thread that loads AppKit, ImageIO and CoreGraphics with `dlopen` before hello
  ([ADR-0045](0045-clipboard.md) point 12), and `start`, `wait` and `reap` of desktop programs
  ([ADR-0041](0041-programs-on-the-users-desktop.md) point 2). A call that carries descriptors, as `start` does, is
  not sent again to the next helper after a restart; it fails. A set on a locked screen answers `-32008` by point 8's
  rule. The LaunchAgent's `ProcessType` is `Interactive`, the limits of an app, since it answers the person's paste
  and starts programs on the desktop, which launchd's default limits for a job would throttle.
- Point 13 is amended by [ADR-0146](0146-linux-accessibility-through-user-session-helper.md): Linux reads AT-SPI through the same walk; the walk, refs, the methods'
  params and AT-SPI's rules and source are the agent library's `tree`, and AT-SPI's source names a GTK 3
  row cell by its own rule rather than point 9's.
- Point 7 is amended on 2026-11-10 by [ADR-0043](0043-shared-folders.md)'s amendment for macOS drag and drop: the helper
  is an NSApplication of the accessory policy whose run loop holds the main thread, and its connection to the daemon
  runs on a thread beside it. It also serves `drop`, `drag` and `ready`, each off the connection's thread, with
  windows of its own on the main thread. Without AppKit it serves the rest and answers those with why.
- Points 3, 4 and 7 are amended on 2026-11-11 by [ADR-0174](0174-remote-view-and-control.md)'s amendment for macOS
  views: the bundle holds a second executable, `osmates-capture`, signed before the bundle with its identity and the
  hardened runtime, and the bundle's signature seals it, so the agent's build changes with it. The helper also
  serves `capture`, a call that carries the capture connection's descriptor and starts that program on it, and asks
  for Screen & System Audio Recording once in its life when the program finds it not allowed, never at login.

Tests: `IntegrationTests.Windows`, `perform_names_the_pattern_that_ran`, `a_derived_name_is_dropped_at_the_size_limit`, `refs_are_dropped_ten_minutes_after_the_last_request`, `ax_roles_follow_the_table`, `windows_take_the_order_of_the_window_list`, `focused_takes_the_focused_window_the_apps_windows_in_front_and_its_menu_bar`, `an_app_that_does_not_answer_is_unresponsive_with_its_windows`, `the_lock_screen_answers_locked`, `rows_outside_their_scroll_area_are_left_out_unless_asked`, `a_closed_menu_is_offscreen`, `boxes_use_the_native_modes_pixels_per_point`, `only_the_global_timeout_is_set`, `invoke_presses_else_selects_else_discloses_else_picks`, `actions_report_adr_0058s_patterns`, `windows_of_another_user_are_denied_and_never_messaged`, `the_daemon_takes_a_helper_of_its_own_code_and_a_user`, `the_daemon_reads_its_peers_code_through_the_socket`, `a_socket_folder_of_another_owner_mode_or_a_link_is_made_again`, `a_helper_whose_executable_changed_ends_before_it_connects`, `ax_that_does_not_load_answers_what_is_missing`, `a_grant_seen_at_any_check_restarts_the_helper_before_ax`, `a_grant_only_a_new_process_sees_restarts_the_helper`, `calls_pending_at_a_restart_go_to_the_next_helper`, `answers_go_back_only_on_the_connection_that_asked`, `a_stuck_ax_call_answers_then_ends_the_helper`, `refs_are_dropped_a_keep_after_the_last_request`, `reads_the_values_it_makes`, `a_long_text_stops_one_character_past_what_the_walk_keeps`, `a_file_url_reads_as_its_path`, `finds_the_current_account_by_name_and_uid`, `macos_stages_beside_the_bundle`, `session_state_reports_the_helpers_permission`, `errors_carry_their_data`, `linux_cannot_read_the_tree`, `main_takes_setup_and_session_on_macos_only`, `every_symbol_loads`, `AccessibilityTests`, `rolesIncludeHeadingAndSwitch`, `MacAccessibilityPaneTests`, `GuestAgentClientAccessibilityTests`, `aMissingPermissionIsItsOwnError`, `otherPermissionDataClosesTheConnection`, `macOSRolesPass`, `readsTheGuestsAccessibilityPermission`, `ElementToolsTests.aMacGuestAsksForThePermission`, `VirtualMachineToolboxTests.describesTheAccessibilityPermission`, `ToolSchemaTests.theElementToolsNameWindowsAndMacOS`, `IntegrationTests.MacOS`, `elementsOnMacOS`, `updatesKeepingTheGrant`, `cloneIsAllowed`, `an_unnamed_row_without_text_takes_its_first_named_buttons_name`, `a_text_below_a_row_names_it_before_a_button`, `a_button_names_no_row_past_the_naming_depth_or_without_a_name`, `a_row_the_walk_does_not_finish_takes_no_buttons_name`, `rows_take_a_buttons_name_only_from_a_source_that_names_rows`, `ax/tests.rs`, `helper/macos/tests.rs`, `walk_tests.rs`, `elements`, `agent`, `clipboard`.
