---
status: proposed
date: 2026-10-29
---

# ADR-0107: Agents have a window of their own, and each machine's settings say which agents may use it

- Builds on [ADR-0104](0104-shared-errors-and-recovery-actions.md) for failures,
  [ADR-0102](0102-guest-content-is-marked-and-bounded.md) for the guest's text, and
  [ADR-0085](0085-the-agents-pointer-and-taking-control.md) and ADR-0077 for the driving line and the approval sheet,
  which stay as they are.

## Context

What the app had of agents:

- Settings > Agents lists clients by signature, their grants with Revoke, and the questions that wait, with no way to
  answer them there. Nothing allows a client ahead, changes what a grant gives, or shows one machine's agents.
- The approval sheet on the library window, and the driving line in a machine's detail and its window's accessory.
- `osmates mcp install` registers the server with 13 clients, showing only the change to OSMates' own entry and
  keeping a backup. Claude Code goes through its `claude` command, found on the PATH.
- `osmates audit show|machines|verify` and `osmates recordings list|show|export`, which only the app and the command
  line may use. No window shows either. A machine's Settings has a Recording pane with Show Recordings in Finder.

What the platform says and gives:

- Apple's guidelines: the settings window is for infrequently changed settings and takes its pane's size; tables have
  column headings people sort and resize; outline views show hierarchy; the search field sits at the toolbar's
  trailing end; custom shortcuts only for frequent commands, and Shift-Command-A is Deselect All.
- SwiftUI on macOS 27: `Window` scenes, which the Window menu lists; `NavigationSplitView`; `Table`; `inspector`
  with `InspectorCommands`; `searchable`; `quickLookPreview`; `restorationBehavior(.disabled)`. ImageIO's
  `kCGImageSourceAllowableTypes` limits a decode to the types named.
- An app opened from the Finder gets launchd's PATH, `/usr/bin:/bin:/usr/sbin:/sbin`, and none of the variables some
  clients read for their files. Claude Code's installer puts its launcher in `~/.local/bin`; Homebrew links into
  `/opt/homebrew/bin`, where npm's scripts start with `#!/usr/bin/env node`.

What the trail and recordings cost:

- The trail is up to 1 GiB in files of up to 64 MiB, a new one each UTC day; an agent at one request a second writes
  about 20 MB in 8 hours. `auditRecords` paged forward only, and every page listed the files by reading each one's
  head and tail, then read its cursor's file from the start. A page without a cursor read every file. A machine or
  session filter reads every file from the first on each page, as a result follows its call by `ref`.
- A recording's trajectory was built from the trail's machine-filtered pages from the recording's start to the
  trail's end, each reading the whole trail.
- A cast keeps the guest's colors and cursor moves, which a terminal acts on.
- `osmatesd` appends a grant, and a revoke takes scopes from every grant of the client on the target. Editing one
  grant cannot be said with those two. What a machine's creator may do comes from rules `osmatesd` applies when a call
  comes, which no reply showed.
- The Credentials screen belongs in the Agents interface; credential support and its command line are not built yet.

## Decision

1. **The Agents window.** One `Window` scene, "Agents", that the Window menu lists, with no keyboard shortcut. Two
   columns: the sidebar's sections, then the section's content; a section with details shows them in an inspector,
   which View > Show Inspector toggles. Sections, in order: Apps, Permissions, Activity, Recordings
   (`AgentsSection`); credential support adds Credentials after Permissions. It opens at the last section used and is not reopened
   at launch. It opens from the Window menu, the library's Machine menu (Show Agent Activity, Show Recordings), the
   machine detail's Agent section (Show Activity), a machine's Settings > Agents (Show Recordings), and a machine
   window's Machine menu through `osmates://machine/<id>/activity` and `/recordings`, which open the section filtered
   to that machine. Settings keeps General, Updates and License.

2. **Apps.** The clients `osmates mcp install` knows, through the same `ClientRegistrar` and `ClientListing`, found on
   this Mac first. A row has the client's name, its state (Not Connected; Connected with Full, Operator or Read Only
   tools; Connected to Another Copy of OSMates; Settings Can't Be Read, with why) and Connect... or Change...; its
   context menu has Disconnect... and Show in Finder.
   - The sheet: the tools, each file's path with OSMates' entry, its lines that change as `-` and `+`, and where the
     backup goes, or for Claude Code the exact commands OSMates runs, and the client's next step. Cancel and Connect,
     or Save; Connect is the default. The tools stay as they are while Connect or Save runs. Disconnect... shows the
     removal with no default button.
   - The entry runs this app's `Contents/Helpers/osmates` with links resolved, built by the same function the command
     line uses. From a read-only volume, Connect is off and the detail says to move OSMates to Applications.
   - `ClientRegistrar` looks for `claude` on the PATH, then in `~/.local/bin`, `/opt/homebrew/bin` and
     `/usr/local/bin`, and runs it with its own folder first on the PATH and HOME set to the home it planned for, at
     most 60 seconds; Cancel ends it. Its output is read as it comes, and no longer once it ended, as a program it
     started may keep the pipe open. Not found, the sheet gives this app's `osmates mcp install claude-code` for
     Terminal with Copy.
   - A client whose files a variable can move (CLAUDE_CONFIG_DIR, CODEX_HOME, GROK_HOME, CLINE_DATA_DIR, CLINE_DIR,
     CLINE_MCP_SETTINGS_PATH, XDG_CONFIG_HOME) shows its file's path and says that whoever set that variable connects
     it from Terminal, with the command and Copy.
   - A file changed between the sheet and Connect is not written; the sheet plans again. `osmatesd` takes no part.

