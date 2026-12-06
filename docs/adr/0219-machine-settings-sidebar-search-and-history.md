---
status: accepted
date: 2026-12-03
---

# ADR-0219: Machine Settings has the Settings window's sidebar, search and history, over an index of what each machine shows

## Context

- Machine Settings, one window per machine ([ADR-0079](0079-snapshots-and-machine-settings.md) point 8), was a
  `TabView` in `.sidebarAdaptable` in a `WindowGroup(for: VirtualMachineID.self)` scene, 760 by 520 at first and at
  least 640 by 440, titled "<machine> Settings" with the pane under it. On the running build at `281dd09e`, captured
  with `screencapture -o -l` and read from the accessibility tree: a 52-point toolbar holding the `TabView`'s Hide
  Sidebar button, the title and subtitle after it, the sidebar 171.5 points wide, minimize and full screen on. A
  headless machine's Display pane showed only "No Display".
- [ADR-0217](0217-settings-sidebar-and-search.md) and [ADR-0218](0218-settings-window-toolbar-and-history.md) gave the
  app's Settings a `NavigationSplitView` with a search over single settings, Back and Forward over a history, and a
  sidebar that always shows. ADR-0218 point 5 left Machine Settings' toggle in its toolbar and out of the View menu.
- The decisions of 2026-12-03: Machine Settings gets the same structure: a sidebar of plain SF Symbol rows, no
  sidebar toggle, Back and Forward, the title leading, and a search over its pane names and its single settings that
  opens the pane and brings the setting into view. Each window searches what it holds. Panes may be regrouped if that
  is clearer. Public API only, and the Settings window's pieces are shared, not copied.
- A spike `WindowGroup(for:)` window with the Settings window's content got the same unified toolbar and frames as
  the `Window` scene in ADR-0218. With the pane as the title, two machines' windows were both "Power"; with the
  machine's name as the title and the pane as the subtitle, each names its machine.
- An audit spike drawn as `SettingsIndexTests` draws: a `Picker` and a `TextField` in a grouped `Form` report as
  labeled rows, and the toggles in the rows of a `List` inside a form section reach the root with the section's entry,
  so two shared folders give one entry two Read Only toggles.
- What a machine shows depends on the machine: its engine and system (`VirtualMachineEngineKind.capabilities(for:)`),
  its display, its sound settings, its egress policy, whether it is temporary, a template or an agent sandbox, and the
  screen its window is on.

## Decision

1. **The window.** `MachineSettingsView` draws the shared `SettingsSplitView`: the panes the machine shows in a
   220-point sidebar `List` in one header-less `Section`, `.searchable(placement: .sidebar)`,
   `.toolbar(removing: .sidebarToggle)` before the outermost column width, Back and Forward in
   `ToolbarItem(placement: .navigation)`, and the pane's grouped `Form` in `SettingsPaneScroller`. While osmatesd
   doesn't answer after a load, the notice sits above the pane and the pane is disabled. Before the first load the
   window shows "Loading Settings" or "OSMates Isn't Running" at the same width; a failed change shows "The setting did
   not change." as before.
2. **Title.** "<machine> Settings" is the title and the pane's name the subtitle, both leading after Back and Forward.
   The title names the machine to the Window menu, Mission Control and VoiceOver, since several machines' windows can
   be open.
3. **Panes.** The eleven stay, in their order, names, symbols and raw values: Hardware, Storage, Display, Sound, Power,
   Network, Sharing, Devices, USB, Snapshots, Agents. A pane shows when the machine has what it holds
   (`MachineSettingsPane.isShown(by:)`): Display a machine with a display, Sound one with sound, Devices one with a
   camera or a security key, the others every machine. A headless machine loses Display and its "No Display" view.
