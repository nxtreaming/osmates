---
status: accepted
date: 2026-12-03
---

# ADR-0217: Settings is a sidebar of eight panes with a search that finds single settings, and a test keeps its index in step with the panes

## Context

- Settings was a `TabView` of seven toolbar tabs, General, Account, Agents, Command Line, Remote, Updates and
  Privacy, at least 480 points wide ([ADR-0155](0155-library-window-and-shared-engine.md) point 17). General held the
  menu bar extra, a machine's Quit, Backups, Downloaded Images, the notifications notice and the background service.
- The decisions of 2026-12-03: Settings gets sidebar navigation, as Xcode's and System Settings' on macOS 27, with
  plain SF Symbols; a search field atop the sidebar finds panes and single settings and brings the setting into view;
  panes may be split, merged, renamed or reordered; public API only.
- The Human Interface Guidelines: search at the top of a sidebar filters its navigation and exposes settings several
  levels deep, as System Settings does; a sidebar has at most two levels and View > Show Sidebar and Hide Sidebar; a
  settings window opens with ⌘,, names the pane in its title, restores the last pane and dims minimize and zoom.
- SwiftUI on macOS 27: `searchable(text:placement: .sidebar)` puts the field atop a `NavigationSplitView`'s sidebar
  and falls back to automatic placement elsewhere. A `TabView` with `.sidebarAdaptable` builds its sidebar from its
  tabs and searches in a Search tab (`TabRole.search`). A Settings scene's window uses the `contentSize` resizability,
  and `defaultSize` applies to it.
- Drawn off screen on macOS 27:
  - `ScrollViewReader.scrollTo` brings a grouped `Form`'s row or section into view by its id, also on first
    appearance; `scrollPosition(id:)` does nothing on a grouped form;
  - an id under a branch of a modifier's body (`if` and `else`) is not found by `scrollTo`;
  - a preference set on rows reaches the root for every row, those out of view too;
  - an audit `ToggleStyle` and `LabeledContentStyle` see every toggle, picker, value row and row with a button;
  - the accessibility tree of a hosting view off screen is empty without an accessibility client;
  - `navigationSplitViewColumnWidth` counts only as the sidebar's outermost modifier;
  - a constant `.all` column visibility doesn't stop View > Hide Sidebar.
- No public API draws the highlight System Settings puts on a found setting. SwiftUI's only such type,
  `ListRowBackgroundHighlightTraitKey`, is internal; AppKit's find indicator is for text.

## Decision

1. **The scene.** The `Settings` scene stays, with the App menu's Settings…, ⌘, and `openSettings`. Its content is
   `SettingsWindowView` in `OSMatesInterface`, a `NavigationSplitView`. The app hands it the service's buttons, the
   terms and privacy links, and whether macOS turned notifications off.