3. **Permissions.** Settings > Agents moves here: the questions that wait first, each with Answer..., which brings its
   sheet forward on the library window; then each client by signature, with what it may do on each machine and on new
   machines, until when, and Edit... and Revoke. The inspector shows the client's identity. Allow an Agent... is in
   the toolbar; Revoke Everything... asks first with no default button.

4. **One grant editor** serves Allow an Agent..., Edit... and a machine's pane: the client (seen clients first, or
   Choose Program..., whose signature `osmatesd` reads from its path; an app can run `osmates mcp` through a helper
   OSMates identifies on its own), the machine or New Machines (lifecycle only), the scopes in the approval sheet's
   words, the folders with Read Only, and 24 Hours or Always as the signature allows. Return never grants.
   - It starts from the union of the client's grants on the target, expired ones left out, also once Allow an
     Agent... has the client and the machine picked; Always if one of them is, else 24 Hours if one is, End Session's
     markers counting for none. Save is off until something changes; with nothing ticked it is Revoke.
   - Save sends one `GrantRequest` with `replacing`: `osmatesd` replaces the client's grants on that target in one
     change of `Permissions.json`, then drops its session grants there, then answers the open questions it covers.
     A client with nothing there, or a program chosen by its path, which only `osmatesd` knows by its signature, is
     added to instead. A failed write changes nothing. The sheet says that 24 Hours counts from now and that a running
     session keeps only what is ticked. `osmates agents allow --replace` sends the same; `allow` alone still adds.

5. **What a creator may do.** `permissions` returns `creatorAccess`, from the rule `osmatesd` applies to calls: the
   client that made a machine may do everything but copies with the Mac and forwards while it may create machines,
   and on a clone what it may do on the origin. The app and `osmates agents list` show it without Edit or Revoke, with
   what ends it: lifecycle on New Machines, or the origin's access.

6. **A machine's Agents pane** replaces Recording: Agents That May Use It (each client's grants with Edit... and
   Revoke, the creator's row, Allow an Agent... with the machine set), then Record Agent Sessions, its note and Show
   Recordings, off until the machine has one.

7. **Activity.** The trail as a table, newest first: Time, Machine, From, Action, Outcome (a symbol and a word: OK,
   Refused, Asked, Failed, Cancelled, or Changed for a line whose hash does not match). One row per call with its
   result and job end, per event, per session's start and end, per file problem, gap and prune, and per line that is
   no record.
   - The toolbar: a range (Last Hour, Today by default, Last 7 Days, Last 30 Days, All); Machine (all, the library's,
     gone ones seen in loaded rows, and Other Machine..., a sheet over `auditMachines` read only then); From; Problems
     Only; Verify Trail...; the search field. The inspector has the record's fields, Show This Session, Show in
     Recording and Copy Records, the trail's own lines.
   - Loading: newest-first pages off the main thread, the next when the table nears its end or while filters match
     fewer than 200 rows, up to the range's start or 100,000 records, where a footer says the range holds more. A
     machine a link asks for before the library is read takes its name once it is.
   - Live: while the section shows and some of its window is on screen, with another window or app in front too, a
     forward page after the trail's end waits up to 25 seconds for what comes. A hidden, minimized or wholly covered
     window stops it (`NSWindow.occlusionState`), and it reads on from the trail's end it reached when the window
     shows again. Its rows count apart from the range's; 100,000 of them load the range again. A page that fails
     reloads, a reload that fails is tried again, and the footer says why meanwhile. Within 250 ms of the tail's last
     change, what comes waits and shows with the next. Rows read before the ones shown, as the tail's
     after a page loaded while it waited, are dropped.
   - The table is a standard `NSTableView` that reloads without animation for each listing the model makes off the
     main actor, keeping its selected and top rows by identity. The columns keep the widths, order and
     visibility the person gave them; Time, whose rows load the older pages as they show, cannot be hidden.

8. **The trail's pages.** A cursor holds the byte its next read starts from, so a page seeks instead of reading its
   file again, and `osmatesd` lists the trail's files by name without opening them (`AuditStore.fileNames()`; its read
   takes a start and an end).
   - `newestFirst` reads from the snapshot's end backward, before `before`, numbering a file's lines once when it
     enters it; it ends at the first record older than `since` or below `seqs`, keeps lines that are no record inside
     that span, and refuses a machine or session filter, as a result follows its call by `ref`, which reading backward
     meets first.
   - A forward page skips files wholly below `seqs` by their names and ends after `until`, before a file whose name
     says it began after `until`; a walk newest first does not enter a file whose next began at `since` or before,
     which its name, in whole seconds, tells only once it is a second or more before `since`.
   - A page that reaches the trail's end returns `end`; a forward page after it with `wait` returns when the trail
     grows or the wait ends, at most 30 seconds.
   - A clock set back can end a time bound early. `osmates audit show --newest-first [--limit n]` gives the same pages.

