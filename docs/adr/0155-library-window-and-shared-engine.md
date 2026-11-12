---
status: accepted
date: 2026-11-06
---

# ADR-0155: The library is the one window for machines and agents, and every surface takes its actions and words from one engine

## Context

One machine was spread over six places: the library's detail, Machine Settings, a Snapshots window, the machine's
window, the Agents window and Network Activity, and who may use it lived in two of them. Every surface listed its own
actions and worded its own states, and they disagreed: Pause and Suspend were missing from the library's menus, Force
Stop was offered for different states, a suspended machine was Start in one place and Resume in another, failed was
Failed in one window and Stopped in another. Detail views were long read-only forms. Capsule badges, tinted borders,
red text, fixed sheet sizes and a hand-drawn Dock tile stood where the system has a control. A failed read looked like
empty data, and selections were kept by name or by position.

Apple's apps that keep a library of items with collections (Music, Photos, Mail) put items and destinations in one
sidebar under section headers. The Human Interface Guidelines ask for a sheet only for a scoped task, a window for a
panel that stays bound to one item, `ContentUnavailableView` for empty and failed states, and the standard shortcuts
first.

The design of 2026-11-06 defines the library, detail and windows; keeps the Dock tile, Quick Look of a snapshot's screen and the clipboard's last-copy lines, rebuilt from system parts; includes Remote in the first beta; cuts ten features from the app while keeping other ways to use them; and keeps the toolbar in full screen while the machine holds the keyboard.

## Decision

1. **Windows.** The library, a unique SwiftUI `Window` and the primary scene, holds machines, the agents'
   Permissions, Activity and Recordings, paired Macs, and each machine's snapshots. The Agents window and the
   Snapshots window go. A new Agent Question window, unique, replaces the approval sheet on the library, so a waiting
   question locks nothing. Machine Settings stays a window per machine, titled "ubuntu Settings". The machine's
   window, AppKit in its worker, keeps its lifecycle and gets native chrome. Network Activity stays in the worker.
   Settings has General, Agents, Command Line, Remote, Updates and Privacy. Acknowledgments, the menu bar extra and
   About stay. The library's sheets are the creator, the welcome, Finish Updating, Collect Diagnostics, Take Snapshot,
   Rename Snapshot and Permissions' grant editor, which Machine Settings > Agents shows too; the SSH setup sheet folds
   into Settings > Command Line and Connect to Mac into Settings > Remote > Connect to a Mac….
