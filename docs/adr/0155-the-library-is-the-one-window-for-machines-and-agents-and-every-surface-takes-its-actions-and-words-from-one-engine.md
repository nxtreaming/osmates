# ADR-0155: The library is the one window for machines and agents, and every surface takes its actions and words from one engine

- Status: accepted. The UI overhaul's record (roadmap UI-17), written by its part 4. It amends
  [ADR-0009](0009-per-vm-dock-identity.md), [ADR-0047](0047-library-window-and-machine-creator.md) points 3 and 4,
  [ADR-0048](0048-the-machine-window.md), [ADR-0079](0079-snapshots-and-machine-settings.md),
  [ADR-0106](0106-the-first-run-registers-osmatesd-and-makes-a-first-machine-in-one-click.md),
  [ADR-0107](0107-agents-have-a-window-of-their-own-and-each-machines-settings-say-which-agents-may-use-it.md) and
  [ADR-0111](0111-the-menu-bar-extra-lists-running-machines-while-osmates-runs.md) point 5. Points 1 to 3 and 12 to 14
  hold from part 4 on; each later point holds from the part that builds it (point 15), and a part's deviation goes in
  its pull request until part 18 folds it in here.
- Date: 2026-11-06
- Evidence: the overhaul's probes P1 to P7 (2026-11-06, a scratch app on macOS 27 with the repository's Xcode: one
  search field re-scoped across five destinations, never two; ⌃⌘I from `InspectorCommands`; no Find item from
  `.searchable`; `@SceneStorage` not restored after a quit; a sidebar of 300 changing rows at 19 ms worst, a 200-row
  snapshot `Table` reversed at up to 745 ms; `.presentationSizing(.form)` a fixed 470 x 400; a `Window` for a question
  that Escape answers Don't Allow). Part 4: `SidebarItemTests`, `LibraryModelTests` (`aSearchThatHidesTheSelectionDropsIt`,
  `selectingAHiddenMachineClearsTheSearch`, `aStateTheSearchNoLongerMatchesDropsTheSelection`,
  `theSearchMatchesTheRowsSystemWord`, `aDestinationReplacesTheMachineAndAMachineTheDestination`,
  `aDestinationTakesWhatWasAskedOnce`, `anotherScopeClearsTheDestinationsSearch`,
  `leavingTheMachinesClearsTheirSearch`, `choosingAMachineTheSearchFoundKeepsTheSearch`,
  `aRequestBeforeTheLibraryOpensOutlastsWhatWasStored`, `theDetailFollowsOnePrecedence`,
  `aLostConnectionAfterTheLoadShowsTheServiceUnavailable`, `aRowKeptAfterTheConnectionEndedStartsNothing`),
  `PermissionsModelTests` (`theSearchFindsAgentsByNameDeveloperOrMachine`, `theSearchFindsQuestionsByAgentOrMachine`),
  `AgentAppsModelTests` (`theSearchFindsAppsByName`), `LibraryWordsTests`, `AppLinkTests`
  (`aMachineAloneSelectsItInTheLibrary`), `LibraryScreenshots`, and the UI tests `LibraryUITests`, `AppLinkUITests` and
  `LibraryCommandsUITests`, which run in the overhaul's first owner session. Earlier parts: part 1's
  `MachineActionsTests`, `ActionPlacementTests` and `SurfaceParityTests`; part 2's tests in
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 10; part 3's in ADR-0047 point 2.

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

The owner approved the whole-app design on 2026-11-06, with seven decisions: the structure of the library, the
detail and the windows; the Dock tile, Quick Look of a snapshot's screen and the clipboard's last-copy lines kept,
rebuilt from system parts; Remote in the first beta; each part merged after the host gates and a review, its UI tests
run in three owner sessions; ten cuts from the app, each with a way back; before and after images in every pull
request that changes what a person sees, drawn off screen; and the toolbar kept in full screen while the machine
holds the keyboard. Probes P1 to P7 measured the shapes it depends on first.

## Decision

1. **Windows.** The library, a unique SwiftUI `Window` and the primary scene, holds machines, the agents'
   Permissions, Activity and Recordings, paired Macs, and each machine's snapshots. The Agents window and the
   Snapshots window go. A new Agent Question window, unique, replaces the approval sheet on the library, so a waiting
   question locks nothing. Machine Settings stays a window per machine, titled "ubuntu Settings". The machine's
   window, AppKit in its worker, keeps its lifecycle and gets native chrome. Network Activity stays in the worker.
   Settings has General, Agents, Command Line, Remote, Updates and Privacy. Acknowledgments, the menu bar extra and
   About stay. The library's sheets are the creator, the welcome, Finish Updating, Collect Diagnostics, Take Snapshot
   and Rename Snapshot; the SSH setup sheet folds into Settings > Command Line and Connect to Mac into Settings >
   Remote.