9. **Verify.** Verify Trail... runs `verifyAudit` in a sheet: No Problem Found with the files, records, span and heads,
   or each problem with its file and line, the gaps, prunes and notes. Kept copies stay the command line's
   (`--against`), which needs Full Disk Access to read Time Machine's.

10. **Recordings.** A table of recordings, newest first: Machine, Agent, Started, Ended or Recording, Steps, Size, with
    Export... and Show in Finder. One opens in place: its header and problems, its steps as a table, and the selected
    step's Screen, Video, Output, Tree and Details. Space shows the screen in Quick Look from a copy named
    "<machine> step <n>.png" in a folder of the temporary folder named for the app's bundle identifier, written and
    removed through `HostFileSystem`, removed when the recording closes and at the next launch. Video plays the
    display's video from the step's time, seeking to the frame, once the whole file has the SHA-256 its end gives,
    hashed once while the recording shows. Export... writes the ATIF folder as `osmates recordings export` does.

11. **A recording's trajectory** reads only its span of the trail, unfiltered: from its open line's `seq`, until a
    minute past its close for a closed one. A lease that opened it with no call in flight gives no `seq`: its open
    record is found newest first below the first call it holds; without that record the span starts a second before
    the open line, and the trajectory says so. It keeps the session's records, the machine's, and what refers to them,
    and finds the session's open record reading back to the session's start. The app, `recordings show` and
    `recordings export` share it.

12. **What the app reads of a recording.** Plain files inside the recording's folder, no link, through
    `RecordingFileReader`, with the index's lines that `RecordingExport` now carries; a file the index does not
    describe is not read. A screen at most its size in pixels times four plus 1 MiB, sides whose product overflows
    refused, decoded only once its SHA-256 matches its index line, by ImageIO held to PNG, at the index line's size. A
    tree at most 16 MiB, held to the shape a capture lets through (2,000 elements, 100 deep, each at most one deeper
    than the one before) and outlined without recursion, every string escaped. A video at most the recording's video
    budget, played by AVFoundation only once its SHA-256 matches its end's. A cast hashed whole up to its 64 MiB cap,
    with 4 KiB more for the markers that follow a cut, and its first 8 MiB shown as text through
    `AsciicastText`: `o` events only; line feed, carriage return, backspace and tab as a terminal moves; every escape
    and control sequence in its escape and C1 forms, and other controls, dropped; control and bidi characters left
    escaped; markers on their own lines; 64 KiB a line. It is a parser of the guest's bytes with the fuzz target
    `cast-text`. No terminal or web view plays a cast.

13. **Privacy.** No MCP tool or resource; the tool count stays 39. The app reads recordings and the trail only with
    requests `osmatesd` refuses to agents, keeps no copy but Quick Look's temporary one, and shows no screen until a
    recording is opened. The window is not restored at launch. Notifications and diagnostics carry none of it. A
    process of the person's user can read the files and capture the screen; the app does not hide its window from
    capture.

14. **Accessibility.** Headed tables with row labels; outcomes as a symbol and a word; diff lines read as removed or
    added; screens labelled with their step and size; output in a read-only text view; every action in a menu,
    context menu or button; Space, Return, Command-F and Escape; each section and sheet passes
    `performAccessibilityAudit`.

15. **Failures and words.** As ADR-0104 has them. A section `osmatesd` serves that fails to load shows
    `DaemonUnavailableView`, which takes an optional retry and here offers Try Again, while Apps works on; its title
    is the machine windows' "OSMates Is Not Running" and the Explanation under it says what failed. `ClientError` has one wording for the app and the command line, which names no OSMates
    command; a client's next step is typed and each surface words it.

16. **Layers.** Presentation holds typed values: `AgentsSection`, `AgentAppsModel` over `AgentAppsSetup` (closures the
    composition root makes over `ClientRegistrar`, as `SSHSetup`; Presentation does not import the clients' module, so
    the setup has its own `AgentApp` and next step), `PermissionsModel` with `GrantEditor`, `ActivityModel` with
    `ActivityLoader` and `ActivityListing`, `RecordingsModel`, `RecordingModel`. `AsciicastText` is in the domain,
    `RecordingFileReader` a use case, `PNGScreen` and `ListingTable` in the platform adapters. No new port;
    `FakeAgentAccess` fakes the person's side of `AgentAccessService`.

17. **Credentials.** Once credential support is available, the Credentials section lists credentials, adds and
    changes one with its value typed once and never shown, removes, grants and revokes per machine, and shows a
    machine's trust. Nothing of it shows before. A client added to the catalog shows in Apps without a change here.

## Consequences

- Connecting an agent is a click and a sheet that shows exactly what changes.
- What an agent may do on a machine, made or granted, is seen and changed in that machine's Settings and in the Agents
  window, with one editor and one request.
- The trail's newest records show at once, and reading it costs `osmatesd` what a page holds, not the trail before
  it; an open Activity section costs nothing while nothing happens.