4. **The index.** `MachineSettingsItem` has 41 entries, each a row or a section, with its pane, a title and keywords in
   `OSMatesInterface`'s String Catalog. A row whose label is the entry's title takes it from `title`.
   - `isShown(by:screen:)` says whether the pane draws the entry for this machine, from the model's properties the
     pane's `if`s read: Rosetta and Secure Boot on Apple Virtualization's Linux, Processor Name on the engine, Firmware
     on a Windows machine that is neither temporary nor a template, the presets and Allowed Destinations under Allowed
     Destinations Only, HDR where the screen shows it or while it is on, and so on.
   - Allowed Destinations names the destinations table, which has no label. Each preset is also found by the hosts its
     switch lists (`EgressPreset.summary`).
   - Members: Connection's Name row, Start at Login's Register row, the Recordings row, the camera's Status, Storage's
     System Volume, and the USB pane's notice, Remembered and failure sections. The USB pane's loading and unavailable
     states carry the entry, so it is laid out in every state.
   - Not entries: Sound's Status, FreeBSD's clipboard line, Hardware's Shut Down. None is a control.
5. **The search.** As ADR-0217 points 5 and 6, over the entries the machine shows in the panes it shows: "rosetta"
   finds Rosetta on a Linux machine on Apple Virtualization and nothing on Windows, and "github" finds Network Access,
   and the GitHub preset too once the allowlist is on. Selecting a result opens its pane and brings the setting into
   view; Return, a double-click, or Return in the field for the first result also move the focus to a row's control.
   Escape clears the field and ⌘F focuses it.
6. **Shared code.** In `OSMatesInterface/Settings`:
   - `SettingsIndexPane` and `SettingsIndexEntry`, which `SettingsPane`, `SettingsItem`, `MachineSettingsPane` and
     `MachineSettingsItem` conform to, and `SettingsEntryKind`.
   - `SettingsSearch`, `SettingsResults`, `SettingsSidebarRow` and `SettingsSidebarNavigation` are generic over the
     entry. `SettingsNavigation` and `MachineSettingsNavigation` are typealiases. The app's `windowID`,
     `init(defaults:)`, `show(_:with:)`, `showAccount(signingIn:with:)` and `selectAccount(signingIn:)` are in an
     extension where the entry is `SettingsItem`, and the machine's initializer and requests in one where it is
     `MachineSettingsItem`. `settle(on:)` changes the pane without a step.
   - `SettingsSplitView`, `SettingsSidebar`, `SettingsHistoryButtons` and `SettingsPaneScroller` are generic over the
     entry and take a prefix for their identifiers. Settings passes no subtitle and keeps its pane title.
   - The marks: each index's `.settingsItem(_:)` and `.settingsItem(member:)` take its cases and call one generic
     `settingsEntry`. The environment and the focus bindings carry `AnyHashable`, since one `EnvironmentValues` entry
     can't be generic; the preference key is generic.
   - `.settingsRecords()` marks rows that repeat one control per record, as each share's Read Only. Their toggles need
     an entry, and don't count against one toggle per entry.
   - `SettingsWindowSize` and `settingsWindowFrame()`, the width, height and window buttons, serve both windows.
   Each window keeps its own `switch` over its panes, its title and what it reads to know its panes.
7. **Navigation.** Each window has its own `MachineSettingsNavigation`, `@State` in the app's `MachineSettingsWindow`,
   made with the machine, the pane a request asked for and `MachineSettingsMemory`: a request's pane, else the one the
   machine's window last showed, else Hardware. Each pane shown is remembered per machine, as before; a deleted
   machine's goes.
   - `.onChange(of: requests.panes)` asks the navigation for the pane, a step as in ADR-0218 point 6. A request for
     the pane shown is no step.
   - A link or a request for a pane the machine doesn't show asks for Hardware, a step like any other.
   - The memory, Back or Forward landing on a pane the machine doesn't show opens Hardware in its place, with no
     step, and a step beside it to Hardware goes, since it would change nothing.
   - The history starts when the split view appears, so a request before the first load leaves no step; a reload
     after osmatesd comes back keeps it.
   - The window publishes `find` and `settingsHistory` as focused scene values, so ⌘F and View > Back ⌘[ and Forward
     ⌘] reach the Machine Settings window in front. It publishes no `sidebarVisibility`, so View > Show Sidebar is
     disabled while it is in front.
   - The app's `SettingsNavigation` stays in the window's environment for Account Settings… in the panes' footers;
     the machine's navigation is another type, so the two never meet.
   - `MachineSettingsModel` holds the machine's settings and no pane: `pane`, its `requestedPane` and `memory`
     parameters and its fallback from Sound are gone.