2. **The library window.** `Window("Library", id: "library")`, `.defaultSize(width: 1040, height: 700)`, and ⌘0 on the
   scene, which the Window menu lists as Library and which brings it back while the menu bar extra keeps the app open.
   A two-column `NavigationSplitView`: no third column, since the data has no third level.
   - **Sidebar**: `List(selection:)` in the sidebar style, one `SidebarItem` per row: `.machine(id)`, `.permissions`,
     `.activity`, `.recordings` and `.remoteMac(id)`; Apps moved from a fifth row to Settings > Agents. Sections Machines
     (library machines and creations), Temporary (throwaway clones, deleted when they stop), Not in Library (machines
     run from a spec file, which a stopped window starts again), Agents, and Remote Macs; Temporary, Not in Library and
     Remote Macs only while they have a row. The sections replace the Temporary and Not in Library capsules, so
     VoiceOver reads them as headers. Its column is at least 180 points, ideally 220.
   - **Rows**: a `Label`, the name and the phase word in secondary text, beside the system's symbol; no thumbnail and
     no capsule. VoiceOver reads the name, then the phase and its overlays ("Running, Claude Code is using it").
     Permissions has `.badge` of the questions waiting, this Mac's and its paired Macs', which VoiceOver reads as
     "2 waiting". A paired Mac's row says how many machines it has or that it can't be reached.
   - **Detail**, first match: the update that waits (its pending view), the background service not answering ("OSMates
     Isn't Running" with the explanation and Register, Try Again or Open Login Items; also after a load, so stale
     machines never show), loading ("Loading Machines"), the selection, an empty library ("No Machines", "Create a
     machine, or drop an ISO or IPSW file here." and New Machine…), a search that hides every machine
     (`ContentUnavailableView.search`), and "No Machine Selected". A machine has two views, Overview and Snapshots; a
     machine from a spec file has only Overview. A paired Mac shows its machines read only.
   - **Inspector**: `.inspector` on the destination's view, toggled by `InspectorCommands` (⌃⌘I) and the toolbar's
     Inspector button, one visibility for the window, for Overview, Permissions and Activity. The Snapshots view has
     an Inspector button of its own in its toolbar over the same visibility, and Recordings has none. Nothing the
     person needs to stay in control lives only there.
   - **Search**: one `.searchable` in the toolbar on the split view, its text and prompt following the selection:
     "Search Machines" filters the sidebar (a machine and a paired Mac), Permissions, Activity and Recordings filter
     their content: Permissions by an agent's name or developer, the machine a row or a question names and the paired
     Mac a question comes from, each with `ContentUnavailableView.search` when nothing is left. Edit > Find (⌘F)
     focuses it, since `.searchable` adds no Find item. A search that hides the
     selected machine drops the selection, and a machine the app selects, as a link or a failure does, clears a
     search that hides it, so the detail and the menus never act on a machine the sidebar does not show. Leaving a
     scope clears its text, so a query that matches no machine never keeps the sidebar empty while the field
     edits another destination's; a paired Mac is in the machines' scope. The search
     matches the name, the system word ("Unknown system" for a machine osmatesd does not describe), the phase word and
     the agent's name.
   - **Toolbar**: New Machine (+); for a machine, the view picker (segmented, principal, the first to go to overflow)
     and the engine's `libraryToolbar` placement: Start or Resume, Shut Down, or Force Stop… for a machine the host
     holds; Show Window, or Open in Terminal for a headless machine; Take Control or Resume Agent while an agent holds
     it; Machine Settings. The lifecycle action and the agent's keep the highest visibility priority.
   - **Title**: the selection's name, a machine's phase as its subtitle.
   - **State**: the selection, the machine's view and the inspector's visibility live in the user's defaults, as
     `@AppStorage`: `@SceneStorage` did not restore them after a quit. The app reads them once at launch, before
     anything asks, so a request made while the library is closed is not undone when it opens.
   - **Drag and drop**: the window takes one file URL, an ISO, IPSW, disk image or another app's machine, with the
     system's drop feedback and no tinted border, and opens the creator of its kind as before
     ([ADR-0122](0122-file-opening-selects-machine-creator.md)).
   - **Beta**: no footer in the sidebar; the version is in About and Known Issues in Help.
3. **Navigation as an API.** `LibraryNavigation`, one per app in `OSMatesPresentation` beside the library's model,
   which keeps the selection: `selection`, `machineView`, `isInspectorShown`, `show(_:machine:)` for an Agents
   destination with a machine filter (nil for all), `show(machine:in:)` for a machine in a view, `showRecording(_:step:)`
   to push a recording on Recordings, `take(_:)`, by which a destination applies what was asked once it shows, and
   `restore(from:)` for point 2's state. `detail(updatePending:serviceRegistered:remoteMacs:)` is point 2's
   precedence. The library, Machine Settings, Settings and the menu bar extra have it in their environment; a window
   other than the library calls it and then opens the library window. Destinations add their behavior without changing this API.
4. **Where things live.** Machines and their state: the sidebar. Start, pause, suspend, shut down, restart, force stop:
   the toolbar (one), the Machine menu (all), the context menu, the machine's window and the menu bar extra, from one
   engine. Facts that rarely change: the Info inspector. Live status, the agent's session, how to connect, usage and
   discs: Overview. Snapshots and their actions: the machine's Snapshots view. The automatic snapshot policy and the
   configuration: Machine Settings. Who may use machines and the questions waiting: Permissions. Answering an
   agent: the Agent Question window. A machine's agent policy: Machine Settings > Agents, with Show Permissions for
   This Machine. What agents did: Activity. Replays: Recordings. Connecting agent apps: Settings > Agents. Live use:
   the machine's window. App-wide behaviour: Settings. Quick control while the library is closed: the menu bar extra.
5. **Moving between windows.** Return or a double-click on a machine runs its primary action (Show Window, Open in
   Terminal for a headless machine, Start), and nothing while osmatesd does not answer. `osmates://machine/<id>` selects the machine in the library, the machine
   window's Show in Library; `/snapshots` selects it in its Snapshots view; `/activity` and `/recordings` select those
   destinations filtered to it; `/settings` opens Machine Settings as before. Machine Settings… is ⌥⌘, in the library
   and the machine's window. Notifications reveal their machine or open the Agent Question window or the update's
   sheet. A Show Window the person asks for, in the library or the menu bar extra, that osmatesd refuses is the
   library's alert ("The window of <name> could not be shown"), with the machine selected and a search that hid it
   cleared; only a start's own show still yields activation and lets the window wait for a click
   ([ADR-0074](0074-input-lifetime-and-background-windows.md) point 8).
6. **One engine.** `MachineCondition` (one machine as the library's entry, the window's report or a paired Mac's row
   gives it), `MachineStatus`, `MachineActions` with each action's refusal, `ActionPlacement` (the order each surface
   shows and whether it hides or disables an action that is off: menus and toolbars disable, context menus and the
   menu bar extra hide), `MachineOrder`, `SearchQuery`, `Formats` and `MachineFilter`, pure types in
   `OSMatesPresentation`. It settles the drift once: Pause, Suspend, Take Control, Resume Agent and End Agent Session
   in every menu; Restart only for persistent library machines; Force Stop for running, paused or stopping machines,
   always asked; no Shut Down for a machine the host holds where shutting down cuts power; one Take Snapshot rule
   (library machines running, paused by the person, stopped or suspended, never temporary or host-paused or with a
   snapshot pending); Resume for suspended and paused, Start for stopped and failed; Start with Basic Display as the
   Option alternate of Start for Windows on the engine; clipboard choices while running or paused; Show Agent
   Activity and Show Recordings for any machine that is not a creation; remote questions counted with local ones;
   Open in Terminal in menus for any machine ssh reaches and in the toolbar in Show Window's place for a headless one.
7. **One wording.** `OSMatesInterface`, linked by the app and the worker, with its own String Catalog, holds the status
   words and symbols (creating with its step and percentage, Creation Stopped, Waiting to Start, Starting, Running,
   Paused, Shutting Down, Stopped, Failed, Suspended, and the agent and microphone overlays), action titles and help,
   shared confirmations, recovery titles, sound, clipboard and outcome words, the tools profiles in one order, the
   About version, and the views both processes show ([ADR-0047](0047-library-window-and-machine-creator.md) point 2).
   Symbols render in the system's colors; no state is told by color alone. Every view of the app and the worker moves there, so `make screenshots` draws it over fixtures.