- A recording opens in the time its span of the trail takes to read; `recordings show` and `export` get faster too.
- The app reads the guest's bytes for the first time, in casts, trees, screens and videos; each has its check, and
  casts their fuzz target.
- Settings has no Agents pane and a machine's Settings no Recording pane;
  `osmates://machine/<id>/settings?pane=recording` is gone and `pane=agents` takes its place.
- The Credentials section still needs credential support.

## Alternatives

- Settings for any of it: tables with details need a window that grows.
- The library's detail: the trail and recordings span machines and outlive them.
- Three columns: a five-column table and a recording's steps do not fit a middle column.
- A terminal emulator or a web player for casts: a terminal acts on the guest's control strings.
- Filtering by machine in `osmatesd` newest first: results come before their call reading backward.
- Polling the trail every few seconds: a page that waits costs nothing while nothing happens.
- Tailing only while the window is key: an agent works while the person is in another app or window.
- Reading the login shell's PATH or variables: it runs the person's startup files from the app.
- A toggle per scope sending grant and revoke: revoke takes a scope from every grant, so durations could not stay
  apart.
- Edit or Revoke on a creator's row: grants do not take away what making the machine gives.
- Deleting a recording from the app: retention removes it after 14 days, and the trail anchors it.
- Hiding the window from screen capture, and a keyboard shortcut for the window.

## Amendments

- point 11 of [ADR-0036](0036-mcp-surface.md): the app registers the server too, through the same
  `ClientRegistrar`, which also looks for `claude` in the folders its installers use and runs it with that
  folder on its PATH.

- [ADR-0047](0047-library-window-and-machine-creator.md): the app has a third kind of window, Agents.

- points 4, 7 and 13 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md) and its consequence on
  screens: Settings > Agents moves into the Agents window and each machine's Settings; the app allows ahead
  and edits; a person's grant can replace the client's grants on its target (`osmates agents allow
  --replace`); `permissions` says what each machine's creator may do by having made it.

- points 4, 5 and 8 of [ADR-0079](0079-snapshots-and-machine-settings.md): a machine's Settings has an Agents
  pane in place of Recording, a machine's links gain `activity` and `recordings`, and its window's Machine
  menu opens them.

- points 6 and 10 of [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): a page's
  cursor holds the byte it reads from; `auditRecords` pages newest first, stops at a time and waits for what
  comes; `osmates audit show --newest-first`.

- points 14 to 16 of [ADR-0101](0101-recording-and-exporting-agent-sessions.md): a trajectory
  reads only the recording's span of the trail; the app lists, shows and exports recordings; the recording
  setting moves to the Agents pane.

- point 7 of [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): `AsciicastText` has the
  fuzz target `cast-text`.

- [ADR-0107](0107-agent-window-and-machine-access-settings.md):
  the threat model: the app reads recordings' casts, trees, screens and videos.

- Point 3 is amended by [ADR-0111](0111-running-machines-in-menu-bar.md):
  Answer… opens the question's link in this copy of the app through `AppLinkOpener`.

- Point 6 is amended by
  [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md): a
  machine's Agents pane gains Programs in This Machine, one switch for its programs' requests.

- Point 1 is amended by
  [ADR-0141](0141-license-files-and-payment-messages-removed.md):
  Settings has no License tab.

- Point 3 is amended by [ADR-0143](0143-agent-commands-share-mcp-sessions.md):
  a client's inspector sets its profile.

- [ADR-0107](0107-agent-window-and-machine-access-settings.md):
  Point 7 is amended (2026-11-05): rows that replace the shown ones, after a filter, a sort, a range or a
  reload, make the table again instead of removing rows one by one, which held the main thread for minutes
  with a few thousand rows; the tail changes the table at most every half second, with what came meanwhile,
  and rows read before the ones shown are dropped.

- Point 7 is amended again (2026-11-06), and point 2 of
  [ADR-0047](0047-library-window-and-machine-creator.md): the table is a standard `NSTableView`,
  `ListingTable` in `OSMatesPlatform`, which imports no model, so package tests run it; `ActivityTable` hands
  it the rows in the app. `ActivityModel` filters, searches and sorts every loaded row off the main actor into
  an `ActivityListing`, shows only the newest one asked for, and says whether its rows are others or the same
  with some changed; the table reloads without animation, keeps the selected row and the top row on screen by
  identity, and reloads only the changed rows, those it made off screen too, when a result joins its call.
  Rows load as their row views come on screen. Columns sort through sort descriptors, keep their widths, order
  and visibility under an autosave name, and the header's menu hides any but Time; a row has a VoiceOver
  label, type-select, Edit > Copy and a context menu (Copy Records, Show This Session, Show This Machine's
  Records). The tail's changes come at most every 250 ms. Other Machine… lists the trail's machines newest
  made first. Measured over 10,001 rows with an accessibility client reading 1,000 rows before each step, as
  an XCUITest snapshot or VoiceOver does, by how late the main thread answers a ping (wall time, with other
  builds running on the Mac): the SwiftUI `Table` as it was, over the model as it was, held it up to 516 ms
  for a range, 505 ms for a sort and 964 ms in the tail at 5 calls a second, with a call on top after 1,642
  ms; the same `Table` over the new model, made again for each listing of other rows, 105 to 221 ms;
  `ListingTable`, run alone twice, 43 to 58 ms for each filter, search, machine and sort step, shown within
  115 ms, 49 and 68 ms for a new range (its 150 rows of the last hour shown after 146 and 150 ms), 56 and 66
  ms in the tail with each call on top within 306 ms, and under 1 ms while Verify Trail checks the whole
  trail. The UI test run of 2026-11-05 froze for minutes in the SwiftUI table's animated row removal, which no
  in-process measure reproduces: SwiftUI's `Table` has no reload without that diff, the remade table was the
  workaround that froze, and an `NSTableView` never animates a reload.

- Amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-06): the Agents window is gone; Permissions, Activity and Recordings are destinations of the
  library's sidebar (Apps too until Settings > Agents takes it), `/activity` and `/recordings` select them
  filtered to the machine, one search field and one inspector visibility serve them, and the approval sheet
  becomes the Agent Question window.

- Points 2 to 10 are amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07), the views in `OSMatesInterface`. Point 2: Apps is Settings > Agents, a `Form` with sections On
  This Mac, Settings Can't Be Read and Not Found: whether an app is on this Mac is unknown while its settings
  cannot be read, and an app whose files disagree is Connected in Some of Its Settings, each file's state
  listed. The sheet shows each file's Adds and Removes as plain monospaced lists, without colored fills;
  Connect is its default button, Save and Disconnect never are; each change the sheet applies says what it did
  and what is next. Point 3: Permissions is a library destination: Waiting for You first, this Mac's questions
  then its paired Macs', each with Answer…, which opens the Agent Question window; then each agent's grant
  rows, saying what it may do and until when ("Partly until" when scopes end apart) and "Limited by" its
  Access Limit below Full. Allow on Another Machine… and Revoke Everything for … are in any row's context menu
  and the toolbar's Agent menu, beside Allow an Agent…, Edit…, Revoke and the Machine picker, which keeps one
  machine's rows and questions. It reads again every 5 seconds while it shows and when a question comes or
  goes, and a later failed read keeps the rows under "Permissions May Be Out of Date" with Try Again. The
  inspector shows the Access Limit read only; `osmates agents profile` changes it. Point 4: Choose Program… is
  cut, so the editor offers only agents seen that can keep a grant, and `osmates agents allow <path>` allows a
  program not yet seen. Save sends only what changed, scopes unticked revoked and ticked added, so what the
  agent got elsewhere stays; a Save that replaces every grant there, or copies with their folders, first reads
  osmatesd again and, on a change made meanwhile, puts the person's edit on what is there now and asks to save
  again. Scopes that end apart each show their end, and a duration chosen counts for what is ticked now. Point
  5: a creator row's Show Permissions of “ubuntu”, or Show New Machines Permissions, selects the row its
  access comes from, clearing a filter that hides it. Point 6: a machine's Agents pane lists no agents: Record
  Agent Sessions with Show Recordings, on unless the recordings cannot be read, where it says why; Programs in
  This Machine May Ask for Snapshots, Reverts and Restarts
  ([ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md)); and
  Permissions with Allow an Agent…, the machine fixed, and Show Permissions for This Machine, which selects
  Permissions filtered to it. Point 7: Activity keeps `ListingTable`; Action is in words, From names the
  client as its signature does, and Time is the time alone for today. Machine lists every machine the trail
  knows, from `auditMachines()` read in the background, which replaces Other Machine…; asking for a machine's
  activity keeps the range and clears the session, From and the search; All Sessions shows while a session
  filter is on and clears it alone; a spinner, empty-state views and a line under the table replace the
  footer. Point 9: Verify Trail… is cut from the app; `osmates audit verify` keeps it. Point 10: Recordings
  shows Length for Ended or Recording and a Machine picker of its own; a recording opens pushed on a
  `NavigationStack`, with the system's back button; its step pane has Screen, Video and Output, Tree and
  Details cut, which Export… and `osmates recordings export` write; one Export… serves the list and the
  recording; No Recordings offers Open Machine Settings….
- The cuts in the amendment above are undone on 2026-11-10 by [ADR-0155](0155-library-window-and-shared-engine.md) point 17's amendment. Point 3:
  the inspector's Access Limit is a picker, which `osmates agents profile`'s request sends. Point 4: the Agent
  picker ends with Choose Program…, an executable or an app's own program by its path, whose signature osmatesd
  reads at Save. Point 9: Activity's toolbar has Verify Trail…. Point 10: a step has Tree, an outline of the tree
  the agent read, held to a capture's shape with every string escaped, and Details, which every step has.
- Point 17 is built on 2026-11-10, over [ADR-0160](0160-proxy-credentials.md): Credentials is the library's
  destination after Permissions. Each credential shows its hosts, places and variable, then each machine it is granted
  to and until when. Add Credential… and Change… take the value in a secure field, which `CredentialsModel` hands to
  `CredentialService` as the command line's standard input does and keeps nowhere; a change of hosts takes it again.
  Grant…, Grant Again…, Revoke, Revoke on Every Machine… and Remove… send what `osmates credential` sends, and a
  refusal shows osmatesd's explanation with its actions. Without OSMates Pro, Add, Change and Grant are off with the
  requirement's footer ([ADR-0164](0164-free-pro-and-team-editions.md) point 12); Revoke and Remove stay on. A
  machine's Agents pane lists its grants with Revoke, Grant a Credential… and Show Credentials, says what the guest
  claims of the authority, asks a running macOS guest's administrator to trust it, and removes it once nothing is
  granted there.