8. **Links.** No new link or parameter; `MachineSettingsPane`, `AppLink` and `WindowRequests` stay as they are.

   | Link or request | Lands on |
   | --- | --- |
   | `osmates://machine/<id>/settings` | the remembered pane, else Hardware; an open window comes forward with no step |
   | `?pane=<raw value>` | that pane; to an open window, a step Back returns from |
   | `?pane=sound`, `devices` or `display` for a machine without it | Hardware; to an open window on another pane, a step |
   | an unknown value | dropped by `AppLink`, as before |
   | Edit Allowed Destinations…, USB Settings…, Automatic Snapshots…, Open Machine Settings… | Network, USB, Snapshots, Agents |

9. **Size.** `SettingsWindowSize`: 780 points wide, opening 600 tall and at least 440, with
   `.windowResizability(.contentSize)` and `.defaultSize(SettingsWindowSize.ideal)` on the scene. Minimize and full
   screen are off; zoom stays on with a resizable height, as ADR-0218 point 3 found. A restored window opens at its
   machine's remembered pane with an empty history and query.
10. **Identifiers.** `machineSettings.sidebar`, `machineSettings.pane.<raw value>`,
    `machineSettings.result.<raw value>`, `machineSettings.noResults`, `machineSettings.back` and
    `machineSettings.forward`, so `settings.sidebar` finds only the app's Settings. The panes' controls keep their
    `settings.*` identifiers.
11. **Tests.** `MachineSettingsFixtures` makes Linux on Apple Virtualization stopped, running and suspended, with
    sound, headless and under an allowlist with two shares; Linux on the engine with its camera, HDR and two displays;
    Windows with a credential granted; macOS; FreeBSD; a temporary machine, a template and an agent sandbox; nested
    virtualization offered and on where the Mac lacks it; USB devices given and remembered; a Free Mac, a managed Mac
    and a missing login item. `MachineSettingsIndexTests` draws every pane each state shows at 560 points under the
    audit styles from `SettingsIndexAudit.swift`:
    - the entries a pane reports equal those `isShown(by:screen:)` shows for it;
    - a toggle, picker, text field or labeled row outside an entry fails, and so does an entry over two toggles,
      records aside;
    - a pane the machine doesn't show shows no entry, and a shown pane shows one at least;
    - across all states the entries reported are all 41.

    `MachineSettingsSearchTests` and `MachineSettingsNavigationTests` hold the search's and the navigation's rules.
    `MachineSettingsWindowScreenshots` draws the window's content through `LibraryShots`, and checks that "awake" and
    Return open Power with its switch laid out and brought into view; the per-pane suites draw each pane alone at 560
    points and its form's height.
