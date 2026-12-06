---
status: accepted
date: 2026-12-03
---

# ADR-0218: Settings opens in a window of its own with one toolbar, Back and Forward over a history of the panes shown, and a sidebar that always shows

## Context

- [ADR-0217](0217-settings-sidebar-and-search.md) put Settings in a `NavigationSplitView` inside SwiftUI's `Settings`
  scene and noted that nobody had seen its toolbar on a running build: the screenshot harness draws content only.
- The review of 2026-12-03 on a running build found the toolbar broken: the sidebar toggle alone in a row under the
  traffic lights, the search field a row lower, the title centered, and an empty band above the pane. Settings has to
  look like System Settings: Back and Forward in the toolbar, no sidebar toggle, public API only, no custom chrome.
- Measured on real windows on macOS 27.0.1 with `screencapture -o -l`, `CGWindowListCopyWindowInfo` and the
  accessibility tree, points from the window's top-left:
  - The `Settings` scene makes its window with `NSWindow.ToolbarStyle.preference`, the style for a row of pane tabs: a
    32-point title bar with the title centered, then a 56-point toolbar row with its items centered. The toggle sat
    alone in that row, the search field below it at y 97, and the pane started at y 88.
  - Nothing applied to a `Settings` scene changes that. `.windowToolbarStyle(.unified)` and `.unifiedCompact` are
    ignored. `.toolbarTitleDisplayMode(.inline)` and `.toolbarRole(.editor)` change nothing.
    `.toolbar(removing: .sidebarToggle)` removes the row and leaves nowhere for Back and Forward; adding them brings
    the row back, with small 52 × 24 segments centered under a centered title.
  - A `Window` scene with the same content gets the unified 52-point toolbar, and matches System Settings point for
    point relative to the sidebar's edge.
  - The `Settings` scene's window could not be resized at all, though ADR-0217 point 3 says it is at least 440 tall.
- System Settings on macOS 27 is a SwiftUI `NavigationSplitView` in a regular window. Its sidebar is fixed at 232
  points, with no toggle and no View > Show Sidebar. Back and Forward are one 73 × 36 capsule at the pane's leading
  edge, the pane's title leads after it, and the search field sits under the traffic lights at y 61. View starts with
  Back ⌘[ and Forward ⌘]. Its zoom button is on, minimize too.
- No SwiftUI, AppKit or system API keeps a back and forward history of a split view's selection.
  `NavigationControlGroupStyle` is documented as the style for back and forward buttons, and
  `ToolbarItem(placement: .navigation)` puts its item at the pane's leading edge ahead of the inline title.
- The Human Interface Guidelines, Toolbars, macOS: make every toolbar item available as a command in the menu bar.
  Settings, macOS: dim a settings window's minimize and maximize buttons, since ⌘, opens it quickly and it fits its
  pane.
- `SidebarCommands()`, which the library scene added, puts View > Hide Sidebar ⌃⌘S in every window. The Settings
  window answers it and hides its sidebar, also with `.toolbar(removing: .sidebarToggle)` and with the column
  visibility bound to a constant `.all`, which still reads `.all` while the sidebar is hidden.

## Decision

1. **The scene.** Settings is `Window("Settings", id: SettingsNavigation.windowID)`, `"settings"`, with
   `.windowResizability(.contentSize)`, `.defaultSize(SettingsWindowSize.ideal)`, `.defaultPosition(.center)`,
   `.defaultLaunchBehavior(.suppressed)`, `.restorationBehavior(.disabled)`, `.handlesExternalEvents(matching: [])` and
   `.commandsRemoved()`, so it opens only when asked, comes back at no launch, opens for no link and stays out of the
   Window menu. The default toolbar style is the unified one; no `.windowToolbarStyle`.
2. **What the `Settings` scene gave.** `SettingsCommands` in the app puts Settings… ⌘, in the App menu with
   `CommandGroup(replacing: .appSettings)` and `openWindow(id:)`. `SettingsNavigation.show(_:with:)` and
   `showAccount(signingIn:with:)` take the environment's `openWindow` where they took `openSettings`.
3. **The window.** 780 points wide, a 220-point sidebar beside the 560-point form, opening at 780 by 600 and taller
   from 440 (`SettingsWindowSize`). Minimize and full screen are off. Zoom stays on: SwiftUI dims it only with
   `.windowResizeBehavior(.disabled)`, which also fixes the height, and System Settings keeps it on too.
4. **The toolbar.** One unified row. `ToolbarItem(placement: .navigation)` on the pane holds a `ControlGroup` of Back
   (`chevron.backward`) and Forward (`chevron.forward`) in `.controlGroupStyle(.navigation)`, each disabled when it has
   nowhere to go, and the pane's `navigationTitle` leads after it. The sidebar has
   `.toolbar(removing: .sidebarToggle)` before `.navigationSplitViewColumnWidth`, which stays outermost. The search
   field, `.searchable(placement: .sidebar)`, sits under the traffic lights, and the pane starts right under the
   toolbar.
5. **The sidebar always shows.** No toggle, and no command reaches it. The library scene drops `SidebarCommands()`,
   whose Hide Sidebar reaches the split view of whichever window is in front. View > Show Sidebar and Hide Sidebar ⌃⌘S
   in `LibraryCommands` toggle the column visibility the window in front publishes as
   `FocusedValues.sidebarVisibility`: the library and Acknowledgments publish theirs, Settings none, so the item is
   disabled while Settings is in front. Machine Settings' sidebar is a `TabView` in `.sidebarAdaptable`, whose
   visibility SwiftUI does not expose, so it keeps its toolbar button without a menu item. ⌘F only focuses the search
   field.