- Point 7 is amended on 2026-11-12, undoing the Machine picker of the 2026-11-07 amendment above, after Activity hung
  on a trail of 200,434 records in 905 files with 1,504 machines, 1,168 of them deleted clones of guest test runs.
  That picker listed every machine the trail knows: each evaluation of it, which every keystroke of the search and
  every load caused, made the machine list twice and 1,504 menu items, and osmatesd read every line of the trail for
  `auditMachines` (5 to 12 seconds of a core), again at each file's start and each machine made or deleted.
  - The picker lists the library's machines and every machine of the loaded rows, grouped Temporary, Not in Library
    and Deleted as the rows say, and ends with Other Machine…. The model keeps the list and makes it again only when
    the library or the loaded rows' machines change, off the main actor with the listing whose rows name other
    machines; a choice is found by identifier and by name in dictionaries; the library is assigned only when it
    differs, read at each load and again when the tail reads a machine made or deleted. A file's start is no machine
    change. The picker's choice is kept apart from the filter and changes only with the filter's machine or the list,
    so a search key or another filter leaves the picker as it is.
  - Other Machine… is a sheet over `auditMachines`, read only once it opens and again while it shows when the tail
    reads a machine made or deleted: Name, Created, Deleted and Records in an `NSTableView` like the Activity table,
    newest made first, sorted by a header, a search field past 10 machines, and Show or a double-click to filter to
    the machine. Once the list comes, the search field takes the focus, or the list without it. A failed read says
    why with Try Again; a later failed read keeps the list.
  - Paging appends: the loader hands out only what changed since its last batch, a page's rows, the tail's rows and
    the rows handed out before that a result joined; the model keeps the rows a page each and appends. While the
    listing shown is the newest asked for, with the same filters, sort, day and rows but pages read further back,
    only those pages are filtered and join it, merged in order under a column sort with ties after the rows shown. Any
    other change makes the listing from every row, off the main actor as before. A range's rows and the listings
    replaced are freed off the main actor. Before, each page copied every loaded row and filtered them all again:
    paging to the 100,000-record cap with a filter that keeps nothing handled about 5 million rows.
  - The tail's rows join the model's at once and show together at the end of the 250 ms interval, unless a page or a
    filter shows them first. Batches whose rows come out of step bring every row of the range again.
  - `ActivityTableTimingTests` hosts `ActivityView` itself under the toolbar's pickers, over 1,500 deleted clones and
    the last hour's 1,500 calls: opening, opening again, a search a key at a time, Show Agent Activity, the Other
    Machine… sheet's view, then Range All with a search that keeps nothing, which pages every clone into the picker,
    and a search a key at a time over that, each under the main thread's 250 ms. It also pages to the cap with a
    filter that keeps nothing, each row filtered once, and answers `auditMachines` over more than 100 files from the
    trail's index without reading a file ([ADR-0098](0098-persistent-audit-trail-with-hash-chains.md) point 10). On
    the development Mac with other builds running: the first page shown after 164 ms with the main thread late at
    most 47 ms, again after 174 ms and 90 ms, each key of the search within 9 ms and 2 ms, Show Agent Activity 60 ms
    and 49 ms, Other Machine…'s 1,503 machines 88 ms and 74 ms; Range All to the trail's start 963 ms with the main
    thread late at most 149 ms, the picker then at 1,504 choices, each search key within 68 ms and 47 ms;
    `auditMachines` over 6,123 records in 123 files in 15 ms; the 100,000 records to the cap in 7.1 s, 50,000 rows
    each read once, the main thread never late.
- Point 7's measure is amended on 2026-11-25. `ActivityTableTimingTests` bounds the main thread's own time while a ping
  waits for it, and no longer how late it answers, which also counts time it waits for a core other processes have.
  Own time is its CPU time and the time it waits on something else: a lock, a sleep, a poll, a page-in.
  Uninterruptible waits, page-ins among them, are reported apart. The suite's main thread runs at user-interactive
  QoS, as an app's main thread does; a command line process's runs at default QoS, which builds share. Each step and
  each tail call must still show within a second, counted less the time the main thread waited for a core meanwhile.
  `theProbeReadsEachWayTheMainThreadIsHeld` holds the main thread 300 ms by computing, by one sleep, by a lock another
  thread holds and by a 1 ms polling sleep: each must read 250 ms or more, and an idle main thread less. Before, in
  `make test` at load 7 to 19, the main thread answered 876 ms late in the tail and 695 ms in the open test; with
  12 busy loops besides other builds, up to 1.7 s late with at most 175 ms of CPU time.