2. **The library window.** `Window("Library", id: "library")`, `.defaultSize(width: 1040, height: 700)`, and ⌘0 on the
   scene, which the Window menu lists as Library and which brings it back while the menu bar extra keeps the app open.
   A two-column `NavigationSplitView`: no third column, since the data has no third level.
   - **Sidebar**: `List(selection:)` in the sidebar style, one `SidebarItem` per row: `.machine(id)`, `.permissions`,
     `.activity`, `.recordings`, `.apps` (until Settings > Agents takes Apps) and `.remoteMac(id)`. Sections Machines
     (library machines and creations), Temporary (throwaway clones, deleted when they stop), Not in Library (machines
     run from a spec file, which a stopped window starts again), Agents, and Remote Macs; Temporary, Not in Library and
     Remote Macs only while they have a row. The sections replace the Temporary and Not in Library capsules, so
     VoiceOver reads them as headers. Its column is at least 180 points, ideally 220 (P2).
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
   - **Inspector**: `.inspector` on the destination's view, toggled by `InspectorCommands` (⌃⌘I), one visibility for the
     window. Nothing the person needs to stay in control lives only there.
   - **Search**: one `.searchable` in the toolbar on the split view, its text and prompt following the selection:
     "Search Machines" filters the sidebar (a machine and a paired Mac), Permissions, Activity, Recordings and Apps
     filter their content: Permissions by an agent's name or developer and the machine a row or a question names, Apps
     by name, each with `ContentUnavailableView.search` when nothing is left. Edit > Find (⌘F) focuses it, since `.searchable` adds no Find item (P2). A search that hides the
     selected machine drops the selection, and a machine the app selects, as a link or a failure does, clears a
     search that hides it, so the detail and the menus never act on a machine the sidebar does not show. Leaving a
     scope clears its text (P2), so a query that matches no machine never keeps the sidebar empty while the field
     edits another destination's; a paired Mac is in the machines' scope. The search
     matches the name, the system word ("Unknown system" for a machine osmatesd does not describe), the phase word and
     the agent's name.
   - **Toolbar**: New Machine (+); for a machine, the view picker (segmented, principal, the first to go to overflow)
     and the engine's `libraryToolbar` placement: Start or Resume, Shut Down, or Force Stop… for a machine the host
     holds; Show Window, or Open in Terminal for a headless machine; Take Control or Resume Agent while an agent holds
     it; Machine Settings. The lifecycle action and the agent's keep the highest visibility priority.
   - **Title**: the selection's name, a machine's phase as its subtitle.
   - **State**: the selection, the machine's view and the inspector's visibility live in the user's defaults, as
     `@AppStorage`: `@SceneStorage` did not restore them after a quit (P2). The app reads them once at launch, before
     anything asks, so a request made while the library is closed is not undone when it opens.
   - **Drag and drop**: the window takes one file URL, an ISO, IPSW, disk image or another app's machine, with the
     system's drop feedback and no tinted border, and opens the creator of its kind as before
     ([ADR-0122](0122-a-file-opened-with-osmates-or-dropped-on-its-library-opens-the-creator-of-its-kind.md)).
   - **Beta**: no footer in the sidebar; the version is in About and Known Issues in Help.
3. **Navigation as an API.** `LibraryNavigation`, one per app in `OSMatesPresentation` beside the library's model,
   which keeps the selection: `selection`, `machineView`, `isInspectorShown`, `show(_:machine:)` for an Agents
   destination with a machine filter (nil for all), `show(machine:in:)` for a machine in a view, `showRecording(_:step:)`
   to push a recording on Recordings, `take(_:)`, by which a destination applies what was asked once it shows, and
   `restore(from:)` for point 2's state. `detail(updatePending:serviceRegistered:remoteMacs:)` is point 2's
   precedence. The library, Machine Settings, Settings and the menu bar extra have it in their environment; a window
   other than the library calls it and then opens the library window. Later parts add destinations' behaviour, not
   API.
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
   sheet.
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
   Symbols render in the system's colors; no state is told by color alone. Every view of the app and the worker moves
   there as its part rewrites it, so `make screenshots` draws it over fixtures.