2. **Panes.** One flat sidebar list of `Label`s with plain SF Symbols, in this order:

   | Pane | Symbol | Holds |
   | --- | --- | --- |
   | General | `gearshape` | Menu Bar, Machines (a machine's Quit), the notifications notice, Background Service |
   | Account | `person.crop.circle` | as before |
   | Agents | `person.badge.key` | as before |
   | Command Line | `terminal` | as before |
   | Remote | `network` | as before |
   | Storage | `internaldrive` | Backups and Downloaded Images, from General |
   | Updates | `arrow.down.circle` | as before |
   | Privacy | `hand.raised` | as before |

   - General keeps how OSMates runs on this Mac; Storage holds where machines' data goes, as System Settings keeps
     storage apart and the guide's volumes page already explains both.
   - Remote keeps MCP over HTTP and Tokens, where `osmates remote`, the `allowRemote*` managed keys and
     [ADR-0150](0150-local-mcp-over-authenticated-http.md) file them.
   - Command Line keeps its name, which `ShellPathEditor` writes into people's shell files.
   - No group headers: eight rows fit, and the guidelines ask for at most two levels.
3. **The window.** 780 points wide, a 220-point sidebar beside the grouped form's 560, at least 440 tall, opening at
   780 by 600 (`SettingsWindowSize`), under the scene's default `contentSize` resizability. Minimize and full screen
   are off (`windowMinimizeBehavior`, `windowFullScreenBehavior`), and the title is the pane's name
   (`navigationTitle`). The sidebar toggle and View > Hide Sidebar stay: no public API keeps the sidebar open, and the
   guidelines ask for more than one way to bring it back. The toolbar holds the title alone.
4. **The index.** `SettingsItem` has 28 entries, each a row or a section, with its pane, a title and keywords, all
   in the String Catalog.
   - A title is the label the pane shows, but for Agent Apps, whose sections have no label of their own, and Add to the
     PATH, whose label names a folder found at run time. Panes take their labels from the entries.
   - Agent Apps also matches the names of the apps `osmates mcp install` knows, read from `AgentAppsModel`.
   - Every form section is inside an entry. A section whose rows are separate settings, as Updates' three switches
     and Privacy's two, has an entry per row. The notifications notice has none: it names a system setting, and
     OSMates has no notification setting.
   - The Account section's entry is `signIn`, since `account` names the pane.
5. **The search.** `.searchable(text:placement: .sidebar, prompt: "Search")` on the sidebar's list.
   - Each word of the query begins a word of the entry's title, its keywords or its pane's title, ignoring case and
     diacritics in the current locale. A pane's name alone lists every entry of the pane; another word narrows it.
   - Results replace the panes while the field has text, live as people type, under their panes' names; panes and
     entries keep their order. With none, `ContentUnavailableView.search(text:)` covers the sidebar.
   - Escape clears the field and shows the panes, the current one selected. ⌘F shows a hidden sidebar and focuses the
     field (`FindAction`, as the library and Acknowledgments).
6. **Bringing a setting into view.** Selecting a result, by click or arrow keys, opens its pane; the pane's
   `SettingsPaneScroller` calls `scrollTo(_:anchor: .center)` once the entry's row is laid out, animated unless Reduce
   Motion is on, since a pane may first show a spinner and a section may come with a later state. The keyboard focus
   stays in the sidebar, and the result stays selected.
   - Return or a double-click on a result (`contextMenu(forSelectionType:primaryAction:)`), and Return in the field
     for the first result, also move the focus to a row's control: the keyboard focus through `FocusState`, which
     lands only with keyboard navigation on, and VoiceOver's through `AccessibilityFocusState`. A section only comes
     into view.
   - Nothing is drawn as a highlight.
7. **Marks and the index test.** `.settingsItem(_:)` gives a row or a section its id, its entry in the environment
   and in a preference, and the pane's focus bindings, with the id outside the focus modifier.
   `.settingsItem(member:)` gives a further section of an entry only the environment. `SettingsIndexTests` draws each
   pane in every state of its screenshot fixtures at full height under audit styles:
   - the entries reported over a pane's states must equal the pane's index, so an entry with no setting fails;
   - a toggle, picker or labeled row outside an entry fails, so a setting with no entry fails;
   - no entry may cover more than one toggle.
8. **Navigation.** `SettingsNavigation`, `@MainActor` and `@Observable` in `OSMatesInterface`, is owned by the app
   and in the environment of the library, Machine Settings and Settings, as `LibraryNavigation` is.
   - It holds the pane, kept in the `SettingsPane` default, so the last pane comes back and `-SettingsPane <raw value>`
     still picks one; one that is gone opens General. It also holds the query, the chosen result, the target and the
     focus target.
   - `show(_:with:)` takes a pane or an entry and the environment's `openSettings`, clears the search, sets the target
     and opens Settings. Connect an Agent… shows Agent Apps, the Overview's Turn On… shows ssh by Name, and Account
     Settings… the Account pane. `osmates://account` opens the Account pane and `osmates://account/sign-in` brings its
     Account section into view before the sign-in starts (`showAccount(signingIn:with:)`).
   - No new link: nothing outside the app needs another setting. Machine Settings' `?pane=` is another window.

## Consequences

- A person finds a setting by its words without knowing its pane, and a link can open Settings at a setting.
- A new setting needs an index entry and an existing one's removal needs its entry gone, or the index test fails.
- Settings is 780 points wide where it was 560, and taller panes scroll.
- The guide names a pane "in the sidebar", and Backups and Downloaded Images are under Storage.
- The UI tests click sidebar rows; they run with approval.
- Not seen on a running build, since the harness draws content only: the title and the sidebar toggle in the toolbar,
  the dimmed window buttons, the first size under `defaultSize` and restoration.
- The search covers this window. Machine Settings' settings of one machine, such as Keep This Mac Awake, are not in
  it.

## Alternatives

- `TabView` with `.sidebarAdaptable`, as Machine Settings has: its sidebar rows are its tabs, so results can't replace
  them, its search is a Search tab, and sidebar placement on it falls back to the toolbar.
- A `Window` scene: it drops the App menu's Settings…, ⌘, and `openSettings`.
- `scrollPosition(id:)`: it does nothing on a grouped form.
- The accessibility tree as the index test's source: it is empty off screen.
- MCP over HTTP and Tokens in a pane of their own: it splits the words the command line, the managed keys and
  ADR-0150 share.
- A drawn highlight on the found setting: custom chrome, and no public API matches System Settings'.

## Amendments

- [ADR-0218](0218-settings-window-toolbar-and-history.md), 2026-12-03, after a look at a running build:
  - Point 1: Settings is a `Window` scene, since the `Settings` scene's window keeps its toolbar in a row of its own
    under a centered title. `SettingsCommands` gives Settings… ⌘,, and `openWindow` takes the place of
    `openSettings`.
  - Point 3: the toolbar holds Back and Forward and the title leading after them. The sidebar has no toggle and View
    has no command that hides it. The window grows taller from 440, which the `Settings` scene's window never did, and
    keeps zoom on.
  - Point 5: ⌘F focuses the field; no sidebar is hidden to show again. The panes sit in a section without a header,
    since a sidebar list whose rows turn into sections shows those sections collapsed, and the first results showed
    only their panes' names.
  - Point 8: `show(_:with:)` takes `openWindow`, and a change of pane is a step Back and Forward walk.
  - The `Window` scene alternative is taken: Settings…, ⌘, and opening Settings from a view all have public
    replacements.
- [ADR-0219](0219-machine-settings-sidebar-search-and-history.md), 2026-12-03:
  - Points 4 to 8: the index, the search, the sidebar, the scroller, the marks and the navigation are generic over a
    window's index, which Machine Settings shares. Each index's `.settingsItem(_:)` takes its cases; the environment
    and the focus carry `AnyHashable`. `.settingsRecords()` marks a row that repeats a toggle per record, which the
    index test doesn't count against one toggle per entry.
  - The last consequence: Machine Settings searches the settings of its machine in its own window, Keep This Mac Awake
    among them.
- Point 7 is amended on 2026-12-06 with [ADR-0047](0047-library-window-and-machine-creator.md) point 2: the screenshot
  suites are removed, and `SettingsIndexTests` lays out each pane in every state of the fixtures in
  `OSMatesInterfaceTests/Fixtures`.