8. **Overview and the Info inspector.** Overview is a `Form` whose sections show only with content: the last screen
   (not for a headless machine), Status with the explanation and its recovery buttons, Agent, Connect (addresses, the
   SSH command with Copy, Open in Terminal and VS Code, ssh by name's Turn On…), Usage while it runs, Storage in every
   state with compaction, and Discs. The inspector has the facts that rarely change, each `LabeledContent` selectable,
   and Machine Settings…; while the machine runs its Language & Region rows are what the guest says. A failed refresh
   says "Some details may be out of date" with Try Again. The views take values, `MachineOverviewFacts`
   (`LibraryModel.overviewFacts(of:)`) and `OverviewHandlers`, so they draw off screen. ssh by name's Turn On… opens
   Settings > Command Line at its switch, and Open in VS Code shows when VS Code is installed and stays disabled while
   ssh by name is off, its help saying to turn that on first, since VS Code reaches the machine by name; the library's
   sheet that added the Include is gone. Compacting keeps its progress until its result is read. A temporary machine
   the library keeps after its run says why, and starts and takes discs as a stopped library machine does; its
   workspace's changes come out when it next shuts down, which deletes it. Start at Login is in Machine Settings > Power
   only.
9. **A creation** shows a `Form`: system, a determinate `ProgressView` with the step, the live screen while it
   installs, its settings and its actions; a drop on the source row takes only the needed kind.
10. **Snapshots view.** `ListingTable` (a SwiftUI `Table` stalled on a reversing sort): Name, Created,
    Contents (with "Disk, as after a power cut" for a crash-consistent snapshot), Origin, Size and a Keep checkbox,
    single selection, a pending row first; the inspector with the screen and the caveat; Quick Look on Space through
    `.quickLookPreview`, its temporary files removed; Rename… as a sheet; Delete… on the Delete key, while ⌘⌫ deletes
    nothing in the table; "No Snapshots" with Take Snapshot…; Automatic Snapshots… to Machine Settings. `ListingTable` lives in `OSMatesInterface/Tables`, its columns resize with the window and fit once to the first
    width it gets; every column sorts, ties newest first. Return and a double-click open Rename…, which refuses a name
    in use or past 100 characters; Space is Quick Look and ⌘C copies the name; a context menu acts on the row clicked,
    selected or not. A Keep that osmatesd refuses puts the checkbox back. Quick Look's copy goes into a folder of the
    app's temporary directory that the close of the preview, the view going away and the next launch empty. The
    view's toolbar has Take Snapshot…, Revert… and an Inspector button of its own. The agent-session banner is gone:
    Undo Agent Session… is in the Machine menu and Overview > Agent.
11. **Agents.** Permissions: questions waiting, then a section per agent with its grants and creator rows, Allow an
    Agent…, Edit…, Revoke, the Machine picker and search; the inspector with the agent's identity and its Access Limit
    read only; live refresh and a failed load shown over stale rows; "No Agent Has Asked Yet". One grant editor sheet.
    The Agent Question window opens itself while OSMates is active, else the Dock bounces once and a notification
    posts; closing it leaves the question waiting, Escape is Don't Allow, Return allows nothing. Activity keeps the
    table with Range, Machine (every machine the trail knows), From, Problems Only, search and All Sessions while a
    session filter is on. Recordings: a table, a pushed recording on a `NavigationStack`, Screen, Video and Output.
    The views in `OSMatesInterface/Agents`:
    - Permissions lists "Waiting for You" first, this Mac's questions then its paired Macs' ("On “Mac mini”"), each
      with Answer…, which opens the Agent Question window at it. A grant row says what the agent may do and until when,
      "Partly until …" when its scopes end apart, and "Limited by Operator" while the agent's Access Limit is below
      Full. A creator row's Show Permissions of “ubuntu”, or Show New Machines Permissions, selects the row its access
      comes from and clears a filter that hides it. Allow on Another Machine… and Revoke Everything for … are in every
      row's context menu and in the toolbar's Agent menu, beside the Machine picker, which takes the machine Machine
      Settings > Agents asks for. It reads again every 5 seconds while it shows and whenever a question comes or goes;
      a read that fails after the first keeps the rows under "Permissions May Be Out of Date" with Try Again.
    - The grant editor is `.fitted` (ideal 520 x 620, at least 460 x 420). Save sends only what changed, reads the
      grants again before it replaces any, and on a change made meanwhile puts the person's edit on what is there now
      and asks to save again. While scopes end apart each shows its own end, and a duration chosen counts for what is
      ticked now. Choose Program… is cut; `osmates agents allow <path>` allows a program not yet seen. Revoking copies
      takes the grant's folders with them (`AgentAccess`), so copies allowed again reach only their own.
    - The Agent Question window is a unique `Window`, 520 x 760 by default, `.contentMinSize`, centred, never
      restored. A link, Answer…, the menu bar extra and a notification's click open it at their question, which comes
      first, then this Mac's other questions, then its paired Macs'. Its title is the question. A Don't Allow from a
      notification that osmatesd or the paired Mac did not take opens the window at that question with why.
    - Activity keeps `ListingTable`. Action reads as words from `AuditActionWords` rather than tool names, From as the
      client's signature names it, and Time as the time alone for today and with its day otherwise. The Machine
      picker reads `auditMachines()` in the background once Activity shows and again after a machine is made,
      whatever the range and pages. Asking for a machine's activity keeps the range and clears the session, From and
      the search. A spinner in the toolbar, empty-state views and a one-line note under the table replace the footer.
      Show in Recording opens the call's step.
    - Recordings keeps a Machine picker of its own over Machine, Agent, Started, Length, Steps and Size; one Export…
      serves the list and the open recording.
12. **Context menus and menus.** A machine's context menu is the engine's `libraryContextMenu`, actions that are off
    left out; empty space has New Machine… and Open…. The app's menus: File New Machine… ⌘N, Open… ⌘O (an ISO, an
    IPSW, a disk image or another app's machine, into the creator; Import Machine… folds into it), Close ⌘W; Edit Find
    ⌘F; View Overview ⌘1, Snapshots ⌘2, Show Sidebar ⌃⌘S, Show Inspector ⌃⌘I, Enter Full Screen; Machine from the
    engine's `machineMenu`, disabled not hidden, Start or Resume ⌘R with Start with Basic Display ⌥⌘R as its Option
    alternate, Shut Down ⇧⌘R, Machine Settings… ⌥⌘, and Delete Machine… ⌘⌫; Window with Library ⌘0; Help. While
    osmatesd does not answer, no machine's action is enabled.
13. **⌘⌫ follows the focus.** Delete Machine… takes ⌘⌫ only while the sidebar or Overview has focus, through a focused
    value and `.disabled`, which keeps the shortcut in the menu. While the Snapshots table has focus, Delete
    deletes the selected snapshot and ⌘⌫ does nothing, so one key never means two things; a text field keeps ⌘⌫ for
    itself.
14. **Remote Macs** show in the sidebar while one is paired; a paired Mac's machines are a read-only `Table` (Name,
    State in the shared words, Agent), and one that does not answer says "Can't Reach Mac mini" with the reason above
    what it last sent.