8. **Overview and the Info inspector.** Overview is a `Form` whose sections show only with content: the last screen
   (not for a headless machine), Status with the explanation and its recovery buttons, Agent, Connect (addresses, the
   SSH command with Copy, Open in Terminal and VS Code, ssh by name's Turn On…), Usage while it runs, Storage in every
   state with compaction, and Discs. The inspector has the facts that rarely change, each `LabeledContent` selectable,
   and Machine Settings… A failed refresh says "Some details may be out of date" with Try Again.
9. **A creation** shows a `Form`: system, a determinate `ProgressView` with the step, the live screen while it
   installs, its settings and its actions; a drop on the source row takes only the needed kind.
10. **Snapshots view.** FX-135's `ListingTable` (P3: a SwiftUI `Table` stalled on a reversing sort): Name, Created,
    Contents (with "Disk, as after a power cut" for a crash-consistent snapshot), Origin, Size and a Keep checkbox,
    single selection, a pending row first; the inspector with the screen and the caveat; Quick Look on Space through
    `.quickLookPreview`, its temporary files removed; Rename… as a sheet; Delete… on the Delete key, while ⌘⌫ deletes
    nothing in the table; "No Snapshots" with Take Snapshot…; Automatic Snapshots… to Machine Settings.
11. **Agents.** Permissions: questions waiting, then a section per agent with its grants and creator rows, Allow an
    Agent…, Edit…, Revoke, the Machine picker and search; the inspector with the agent's identity and its Access Limit
    read only; live refresh and a failed load shown over stale rows; "No Agent Has Asked Yet". One grant editor sheet.
    The Agent Question window opens itself while OSMates is active, else the Dock bounces once and a notification
    posts; closing it leaves the question waiting, Escape is Don't Allow, Return allows nothing. Activity keeps FX-135's
    table with Range, Machine (every machine the trail knows), From, Problems Only, search and All Sessions while a
    session filter is on. Recordings: a table, a pushed recording on a `NavigationStack`, Screen, Video and Output.
12. **Context menus and menus.** A machine's context menu is the engine's `libraryContextMenu`, actions that are off
    left out; empty space has New Machine… and Open…. The app's menus: File New Machine… ⌘N, Open… ⌘O (an ISO, an
    IPSW, a disk image or another app's machine, into the creator; Import Machine… folds into it), Close ⌘W; Edit Find
    ⌘F; View Overview ⌘1, Snapshots ⌘2, Show Sidebar ⌃⌘S, Show Inspector ⌃⌘I, Enter Full Screen; Machine from the
    engine's `machineMenu`, disabled not hidden, Start or Resume ⌘R with Start with Basic Display ⌥⌘R as its Option
    alternate, Shut Down ⇧⌘R, Machine Settings… ⌥⌘, and Delete Machine… ⌘⌫; Window with Library ⌘0; Help. While
    osmatesd does not answer, no machine's action is enabled.
13. **⌘⌫ follows the focus.** Delete Machine… takes ⌘⌫ only while the sidebar or Overview has focus, through a focused
    value and `.disabled`, which keeps the shortcut in the menu (P2). While the Snapshots table has focus, Delete
    deletes the selected snapshot and ⌘⌫ does nothing, so one key never means two things; a text field keeps ⌘⌫ for
    itself.
14. **Remote Macs** show in the sidebar while one is paired; a paired Mac's machines are a read-only `Table` (Name,
    State in the shared words, Agent), and one that does not answer says "Can't Reach Mac mini" with the reason above
    what it last sent.
15. **The other surfaces.** The creator is a sheet in two steps, Choose a System then a `Form`, `.fitted` (P5: `.form`
    is a fixed 470 x 400), with one `ResourceField` for creator, import and Machine Settings and validation as labels
    under their fields. Machine Settings is a `TabView` of nine panes, each a `Form`, each change sending one field,
    run one at a time with an answer applied only when no later change waits. The machine's window: the subtitle
    says the shared status word, the agent or the capture state, the capture notice's HUD goes (its words move to the
    subtitle, an accessibility announcement and help tags), the agent's accessory is an `NSStackView` of standard
    controls, paused and stopped are one state page in the display's place, the agent's pointer uses the accent color
    and honours Reduce Motion, the menus split into Machine and I/O, and one Clipboard menu builder serves the toolbar
    and the menu. Network Activity is a `Table` with a three-state Result and an Allow… sheet. Settings' panes are
    regrouped (point 1). The menu bar extra is built from the engine and counts remote questions. The welcome, Finish
    Updating and Collect Diagnostics are `Form`s without fixed sizes. Notifications keep their categories; an update
    problem gets one without Finish Update. About shares one version formatter.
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
    Disconnect or Undo Agent Session; Escape cancels every sheet. `scripts/check-interface.sh` in `make lint` enforces
    the visual rules, with one allow list per part that its part deletes, until only the agent's pointer is left.