- The open test makes a plain text field the focus in a window of its own before its steps, and reports what that
  cost. AppKit loads its text input frameworks at the first text field that takes the focus in a process, and a
  profile of Other Machine…'s first opening put most of its extra main-thread time there, as its search field took
  the focus. In the app, the first text field a person focuses in a session pays it, which can be this sheet's. Without
  that field, the first opening held the main thread 60 to 82 ms at load 4, 80 to 280 ms under 12 busy loops (two of
  five runs past 250 ms), and 196 to 518 ms with 7 GB swapped out; later openings over the same 1,503 machines held it
  30 to 152 ms. The field itself took 66 to 236 ms of CPU and waited 39 to 889 ms, mostly in uninterruptible waits.
- Over 15 runs with 12 busy loops besides other builds (load 31 to 95, 2.4 to 6.2 GB swapped out), every probe hold
  read 264 to 305 ms and the idle main thread none, Other Machine…'s first opening held the main thread 79 to 251 ms,
  and every change and tail call showed within a second less the main thread's waits for a core: at most 841 ms for
  a change (1,726 ms on the wall clock) and 650 ms for a tail call, with the latest shown 4,254 ms after its write.
  Three runs, at 2.8 to 4.5 GB swapped out, held it past 250 ms: Activity's first opening 282 and 444 ms (161 and
  199 ms of it uninterruptible), Other Machine…'s 251 ms (152 ms of waits, 25 ms uninterruptible) and the tail 831 ms
  (552 ms of CPU, 295 ms uninterruptible).