15. **The other surfaces**, as built:
    - **Creator**: a sheet in two steps, Choose a System (Linux, macOS, Windows and From Another App) then a
      `Form`, `.fitted` with an ideal 580 x 640 and at least 520 x 460 (measurement: `.form` is a fixed 470 x 400), Cancel,
      Previous and Continue or Create in a row at the bottom. One `ResourceField` serves creator, import and Machine
      Settings, and problems show as labels under their fields. Public Keys is a section of its own, where a key added
      twice is one row; Password and Verify; another import source clears both passwords. While Create waits for the
      background service, the fields, Previous, Cancel and closing wait too, and Create needs a storage estimate of the
      form as it is. Save Preparation Disc… replaces a chosen file only once the disc is whole.
    - **Machine Settings**: a window per machine titled "ubuntu Settings", a `TabView` of nine panes,
      each a `Form`. Every pane's change goes through one queue, one at a time in the person's order; an answer shows
      only when no later change waits, and the window reads the machine again once the queue is empty. While osmatesd
      does not answer, the panes keep its last values, disabled, under "OSMates Isn't Running". Hardware offers Shut
      Down beside "Shut down “ubuntu” to change its hardware."; Storage's Grow Disk… asks in an alert and waits behind
      earlier changes; Display lists the presets, This Mac's Screen and the machine's own size, and says when a running
      guest has not shown the size asked. Network's Connection is Shared with the Mac, Shared Network or Host-Only
      Network, a named one with New Network…, whose sheet takes a trimmed name the other kind does not use; Network
      Access has Add Destination (a sheet whose Add needs a rule OSMates can read), Remove and the Delete key, and its
      restart question runs only once osmatesd took the policy. Sharing's Read Only per folder sends only that flag;
      Snapshots' controls send only their own field. Agents has no agent list: Record Agent Sessions, Recordings with
      Show Recordings (on unless the read failed, where it says so), Programs in This Machine May Ask for Snapshots,
      Reverts and Restarts, and Permissions with Allow an Agent… and Show Permissions for This Machine.
    - **Machine window**: while the machine holds the keyboard the subtitle says how to release it,
      over any status: "Press ⌃⌥ to release the keyboard" (with the pointer, "Keep the mouse still and press ⌃⌥ to
      release the pointer and keyboard"), and with VoiceOver on I/O > Release Keyboard, since VoiceOver keeps the chord.
      Otherwise it says the shared status word when the machine does not simply run, else the agent, else "Click to
      type" for a window the person has not come to; a copy joins as a second clause. VoiceOver
      hears how to release at the first capture and after the person's release. The capture notice and the paused
      overlay are gone, and only the agent's pointer is a child window. Paused, stopped, failed and suspended are one
      state page in the display's place, window content, so Full Keyboard Access and VoiceOver reach it and
      Virtualization.framework's screenshots and thumbnails of a paused machine show it: a paused page says why, with
      Resume where the person can lift the pause; "“ubuntu” Is Stopped", Failed with why, or "“ubuntu” Is Suspended",
      with Start or Resume as the default button and Cancel Start while a macOS start waits. The agent's accessory, an
      `NSStackView` of standard controls, wraps its sentence; buttons that no longer fit stay in the Machine menu. The
      agent's pointer uses the accent color with its name on a material, and honours Reduce Motion. The toolbar has
      Start, Pause or Resume, Shut Down, Take Snapshot, Keys, Clipboard for Windows and Sound, and the palette Force
      Stop, Restart and Capture Keyboard. Machine has the lifecycle (⌘R Start or Resume, never Pause; ⌥⌘R Start with
      Basic Display as its Option alternate; ⇧⌘R Shut Down), Take Snapshot… and Show Snapshots, Machine Settings… ⌥⌘,,
      Show in Library, Show Agent Activity and Show Recordings, and the agent's actions; I/O has Capture or Release
      Keyboard, Capture Pointer (⌃⌘P), Send Keys, Keyboard Shortcuts, Clipboard, Sound, Disc and Network Access; Help
      has OSMates Help. The Dock menu is the engine's: Start, Pause or Resume, Suspend, Shut Down and Take Snapshot….
      Take Snapshot… opens `TakeSnapshotForm` in a sheet that follows the machine's state and saves only the disks of a
      stopped machine. One builder makes the Clipboard menu and one the Sound menu for I/O and the toolbar alike.
    - **Network Activity**: "ubuntu Network Activity", a SwiftUI `Table` (Time, Destination, Port, Result,
      Reason) whose columns are kept and whose frame is kept per machine, Show All or Refused, a Result of Allowed,
      Refused or Unknown, a selection that goes with its row, and Allow… (Return, or the context menu) opening a sheet
      that says the rule, with Allow not the default button.
    - **Settings**: General, Agents, Command Line, Remote, Updates and Privacy, sized to the pane, at
      least 480 points wide. General has Background Service's Status, Version, Details (Process ID, Running Networks)
      and Unregister…, which asks; Command Line has osmates in Terminal, Add ~/.local/bin to the PATH and ssh by Name,
      exact lines as form rows with Copy, since a group box clipped its last line; Updates has Beta Updates on a beta,
      "Connected as <name>" with Disconnect…, which asks, and no Include beta versions; Privacy has Show Reports…
      beside Last sent, a split view with Find over a read-only text that says Can't Read Reports with Try Again.
      Agents lists apps under On This Mac, Settings Can't Be Read and Not Found, an app's files apart when they
      disagree; the Connect sheet shows each file's Adds and Removes in monospaced text, Connect its default button,
      Save and Disconnect never. Remote has This Mac, This Network, Paired Macs (Pair a Mac…, Connect to a Mac…) and
      Tokens; its sheets ignore an answer that comes after they closed, though a code the host already took stays
      paired until Unpair (ADR-0151), and a token made after its sheet closed is revoked.
    - **Menu bar extra**: the questions line ("Claude Code asks for permission…" or "2 questions are
      waiting…", this Mac's and paired Macs') opens the Agent Question window; Finish Updating OSMates…; the service
      line; Running, a submenu per machine with its phase, a line per overlay and the engine's actions, End Agent
      Session among them; Start; Show Library ⌘0. Identifiers name machines by ID.
    - **Welcome, Finish Updating and Collect Diagnostics**: `Form`s in `.fitted` sheets with an ideal and a
      minimum size each. The welcome's sections are First Machine (with Choose Another System…), Agents (Connect an
      Agent… opens Settings > Agents), Updates (with Beta Updates on a beta) and Privacy, and Background Service only
      while something needs the person. Finish Updating is a `Table` of Name, State and What Happens; the library's
      pending view is a `ContentUnavailableView` with the same rows read only and its one action, and a link with
      nothing to finish opens nothing. Collect Diagnostics keeps its machine by ID, drops a plan another choice
      replaced, reads it again when Logs from changes, shows each step while it collects and lists what was left out
      once saved.
    - **Notifications and Acknowledgments**: titles in sentence case; a post that fails is logged and tried
      once more, and a question's that waits is cancelled when the question goes; an update problem has a category of
      its own without Finish Update…, its click opening the library; notices act on their machine by ID.
      Acknowledgments searches word by word with ⌘F and shows a component's facts in a `Form` above its notice.
      About shares one version formatter.
16. **Conventions.** Secondary text with `.secondary`; errors and warnings as a `Label` with a symbol in the normal
    text color or `ExplanationView`, never red text alone; two or three facts as title, subtitle and value, or
    `LabeledContent`, never joined with a middle dot or a dash; state as a word with a symbol, no capsules or colored
    dots; system sizes (`.presentationSizing`, `.defaultSize`) and widths only where a probe measured a need; exact text
    selectable and monospaced in a row or a `GroupBox`; `ContentUnavailableView` for empty, failed and unavailable
    states with their action; images that are content at fit size; system fonts through text styles; Liquid Glass
    only where the system puts it; the system's drop feedback; the accent color for the one custom overlay. Title Case
    for titles, menu items, buttons and headers; sentence case for descriptions, footers, help tags, questions and
    notifications; an ellipsis only when the command asks for more; names in curly quotes; one word per idea; no em
    dash or middle dot in any string; every string in a String Catalog, osmatesd's own words shown as it gives them.
    `.keyboardShortcut(.defaultAction)` only on safe affirmative buttons, never Allow, Delete, Force Stop, Revoke,
    Disconnect or Undo Agent Session; Escape cancels every sheet. `scripts/check/check-interface.sh` in `make lint` enforces
    the visual rules, with only the agent's pointer excepted.
17. **Cut from the app for the first beta**, each still in osmatesd. A
    cut leaves the app only; what keeps each is the command line, and MCP only where an agent had it before:
    - Export Disk…: `osmates vm export`. No MCP tool exports a disk.
    - A Linux image from a URL with its checksum: `osmates vm create --image <URL> --checksum`, and `vm_create`'s
      `image` and `checksum`.
    - Custom cloud-init user-data: `osmates vm create --user-data`, and `vm_create`'s `user_data`.
    - The processor name: `osmates vm set --processor-name`. Agents change no machine's settings
      ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 11); `vm_info` reads it.
    - A custom display size: `osmates vm resize <machine> <width>x<height>`, also for a stopped machine, and
      `vm_resize`; `vm_create` takes a display size too.
    - Verify Trail…: `osmates audit verify`. No MCP tool reads the trail.
    - Choose Program… in the grant editor: `osmates agents allow <path>`. Grants are the person's: no MCP tool.
    - Editing an agent's Access Limit: `osmates agents profile`; the app shows it read only. No MCP tool.
    - The recording's Tree and Details tabs: the app's Export… and `osmates recordings export` write the trees and
      the requests, and `osmates recordings show --json` prints each step's request. Agents read no recording.
    - The power draw in Overview: `osmates vm info --json` and `vm_info`, as `activity.watts`.
    Other Machine… is not cut: Activity's Machine picker lists every machine the trail knows.