17. **Cut from the app for the first beta**, each still in osmatesd and on the command line, and each a "bring back"
    task in the roadmap: Export Disk… (`osmates vm export`), a Linux image from a URL with a checksum, custom
    cloud-init user-data, the processor name (`osmates vm set --processor-name`), a custom display size, Verify
    Trail… (`osmates audit verify`), Choose Program… in the grant editor (`osmates agents allow` with a path), editing
    an agent's Access Limit (`osmates agents profile`; read-only in the app), the recording's Tree and Details tabs
    (`osmates recordings export`), and the power draw in Overview. MCP keeps what it had: `vm_create` takes the URL
    with its checksum, the user-data and the display size, and `vm_info` the power draw. Verify Trail, the Access
    Limit and grants stay the person's: osmatesd takes them from the app and the person's command line only, never
    from an agent. Other Machine… is not cut: Activity's Machine picker lists every machine the trail knows.
18. **Parts.** One pull request per part, eighteen in seven waves, at most four at once, with no hand-written file in
    two parts of a wave; only part 3 edits the roadmap, only this part the ADRs in its wave, only parts 4 and 18 the
    shared UI test support. A part merges after `make build`, the unit and package tests, `make lint` with the
    interface check, a build of the UI tests and a review. Its rewritten UI tests run in the owner sessions after
    waves 2 and 4 and at the end. Each part that changes what a person sees moves its views into `OSMatesInterface`
    unchanged, draws the before images, rewrites them and draws the after images with `make screenshots`, off screen
    in light and dark at 2x, over fixtures only; what does not draw off screen (title bar, toolbar, menus, a sheet's
    presentation, Liquid Glass behind other windows, a selected row's emphasis) is captured in an owner session.
19. **Owner decisions kept.** The per-machine Dock tile stays, as the app icon with the machine's initials as SF Symbol
    letter tiles in a system color picked by the machine's ID, set through `NSApp.applicationIconImage`, redrawn when the
    appearance changes. Quick Look of a snapshot's screen stays. The Clipboard menu's last-copy lines stay, in
    localized phrases. In full screen while the machine holds the keyboard and pointer, the toolbar with the title and
    the release subtitle stays shown, with a View menu item to turn it off.

## Consequences

- One window manages machines and agents; a question no longer locks it.
- A person finds every action of a machine in the same order with the same words in each place, and the parity
  matrix of part 1 keeps them so.
- [ADR-0009](0009-per-vm-dock-identity.md): the Dock tile is drawn from system symbols and colors instead of a
  hand-drawn capsule and a calibrated hue.
- [ADR-0047](0047-library-window-and-machine-creator.md) point 3: Snapshots are a view of the machine, Agents a
  sidebar section, the inspector a destination's, and Machine Settings stays a window; point 4: the sidebar has
  sections and destinations, the search sits in the toolbar and follows the destination, ⌘⌫ follows the focus, and a
  row has no thumbnail.
- [ADR-0048](0048-the-machine-window.md): the window's chrome, menus and paused and stopped states are rebuilt from
  standard controls, and the toolbar stays in full screen while the machine is captured.
- [ADR-0079](0079-snapshots-and-machine-settings.md): no Snapshots window; `/snapshots` selects the library's view,
  and Machine Settings is titled after its machine.
- [ADR-0106](0106-the-first-run-registers-osmatesd-and-makes-a-first-machine-in-one-click.md): the welcome is a
  sized-by-content `Form`, and the library's unavailable state says "OSMates Isn't Running" with the same explanation.
- [ADR-0107](0107-agents-have-a-window-of-their-own-and-each-machines-settings-say-which-agents-may-use-it.md): the
  Agents window is gone; its sections are library destinations, Apps moves to Settings > Agents, and the approval sheet
  becomes the Agent Question window.
- [ADR-0111](0111-the-menu-bar-extra-lists-running-machines-while-osmates-runs.md) point 5: "the library in front"
  reads "OSMates active" for a question, which opens the Agent Question window.
- The ten cuts leave the app for the beta and come back as roadmap tasks; the command line keeps each.
- The UI tests run late: a failure an owner session finds goes to a fix of the part that owns it.
- Part 4's own deviations from the design: the library's shell views (sidebar, rows, detail states, Remote Mac
  detail, Machine picker, toolbar) live in `OSMatesInterface/Library` so they draw off screen, while Overview,
  Snapshots and the Agents destinations stay the app's views until their parts move them; the Snapshots scene goes
  with part 4, since nothing opens it any more; `AgentsSection` and `WindowRequests.requestAgents` stay for Machine
  Settings > Agents until part 9, the library taking such a request; Permissions' and Apps' search text is kept by
  `LibraryNavigation`, which their models filter by; the window's scene is titled Library, its title the selection's.
  The Agents destinations' views are the app's, so `make screenshots` cannot draw them: part 4's images of them come
  from those views copied unchanged into a scratch suite over fixtures, and parts 10, 11 and 13 draw them with `make
  screenshots` once they move them. A sidebar's text is vibrant, which only Core Animation's filters draw and a view's
  bitmap skips, so `LibraryScreenshots` hands the harness the settled layers as a `CARenderer` drew them.