Tests: `ActivityModelTests`, `ActivityModelTests.rowsThatReplaceTheShownOnesMakeTheTableAgain`, `ActivityModelTests.theTailChangesTheTableOncePerInterval`, `ActivityModelTests.aPageLoadedWhileTheTailWaitsStays`, `ActivityModelTests.filtersTenThousandRowsWithinASecond`, `AgentActivityUITests.testTenThousandRowsChangeWithoutHoldingTheApp`, `ActivityTableTimingTests.tenThousandRowsChangeWithoutHoldingTheMainThread`, `ListingTableTests`, `ListingTableTests.reloadsAChangedRowPreparedOffScreen`, `ActivityModelTests.eachChangeShowsAListingThatSaysHowItDiffers`, `ActivityModelTests.aJoinedResultReloadsOnlyItsRow`, `ActivityModelTests.onlyTheNewestListingShows`, `ActivityModelTests.sortsByEachColumnAndKeepsTheTrailsOrderForTies`, `ActivityModelTests.otherMachinesComeNewestFirst`, `ActivityModelTests.filtersTenThousandRowsOffTheMainActor`, `AgentActivityUITests`, `AgentAppsModelTests`, `AgentsRemoteWordsTests`, `AgentsRemoteWordsTests.aRowSaysItsStateEachFilesWhenTheyDifferOrWhyItCantBeRead`, `AgentsRemoteWordsTests.anApplySaysWhatItDidAndWhatIsNext`, `PermissionsModelTests`, `PermissionsModelTests.savingSendsOnlyWhatChanged`, `PermissionsModelTests.aSaveChecksItsOwnReadWhileALaterOneWaits`, `PermissionsModelTests.theEditorStartsFromEachScopesOwnTime`, `PermissionsModelTests.theEditorOffersOnlyAgentsThatCanKeepAGrant`, `PermissionsModelTests.aCreatorRowShowsWhereItsAccessComesFrom`, `PermissionsModelTests.theMachinePickerKeepsOneMachinesRowsAndQuestions`, `PermissionsModelTests.followingReadsAgainUntilItsTaskEnds`, `PermissionsModelTests.aLaterFailedReadKeepsTheRowsAndSaysSo`, `PermissionsModelTests.theAccessLimitShowsBelowFull`, `PermissionsModelTests.theInspectorChangesTheAccessLimit`, `PermissionsModelTests.aChosenProgramIsAllowedByItsPath`, `ActivityModelTests.verifyingChecksTheWholeTrail`, `ActivityModelTests.aCheckWhoseSheetClosedIsForgotten`, `RecordingModelTests.treesBecomeAnOutlineByDepth`, `RecordingModelTests.everyStepHasItsDetails`, `AgentPermissionsUITests.testTheInspectorChangesTheAccessLimit`, `AgentPermissionsUITests.testChooseProgramAllowsAProgramThatHasNotAsked`, `AgentActivityUITests.testVerifyTrailChecksTheWholeTrail`, `AgentRecordingsUITests.testATreeTheAgentReadIsAnOutline`, `MachineSettingsModelTests.recordingsThatCannotBeReadSaySo`, `ActivityModelTests.navigationKeepsTheRangeAndClearsTheRest`, `ActivityModelTests.allSessionsKeepsTheOtherFilters`, `ActivityModelTests.otherMachineListsADeletedCloneWhateverTheRangeAndPages`, `ActivityModelTests.readsTheTrailsMachinesOnlyWhenAsked`, `ActivityModelTests.aFailedReadOfOtherMachinesSaysWhyAndIsTriedAgain`, `ActivityModelTests.aReadWhoseSheetClosedIsForgotten`, `ActivityModelTests.eachPageIsFilteredAlone`, `ActivityModelTests.aPageJoinsTheSortedRowsInTheirOrder`, `ActivityModelTests.aSearchKeyLeavesTheMachinePickerAsItIs`, `ActivityRowsTests`, `ActivityTableTimingTests.opensOverFifteenHundredTrailMachinesWithoutHoldingTheMainThread`, `ActivityTableTimingTests.auditMachinesOverManyFilesAnswersFromTheIndex`, `ActivityTableTimingTests.pagingToTheCapWithAFilterThatKeepsNothingIsLinear`, `ActivityTableTimingTests.theProbeReadsEachWayTheMainThreadIsHeld`, `AgentActivityUITests.testKeepsADeletedMachine`, `ActivityWordsTests`, `RecordingsModelTests.takesWhatNavigationAsks`, `PermissionsScreenshots`, `ActivityRecordingsScreenshots`, `AgentsRemoteScreenshots`, `AgentPermissionsUITests`, `AgentActivityUITests.testAllSessionsClearsTheSessionAlone`, `AgentActivityUITests.testNavigationKeepsTheRange`, `AgentRecordingsUITests`, `AgentRecordingsUITests.testShowsStepsScreensAndOutput`, `AgentRecordingsUITests.testShowInRecordingOpensTheCallsStep`, `AgentAppsUITests.testAnUnreadableAppIsNeitherFoundNorMissing`, `SettingsUITests.testAgentsHoldsTheApps`, `MachineSettingsUITests.testShowPermissionsForThisMachine`, `AuditReaderTests`, `AuditReaderTests.pagesTheNewestRecordsFirstAcrossFiles`, `AuditReaderTests.seeksInsteadOfRereading`, `AuditReaderTests.endsWithTheTrailsEndEvenWhenEmpty`, `AuditReaderTests.waitsForTheNextRecord`, `AuditReaderTests.skipsFilesBelowTheSeqsLowerBound`, `AuditReaderTests.keepsALineThatIsNoRecordWithinSince`, `AuditReaderTests.honoursTheByteBoundNewestFirst`, `AuditReaderTests.entersTheFileBeforeOneThatBeganWithinTheSecond`, `FileAuditStoreTests`, `FileAuditStoreTests.readsARangeFromAnOffset`, `FileAuditStoreTests.listsNamesWithoutOpeningFiles`, `FileAuditStoreTests.refusesALinkInTheFolder`, `AuditFileStartTests`, `RecordingTrajectoryTests`, `RecordingTrajectoryTests.readsOnlyTheRecordingsSpan`, `RecordingTrajectoryTests.findsALeasesOpenRecordBelowItsFirstCall`, `RecordingTrajectoryTests.buildsALeasesRecordingWhoseOpenRecordIsGone`, `AgentAccessTests`, `AgentAccessTests.aReplacingGrantTakesThePlaceOfTheClientsGrantsOnItsTarget`, `AgentAccessTests.aFailedWriteChangesNothing`, `AgentAccessTests.creatorAccessOfACloneIsWhatItMayDoOnTheOrigin`, `AgentGateTests.aReplacedGrantStopsTheNextCall`, `DaemonRequestAuditTests.recordsAReplacingGrant`, `ClaudeSearchTests`, `ClaudeSearchTests.findsClaudeInTheFoldersItsInstallersUse`, `ClaudeSearchTests.runsClaudeWithItsFolderOnPATHAndTheHome`, `ClaudeSearchTests.endsACommandPastItsTime`, `ClaudeSearchTests.endsACommandWhenCancelled`, `ClaudeSearchTests.endsOnceTheCommandEndsWhateverItStarted`, `ClaudeSearchTests.endsPastItsTimeWhateverTheCommandStarted`, `ClientRegistrarTests`, `ClientRegistrarTests.readsClaudeCodeWhereCLAUDE_CONFIG_DIRSays`, `ClientRegistrarTests.linesShowOnlyWhatDiffers`, `ClientListingTests.showsArgumentsThatNameNoProfile`, `ServerCommandTests`, `ClientErrorTests.namesNoOSMatesCommand`, `AccessibilityTests`, `AccessibilityTests.aTreeReadBackKeepsTheShapeOfACapture`, `AccessibilityTests.escapesEveryStringOfATree`, `RecordingsModelTests`, `RecordingModelTests`, `MachineSettingsModelTests`, `MachineSettingsModelTests.listsTheAgentsThatMayUseTheMachine`, `MachineSettingsModelTests.agentsPaneHoldsTheRecordingSetting`, `RecordingFileReaderTests`, `PNGScreenTests`, `AsciicastTextTests`, `AppLinkTests`, `AppLinkTests.activityAndRecordingsRoundTrip`, `AppLinkTests.refusesAQueryOnThem`, `AgentAppsUITests`, `AgentActivityUITests.testStaysQuietWhileOpen`, `AgentActivityUITests.testShowsAnAgentsCallsLive`, `MachineSettingsUITests.testAgentsPane`, `AppLinkUITests`, `IntegrationTests.Audit.pagesTheNewestRecordsFirst`, `IntegrationTests.Recording.readsWhatTheAppReads`, `IntegrationTests.AgentSafety.aReplacingAllowTakesThePlaceOfTheGrants`, `CredentialsModelTests`,
`CredentialWordsTests`, `CredentialsScreenshots`, `AgentCredentialsUITests`.