18. **Interface checks.** Changes to visible views use `OSMatesInterface` and `make screenshots` to draw before and
    after images off screen in light and dark at 2x, over fixtures only. The title bar, toolbar, menus, sheet
    presentation, Liquid Glass behind other windows and a selected row's emphasis require on-screen capture.
    Accessibility and keyboard checks cover every window, the UI tests, String Catalogs and `scripts/check/check-interface*`.
19. **Kept features.** The per-machine Dock tile stays, as the app icon with the machine's initials as SF Symbol
    letter tiles in a system color picked by the machine's ID, set through `NSApp.applicationIconImage`, redrawn when the
    appearance changes; since 2026-11-08 it is the running machine's screen with the app's icon over its corner, and otherwise the app's icon ([ADR-0009](0009-per-vm-dock-identity.md)). Quick Look of a snapshot's screen stays. The Clipboard menu's last-copy lines stay, in
    localized phrases. In full screen while the machine holds the keyboard and pointer, the toolbar with the title and
    the release subtitle stays shown, with a View menu item to turn it off. View > Always Show
    Toolbar in Full Screen, the worker's defaults key `AlwaysShowsToolbarInFullScreen`, on by default; turned off, the
    toolbar goes for the session as before, and `autoHideToolbar` is never used. The guest keeps its size when capture
    starts or ends.

## Consequences

- One window manages machines and agents; a question no longer locks it.
- A person finds every action of a machine in the same order with the same words in each place, and the parity matrix keeps them so.
- [ADR-0009](0009-per-vm-dock-identity.md): the Dock tile is drawn from system symbols and colors instead of a
  hand-drawn capsule and a calibrated hue, and from 2026-11-08 it is the machine's screen.
- [ADR-0047](0047-library-window-and-machine-creator.md) point 3: Snapshots are a view of the machine, Agents a
  sidebar section, the inspector a destination's, and Machine Settings stays a window; point 4: the sidebar has
  sections and destinations, the search sits in the toolbar and follows the destination, ⌘⌫ follows the focus, and a
  row has no thumbnail.
- [ADR-0048](0048-the-machine-window.md): the window's chrome, menus and paused and stopped states are rebuilt from
  standard controls, and the toolbar stays in full screen while the machine is captured.
- [ADR-0079](0079-snapshots-and-machine-settings.md): no Snapshots window; `/snapshots` selects the library's view,
  and Machine Settings is titled after its machine.
- [ADR-0106](0106-first-launch-setup-and-machine-creation.md): the welcome is a
  sized-by-content `Form`, and the library's unavailable state says "OSMates Isn't Running" with the same explanation.
- [ADR-0107](0107-agent-window-and-machine-access-settings.md): the
  Agents window is gone; its sections are library destinations, Apps moves to Settings > Agents, and the approval sheet
  becomes the Agent Question window.
- [ADR-0111](0111-running-machines-in-menu-bar.md) point 5: "the library in front"
  reads "OSMates active" for a question, which opens the Agent Question window.
- The ten cuts leave the app for the beta; the command line keeps each, and MCP keeps
  the four an agent had (point 17).

- Library: the library's shell views (sidebar, rows, detail states, Remote Mac detail, Machine picker, toolbar) live in `OSMatesInterface/Library` so they draw off screen; Overview, Snapshots and the Agents destinations also move from the app to the interface module. The Snapshots scene is removed, since nothing opens it any more; `AgentsSection` and `WindowRequests.requestAgents` are removed from Machine Settings > Agents. Permissions' search text is kept by `LibraryNavigation`, which its model filters by; Apps used it before moving to Settings > Agents. The window's scene is titled Library, its title the selection's.
  The Agents destinations' views were initially copied unchanged into a scratch suite over fixtures for images; in `OSMatesInterface`, `make screenshots` draws them directly. A sidebar's text is vibrant, which only Core Animation's filters draw and a view's
  bitmap skips, so `LibraryScreenshots` hands the harness the settled layers as a `CARenderer` drew them.