12. **Checks.** The toolbar, the title and subtitle, the search field's place, the window buttons and the menus are
    checked on the running app, as ADR-0218 point 9 says, opening the window with
    `open -a <app> osmates://machine/<id>/settings?pane=<raw value>`. The panes load only from an osmatesd of the app's
    own build ([ADR-0093](0093-daemon-updates-restore-running-machines.md)); another build's answers that it is another
    build, and the window says OSMates isn't running. So the check registers the app's own osmatesd first, as
    [Troubleshooting](../development/troubleshooting.md#the-daemon-runs-another-copy) says, and the one it replaced
    again after.

## Consequences

- Measured on the running app on 2026-12-03 with its own osmatesd, a Linux machine with a display and a headless one,
  points from the window's top-left, S being the sidebar's width (220), against the Settings window of ADR-0218:

  | What | Machine Settings | Settings |
  | --- | --- | --- |
  | Toolbar | one row, 52 points, full width | the same |
  | Back and Forward | one 73 × 36 group at S + 8, y 8, segments 36 and 37 wide | the same |
  | Title | "<machine> Settings" and the pane under it, from S + 85, 52 tall | the pane, from S + 85 |
  | Search field | x 10, y 61, S − 20 by 28 | the same |
  | Sidebar list | from y 98, its divider fixed at 220 | the same |
  | Pane | from y 52 | the same |
  | Window buttons | minimize dimmed, zoom on, no full screen | the same |
  | View menu | Back ⌘[ and Forward ⌘] after a step; Show Sidebar ⌃⌘S and Enter Full Screen disabled | the same |
  | Window menu | "<machine> Settings (<pane>)" | not listed |

  With the query set and the result selected through the accessibility API, "awake" lists Power > Keep This Mac Awake
  While It Runs, and selecting it opens Power with the switch in view; "forwards" from Network's top scrolls the form
  until Port Forwards, below the fold before, is in view. A headless machine's sidebar has no Display, and
  `?pane=display` opens it at Hardware.
- A person finds a machine's setting by its words, as in Settings, and goes back with Back or ⌘[.
- A new setting in Machine Settings needs an entry, its mark and its predicate, or `MachineSettingsIndexTests` fails;
  a new kind of machine needs a fixture.
- Machine Settings is 780 points wide and keeps that width. A machine's first window opens 600 tall; a window whose
  height macOS saved before keeps that height, from 440 up.
- Minimize and full screen are off in Machine Settings.
- A headless machine has no Display pane, and a link to it opens Hardware.
- ⌘F, ⌘[ and ⌘] work in Machine Settings, and View > Show Sidebar is disabled there.
- UI tests find Machine Settings' rows by name in its sidebar outline, as before; they run with approval.

## Alternatives

- USB in Devices, since the camera and the security key are USB devices too: Devices would show for every machine,
  but `?pane=usb` would have to land on Devices with its USB section in view, which a pane-only `AppLink` can't carry
  without a new parameter, and search finds "usb" and "camera" wherever they are.
- Snapshots in Storage, Sound in Devices: nothing gained once search exists, and the guide and Automatic Snapshots…
  name the panes as they are.
- The pane as the title, as in Settings: two machines' windows on one pane share a title.
- A setting parameter on the link: no caller needs a setting below the fold, and the entries would move to
  `OSMatesDomain`.
- Display kept with "No Display": the search would have a pane it finds nothing in.
- A copy of Settings' pieces for Machine Settings: two copies drift.
- The `TabView` in `.sidebarAdaptable`: its rows are its tabs, so results can't replace them, its search is a tab of
  its own, and it answers View > Hide Sidebar (ADR-0218).

## Amendments

- Point 1 is amended on 2026-12-05 by [ADR-0232](0232-shared-service-report-and-creation-words.md): before the first
  load the window shows "Background Service Isn't Responding" in place of "OSMates Isn't Running", and the notice above
  a pane says the background service isn't responding.
- Points 3, 4, 7, 8 and 11 are amended by [ADR-0235](0235-machine-names-and-host-names.md) on 2026-12-05: Machine
  Settings has a General pane first, with Name and Host Name, every machine shows it, and it is the pane a first window
  opens and the one a link to a pane the machine doesn't show lands on; the index has 43 entries.
- Point 11 is amended on 2026-12-06 with [ADR-0047](0047-library-window-and-machine-creator.md) point 2:
  `MachineSettingsWindowScreenshots`, `LibraryShots` and the per-pane suites are removed with every screenshot suite.
  `MachineSettingsNavigationTests` checks that "awake" and Return open Power with its switch laid out and brought into
  view, in the window's content that `SettingsWindowHost` hosts.