6. **The history.** `SettingsNavigation` keeps the place shown and the places before and after it, each a
   `SettingsSidebarRow`, a pane or a setting.
   - A step is a change of pane: a pane chosen in the sidebar, a result in another pane, or a request from another
     window or a link.
   - A result in the pane shown, as arrows through one pane's results, takes the current place and adds no step.
   - A new step clears Forward.
   - Back and Forward record nothing. A pane comes back without the search. A setting comes back into view, still
     selected among the results while the search shows.
   - The history lives in memory and starts when the window opens: its `onAppear` calls `clearHistory()`, so the pane
     a request chose before the window showed leaves no step.
   - `canGoBack`, `canGoForward`, `goBack()` and `goForward()` drive the toolbar.
7. **The View menu.** `SettingsCommands` puts Back ⌘[ and Forward ⌘], then a separator, at the top of View with
   `CommandGroup(before: .toolbar)`. In `before: .sidebar`, the placement of the library's Overview and Snapshots, they
   came after those on the running app, though `SettingsCommands` comes first. They read
   `FocusedValues.settingsHistory`, two closures the window publishes, each nil when there is nowhere to go, so both
   are disabled unless Settings is in front.
8. **The search's first results.** The panes sit in a `Section` without a header. A sidebar list whose rows turn into
   sections shows those sections collapsed, so the first query showed only its panes' names and no result; seen on
   the running window and in a spike, also with `Section(isExpanded:)` bound to true.
9. **Checks.** The harness draws the window's content as before. The toolbar, the search field's place, the window
   buttons and the menus are checked on the running app: `open -a <app> osmates://account`, naming the build, since
   `open` alone hands the link to the copy Launch Services picks, `screencapture -o -l` of the window the app's process
   owns, and the accessibility tree. A Debug app takes `-TestAppearance dark` for those checks in Dark, since
   `-AppleInterfaceStyle Dark` no longer changes an app's appearance on macOS 27.
10. **Links.** An open Settings window prefers `osmates://account` and `osmates://account/sign-in` with
    `.handlesExternalEvents(preferring:allowing:)` on its content, as an open Machine Settings window prefers its own
    ([ADR-0079](0079-snapshots-and-machine-settings.md) point 5), so SwiftUI hands them to it and it comes forward at
    Account. The app's `SettingsView` and the library share `SettingsNavigation.open(_:account:with:)`, which also
    starts a sign-in. With Settings closed, the library window takes the link, opens Settings and ends in front of it:
    it allows every `osmates` link, which `handlesExternalEvents(matching:)` on the Settings scene does not change.

## Consequences

- Measured on the running app against System Settings, S being the sidebar's width (220 here, 232 there):

  | What | Settings | System Settings |
  | --- | --- | --- |
  | Toolbar | one row, 52 points, full width | the same |
  | Back and Forward | one 73 × 36 group at S + 8, y 8, segments 36 and 37 wide | the same |
  | Title | leading from S + 85, 52 tall | the same |
  | Search field | x 10, y 61, S − 20 by 28 | the same |
  | Sidebar list | from y 98, its divider fixed | the same |
  | Pane | from y 52 | the same |
  | Window buttons | minimize dimmed, zoom on | minimize and zoom on |

- A person goes back to the pane, or the setting, seen before with Back or ⌘[, after a link or a request from another
  window too.
- View > Show Sidebar ⌃⌘S reaches the library and Acknowledgments. Machine Settings loses it from the View menu and
  keeps its sidebar button in the toolbar.
- Settings grows taller; its width stays.
- The split view's saved sizes move to the new window's name, so what the old window saved is not read.
- UI tests open Settings with ⌘, and find its window by its sidebar, as before.
- With Settings open, `osmates://account` brings it forward at Account, a step Back returns from. With Settings
  closed, the library window ends in front of the Settings window it opens, as with the `Settings` scene.

## Alternatives

- `.windowToolbarStyle(.unified)` or `.unifiedCompact` on the `Settings` scene: ignored.
- The `Settings` scene without the toggle: no toolbar row left for Back and Forward. With them: small segments
  centered under a centered title.
- `.toolbarTitleDisplayMode(.inline)` or `.toolbarRole(.editor)`: no change.
- `SidebarCommands()` kept: View > Hide Sidebar hides Settings' sidebar with nothing on screen to show it again.
- A constant `.all` column visibility to keep the sidebar: it hides anyway.
- `.windowResizeBehavior(.disabled)` to dim zoom: the window takes one height again.
- A `NavigationStack` in the pane for Back: it pops a stack inside one column, not the sidebar's selection.
- Changing the window through AppKit, or drawing the toolbar: custom chrome, against
  [ADR-0002](0002-public-apis-only.md).

## Amendments

- [ADR-0219](0219-machine-settings-sidebar-search-and-history.md), 2026-12-03: point 5 and its consequence. Machine
  Settings has the same split view, without a sidebar toggle. It publishes no `sidebarVisibility`, so View > Show
  Sidebar is disabled while it is in front, and it publishes `settingsHistory` and `find`, so View > Back ⌘[, Forward
  ⌘] and ⌘F reach it.
- Point 9 is amended on 2026-12-06 with [ADR-0047](0047-library-window-and-machine-creator.md) point 2: no test draws
  the window's content into images, since the screenshot harness is removed. Behavior tests check the content's words,
  navigation and search index, and the running app's checks of point 9 cover everything drawn.