- Overview: Overview, the creation's detail and the Info inspector take values (`MachineOverviewFacts`,
  `OverviewHandlers`); the library's sheet that added the ssh Include is gone, Turn On… now opens Settings > Command Line instead of General, and Open in VS Code is disabled until ssh by name is on; a stopped temporary
  machine the library keeps still starts and takes discs, with why it was kept; the inspector's toggle is the shell's;
  the engine keeps the export's state and action, in no placement; Start at Login left the library for Machine
  Settings > Power; the inspector shows the guest's own locale while it runs.
- Snapshots: `ListingTable` rather than a SwiftUI `Table`, moved from `OSMatesPlatform` to
  `OSMatesInterface/Tables` so that a view's module imports no platform adapter; its columns resize and fit once; the
  Snapshots view has an Inspector button of its own; a context menu acts on the row clicked. The agent-session
  banner's checks in [ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 10 moves to the library's
  tests.
- Creator: `.fitted` at 580 x 640, at least 520 x 460, rather than `.form`, with the buttons in a row at
  the bottom; `StagedFile` in `OSMatesPlatform` writes the preparation disc into a temporary replacement directory on
  the chosen file's volume and moves it over that file once whole
  ([ADR-0117](0117-imported-windows-machines-keep-system-uuid.md)).
- Hardware settings: `ByteSizeInput` goes for `Formats.size(parsing:)`; the processor name and the custom display
  size leave the app here; `NetworkActivityUITests` splits from `NetworkAccessUITests`.
- Machine policies: the domain changes too, `MachineSettingChange.snapshotPolicy` carrying a `SnapshotPolicyEdit`
  of the fields given and a new `shareReadOnly`, and `osmates snapshot auto` sends only the flags it is given; the
  Network Access picker's relay note is its help tag, not a footer; `MachineSettingsHost` hands the Agents pane what
  selects a library destination for the machine and what opens the grant editor.
- Permissions: the grant editor is `.fitted` and the Agent Question window `.defaultSize` with
  `.contentMinSize`; a later failed read is a section over the stale rows; Save reads before it replaces and
  rebases an edit on a change made elsewhere; scopes that end apart keep their own ends; paired Macs' questions are
  under Waiting for You; revoking copies takes their folders in `AgentAccess`, an osmatesd change.
- Activity and recordings: Recordings keeps its own Machine picker; the app's composition root hands Activity the
  catalog's action words, since `OSMatesInterface` has no `OSMatesPlatform` dependency; the app's hosts are in
  `OSMates/Agents/AgentsDestinations.swift`.
- Settings: Settings is at least 480 and ideally 560 points wide; Agents replaces the old apps list; exact lines are form rows with Copy, not a `GroupBox`; `Reporter.listing()` throws, so a failed read is
  not "No Reports"; the shell's startup lines name Settings > Command Line.
- Agent apps: an app is on this Mac, not, or unknown while its settings cannot be read
  (`AgentApp.State.mixed` when its files disagree); the welcome's Connect an Agent… is a button that opens Settings >
  Agents, not a link to the guide.
- Machine window: the paused page is window content, so Virtualization.framework's screenshots of a paused
  machine show it rather than the guest's last frame; the release words say "Press ⌃⌥ to release",
  and name the I/O menu while VoiceOver runs, which keeps the chord; buttons that no longer fit beside the agent's
  sentence stay in the Machine menu only.
- Window menus: the window takes disk-only snapshots of a stopped library machine, the sheet reading the
  engine's memory rule; Network Activity is a SwiftUI `Table`; a quit's remembered choice is kept only once the
  machine ended.
- Welcome and diagnostics: the welcome, Finish Updating and Collect Diagnostics are `.fitted` with a minimum and an
  ideal size rather than `.form`; each check or finish of an update announces its own failed restarts.
- Notifications and acknowledgments: a Show Window osmatesd refuses is the library's alert, which changes
  [ADR-0074](0074-input-lifetime-and-background-windows.md) point 8; the
  Acknowledgments views move into `OSMatesInterface`; `AgentText` is deleted.

Note of 2026-11-08 (accessibility and keyboard):
- Rows of push buttons go in `ButtonRow`, which stacks them when their titles don't fit.
- Activity's problem symbol draws in its own system colours, not red; its word stays in the text colour.
- `HelpLinks.guide` is the one help URL, for the app and the worker.
- New Token, Pair a Mac and Connect to a Mac close with Escape once they show Done.
- The snapshot inspector has a Keep switch, since Tab doesn't reach a table cell's checkbox.

## Amendments

- This decision amends
  [ADR-0009](0009-per-vm-dock-identity.md), [ADR-0047](0047-library-window-and-machine-creator.md) points 3 and 4,
  [ADR-0048](0048-the-machine-window.md), [ADR-0079](0079-snapshots-and-machine-settings.md),
  [ADR-0106](0106-first-launch-setup-and-machine-creation.md),
  [ADR-0107](0107-agent-window-and-machine-access-settings.md) and
  [ADR-0111](0111-running-machines-in-menu-bar.md) point 5.
- This decision also changes [ADR-0043](0043-shared-folders.md), [ADR-0044](0044-display-follows-the-window.md),
  [ADR-0045](0045-clipboard.md), ADR-0047, ADR-0048, [ADR-0054](0054-keyboard-shortcuts-and-layouts.md),
  [ADR-0056](0056-ssh.md),
  [ADR-0074](0074-input-lifetime-and-background-windows.md),
  [ADR-0076](0076-processors-caches-and-activity.md), [ADR-0077](0077-agent-permissions-approvals-and-leases.md),
  ADR-0079, [ADR-0085](0085-the-agents-pointer-and-taking-control.md),
  [ADR-0086](0086-worker-enforces-network-egress-policy.md),
  [ADR-0087](0087-open-source-notices-and-sbom.md),
  [ADR-0088](0088-growing-machine-disks-and-guest-volumes.md),
  [ADR-0090](0090-linux-machines-from-arm-disk-images.md), [ADR-0091](0091-quitting-a-machine-asks-first.md),
  [ADR-0093](0093-daemon-updates-restore-running-machines.md),
  [ADR-0094](0094-snapshots-before-machine-version-changes.md),
  [ADR-0096](0096-machines-keep-their-processor-model.md),
  [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md),
  [ADR-0099](0099-engine-uses-usb-audio.md),
  [ADR-0100](0100-shared-diagnostics-archive-for-all-clients.md),
  [ADR-0101](0101-recording-and-exporting-agent-sessions.md), ADR-0106, ADR-0107,
  [ADR-0110](0110-daemon-decides-app-delivers-notifications.md), ADR-0111,
  [ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md),
  [ADR-0117](0117-imported-windows-machines-keep-system-uuid.md),
  [ADR-0123](0123-machine-start-at-login.md),
  [ADR-0124](0124-machine-listing-storage-accounting-and-backups.md),
  [ADR-0126](0126-optional-crash-reports-and-usage-statistics.md),
  [ADR-0127](0127-command-line-installation-and-homebrew-cask.md),
  [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md),
  [ADR-0143](0143-agent-commands-share-mcp-sessions.md),
  [ADR-0144](0144-macos-audio-configuration-at-startup.md),
  [ADR-0147](0147-importing-machines-and-exporting-disks.md),
  [ADR-0149](0149-worker-memory-budget-and-notifications.md),
  [ADR-0150](0150-local-mcp-over-authenticated-http.md),
  [ADR-0151](0151-mac-pairing-and-remote-machine-control.md),
  [ADR-0152](0152-optical-disc-changes-while-running.md) and
  [ADR-0154](0154-beta-updates-and-release-announcements.md).
- Point 19's Dock tile is amended on 2026-11-08 by
  [ADR-0009](0009-per-vm-dock-identity.md): the Dock tile shows the machine's screen with the app's icon over its corner,
  and otherwise the app's icon.
- Amended on 2026-11-09 by [ADR-0161](0161-templates-for-new-machines.md): the sidebar has a Templates section between
  Machines and Temporary; the engine's actions gain Make Template, Turn Back into Machine and New Machine from
  Template…, and its origins a template, which starts, changes and takes discs never; the creator lists the templates
  before the images and makes a template's clone at once.
- Point 17 is amended on 2026-11-10: every remaining item is built before the first beta, so the ten cuts come back to
  the app, each over the use case the command line already calls and nothing new in osmatesd. Export Disk… is in the
  engine's `machineMenu` beside Compact Disk…, the save panel hosting `ExportDiskOptions` (format, and the disk for a
  machine whose import brought others; the name follows the format, `DiskExportChoice`), and the export's progress
  is Storage's `JobProgressRow`, the one a move and a compaction use, with Cancel. Linux from a Disk Image has a
  Source of File or URL on its row, the URL with its checksum and Use Checksum File for the file osmatesd finds
  beside it; a file chosen or dropped makes the source File again. Every Linux form that takes user-data has an
  Advanced section with User Data, its kind and its problems. Hardware has Processor Name for an engine machine,
  checked as the firmware tables take it before it is sent. Display's Size ends with Custom…, a sheet of width and
  height in the machine's pixels whose Change waits for a size the machine takes (`CustomDisplaySize`). Activity's
  toolbar has Verify Trail…, a sheet over `ActivityModel.verify()` whose result a closed sheet forgets. The grant
  editor's Agent picker ends with Choose Program…, which names a program by its executable's path, an app by its
  own program, and osmatesd reads its signature at Save (`GrantEditor.program`). Point 11's inspector sets the
  Access Limit with a picker (`PermissionsModel.setProfile`). A recording's step has Tree and Details again, every
  step its Details. Overview's Usage has Power when osmatesd gives `activity.watts`. MCP gains nothing: agents keep
  what point 17 lists.
- Settings gains Account after General, by [ADR-0164](0164-free-pro-and-team-editions.md) point 18 on 2026-11-10.
- Point 16 and the note of 2026-11-08 are amended on 2026-11-10 for the keyboard and VoiceOver;
  [conventions.md](../development/conventions.md) keeps the working list:
  - A sheet whose last button is Done or Close takes Escape too: Update macOS… once its install began, Show Reports.
  - An alert's lone OK takes Return and Escape. An `NSAlert`'s Cancel gets Escape in code.
  - A sheet puts the focus on its list or its first field, also on a field that shows after a step.
  - A spinner says what it waits for.
  - A button every row repeats names its row's item for VoiceOver: "Revoke “ci”…", "Allow “claude-code” on “dev”…".
- The sidebar's Agents section gains Credentials after Permissions (`SidebarItem.credentials`), with its own search
  and Machine picker, by [ADR-0107](0107-agent-window-and-machine-access-settings.md) point 17 on 2026-11-10.
  Machine Settings > Agents lists the machine's grants and has Show Credentials, which selects it filtered to the
  machine.
- [ADR-0180](0180-app-intents-for-library-machines.md) (2026-11-11): the App Intents ask the engine too, and word its
  refusals as a sentence that names the machine; a machine's Start, Shut Down, Force Stop, Suspend and Take Snapshot
  follow its rules.
- Point 11's Machine picker of every machine the trail knows, read in the background, and point 17's "Other
  Machine… is not cut" are amended on 2026-11-12 by [ADR-0107](0107-agent-window-and-machine-access-settings.md)
  point 7's amendment of that day: the picker lists the library's machines and those of the loaded rows, and Other
  Machine… reads the trail's others only once asked.

Tests: `SidebarItemTests`, `LibraryModelTests`, `PermissionsModelTests`, `LibraryWordsTests`, `AppLinkTests`, `LibraryScreenshots`, `LibraryUITests`, `AppLinkUITests`, `LibraryCommandsUITests`, `MachineActionsTests`, `ActionPlacementTests`, `SurfaceParityTests`, `MachineOverviewFactsTests`, `OverviewWordsTests`, `MachineOverviewUITests`, `SnapshotsModelTests`, `SnapshotWordsTests`, `ListingTableTests`, `SnapshotBrowserUITests`, `MachineCreatorModelTests`, `StagedFileTests`, `CreatorUITests`, `MachineSettingsModelTests`, `MachineSettingsUITests`, `SnapshotPolicyEditTests`, `MachineSettingsNetworkWordsTests`, `NetworkAccessUITests`, `AgentQuestionsTests`, `AgentWordsTests`, `AgentPermissionsUITests`, `AgentQuestionUITests`, `ActivityModelTests`, `ActivityWordsTests`, `RecordingsModelTests`, `AgentActivityUITests`, `AgentRecordingsUITests`, `SettingsWordsTests`, `ReportsModelTests.aListingThatFailsSaysSoInsteadOfNone`, `ReportFinderTests`, `SettingsUITests`, `ReportsUITests`, `CommandLineUITests`, `AgentAppsModelTests`, `PairingModelTests`, `RemoteSettingsModelTests`, `AgentsRemoteWordsTests`, `AgentAppsUITests`, `RemoteSettingsUITests`, `PairingUITests`, `CaptureCueTests`, `FullScreenToolbarPreferenceTests`, `MachineStatePageTests`, `MachineWindowSubtitleTests`, `DockTileTests`, `MachineWindowUITests`, `MachineWindowMenusTests`, `MachineActionsParityTests.theWindowTakesEverySnapshotTheEngineAllows`, `NetworkActivityModelTests`, `SnapshotSheetModelTests`, `MachineWindowModelTests.aQuitKeepsItsChoiceOnlyOnceTheMachineEnded`, `MachineWindowMenuUITests`, `NetworkActivityUITests`, `QuitUITests`, `WelcomeModelTests`, `UpdateModelTests`, `DiagnosticsModelTests`, `OnboardingWordsTests`, `DiagnosticsCollectorTests.aListingThatFailsLeavesTheNamesUnknown`, `OnboardingUITests`, `UpdateSheetUITests`, `DiagnosticsUITests`, `MenuBarWordsTests`, `NotificationPostingTests`, `AcknowledgmentsModelTests.searchesWordByWord`, `MenuBarUITests`, `NotificationsUITests`, `AcknowledgmentsUITests`, `LibraryModelTests.aSearchThatHidesTheSelectionDropsIt`, `LibraryModelTests.selectingAHiddenMachineClearsTheSearch`, `LibraryModelTests.aStateTheSearchNoLongerMatchesDropsTheSelection`, `LibraryModelTests.theSearchMatchesTheRowsSystemWord`, `LibraryModelTests.aDestinationReplacesTheMachineAndAMachineTheDestination`, `LibraryModelTests.aDestinationTakesWhatWasAskedOnce`, `LibraryModelTests.anotherScopeClearsTheDestinationsSearch`, `LibraryModelTests.leavingTheMachinesClearsTheirSearch`, `LibraryModelTests.choosingAMachineTheSearchFoundKeepsTheSearch`, `LibraryModelTests.aRequestBeforeTheLibraryOpensOutlastsWhatWasStored`, `LibraryModelTests.theDetailFollowsOnePrecedence`, `LibraryModelTests.aLostConnectionAfterTheLoadShowsTheServiceUnavailable`, `LibraryModelTests.aRowKeptAfterTheConnectionEndedStartsNothing`, `PermissionsModelTests.theSearchFindsAgentsByNameDeveloperOrMachine`, `PermissionsModelTests.theSearchFindsQuestionsByAgentMachineOrMac`, `AppLinkTests.aMachineAloneSelectsItInTheLibrary`, `LibraryModelTests.aFailedRefreshSaysTheDetailsMayBeOutOfDate`, `LibraryModelTests.aCompactionKeepsItsProgressUntilItsResultIsRead`, `LibraryModelTests.vsCodeWaitsForSSHByName`, `SnapshotsModelTests.quickLookCopiesTheScreenUnderItsNameAndRemovesItWhenClosed`, `SnapshotsModelTests.aRefusedKeepPutsTheCheckboxBack`, `SnapshotsModelTests.sortsByEachColumnAndTiesKeepTheNewestFirst`, `SnapshotsModelTests.takeSnapshotFollowsTheEngine`, `MachineCreatorModelTests.aKeyIsOneRowHoweverOftenItIsAdded`, `MachineCreatorModelTests.anotherImportSourceClearsThePassword`, `MachineCreatorModelTests.theFormStaysWhileCreateWaits`, `MachineCreatorModelTests.noChoiceSendsAURLOrUserData`, `MachineSettingsModelTests.twoFieldsAnsweredInReverseOrderKeepTheNewerValue`, `MachineSettingsModelTests.keepsTheLastSettingsWhileOsmatesdIsAway`, `MachineSettingsModelTests.aGrowthWaitsForTheChangesBeforeIt`, `MachineSettingsModelTests.eachPolicyControlSendsItsOwnField`, `MachineSettingsModelTests.aRestartFollowsOnlyAPolicyOsmatesdTook`, `PermissionsModelTests.savingSendsOnlyWhatChanged`, `PermissionsModelTests.aLaterFailedReadKeepsTheRowsAndSaysSo`, `AgentQuestionsTests.thisMacsQuestionsComeFirstUntilAnotherIsAskedFor`, `AgentQuestionsTests.eachQuestionIsAnsweredWhereItWasAsked`, `ActivityModelTests.navigationKeepsTheRangeAndClearsTheRest`, `ActivityModelTests.allSessionsKeepsTheOtherFilters`, `ActivityModelTests.otherMachineListsADeletedCloneWhateverTheRangeAndPages`, `SettingsWordsTests.thePanesAreInTheirOrderAndAGoneOneOpensGeneral`, `AgentAppsModelTests.groupsAppsByWhetherTheyAreOnThisMac`, `AgentAppsModelTests.aFilesEntrySaysWhoItConnects`, `AgentAppsModelTests.filesThatDisagreeAreMixed`, `AgentAppsModelTests.eachApplyIsItsOwn`, `LibraryModelTests.aRefusedShowWindowIsTheLibrarysFailure`, `LibraryModelTests.aRefusedShowWindowFromTheMenuIsItsFailure`, `LibraryModelTests.endsTheAgentsSession`, `ListingTableTests.aProblemsSymbolTakesItsOwnColorsAndNoRed`, `RemoteSettingsUITests.testEscapeClosesNewTokenOnceItShows`, `PairingUITests.testEscapeEndsAPairingThatHasBegun`, `KeyboardAccessUITests.testPreviewsKeepsDeletesAndRevertsASnapshotByKeyboard`.
