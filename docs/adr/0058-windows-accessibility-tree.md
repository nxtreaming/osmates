# ADR-0058: Agents read a Windows guest's controls through UI Automation and act on them by ref

- Status: accepted. Roadmap WG-08. Amends point 8 of [ADR-0045](0045-clipboard.md) (what the resident session helper
  serves and when it ends), points 6 and 7 of [ADR-0032](0032-agent-protocol-2.md) (two methods, `-32010`, and `-32008`
  for a User Account Control prompt), point 1 of [ADR-0036](0036-mcp-surface.md) (two tools in the screen group, 32 in
  all) and point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md) (the `elements` step after `clipboard`).
  Points 1, 2, 7, 9, 10, 11 and 12 are amended by [ADR-0081](0081-macos-accessibility-tree.md): macOS answers both
  methods through AX in a session helper app a person allows once, with `-32011` until then; that helper keeps its
  refs 10 minutes after the last request and lives for the login session; AX's calls report these patterns; the
  roles gain `heading` and `switch`; and the tools describe both systems. The walk, refs and queue are shared, and
  UI Automation's rules moved to `uia.rs`.
  [ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md) adds that `screen_elements` stops
  listing at a result's 32 KiB of the guest's text, as `budget`, and cuts its structured strings as its text does.
  Points 8, 10 and 12 are amended by
  [ADR-0142](0142-element-reads-come-interactive-as-a-skeleton-or-as-changes-within-a-budget.md): the guest's methods
  and refs stay as they are; the host compares two reads by role, native type, name and id to list what changed, never
  to name an element; the machine's worker keeps its last 8 reads and answers interactive, skeleton and changes reads,
  each with a `read_id`; `screen_elements` takes `mode` and `since`, `osmates vm elements` and `osmates agent elements`
  `--mode` and `--since`.
  Points 1, 2, 6, 7, 9, 10, 11 and 12 are amended by
  [ADR-0146](0146-agents-read-a-linux-desktops-controls-through-at-spi-in-a-helper-that-runs-as-the-signed-in-user.md):
  a Linux desktop answers both methods through AT-SPI in a helper that runs as the user at seat0's screen; a tree from
  a desktop without screen positions has no `display` and no box and takes the size the worker shows; at most one
  element a read is focused, the deepest; AT-SPI's roles and actions; a Linux guest's `-32008` says to restart at a
  login screen, to try again before the autologin, or to unlock at the window; and the tools name AT-SPI.
- Date: 2026-10-17
- Evidence: the agent's tests on a fake tree (`cd osmates-agent && cargo test`:
  `lists_a_window_in_preorder_with_refs_and_boxes`, `a_deep_tree_is_flat_and_cut_at_its_depth`,
  `the_front_window_takes_the_element_budget_first`, `a_slow_source_answers_what_it_has_at_the_deadline`,
  `checks_a_root_before_any_uia_call`, `lists_denied_and_unresponsive_windows_without_their_controls`,
  `a_window_that_does_not_respond_through_uia_is_listed_and_the_next_is_walked`,
  `an_element_that_goes_away_is_dropped_and_its_siblings_are_walked`,
  `a_timeout_at_the_deadline_cuts_the_tree_without_blaming_the_program`,
  `a_text_cut_inside_a_surrogate_pair_drops_its_first_half`, `a_focused_window_no_root_lists_leads_the_focused_tree`,
  `a_failed_read_of_uias_roots_leaves_the_chain`, `a_focused_uia_root_without_a_window_handle_is_listed_once`,
  `offscreen_subtrees_are_left_out_unless_asked`, `an_offscreen_element_without_a_box_keeps_its_children`,
  `an_owned_popup_is_listed_once_as_its_own_root`, `a_hung_foreground_window_is_the_focused_one`,
  `asks_uia_for_roots_only_while_the_chain_lacks_the_foreground_window`, `reads_values_as_the_patterns_allow`,
  `a_large_answer_stops_below_its_limit`, `boxes_are_display_pixels_clipped_to_the_display`,
  `scopes_take_the_focused_window_and_its_popups`, `start_shows_in_front_of_the_chain_and_the_focus_picks_the_root`,
  `refs_are_new_at_every_listing_and_stale_once_their_element_changed`,
  `an_act_that_renames_its_element_gives_it_a_new_ref`, `a_new_epoch_gives_a_new_tag_and_old_refs_go_stale`,
  `invoke_falls_back_through_the_patterns`, `acts_and_reports_the_effect`,
  `auto_set_focus_is_off_in_menus_combo_boxes_and_popups`, `a_provider_that_refuses_an_action_is_named`,
  `roles_follow_the_table`, `reads_a_subtree_by_ref`, `the_uia_thread_answers_json`, the refs' and the queue's tests,
  `the_resident_helper_keeps_its_refs_for_ten_minutes`, `tree_and_act_cross_the_pipe_in_frames`,
  `a_prompt_keeps_the_users_desktop_out_of_reach`, `accessibility_checks_its_params_and_is_unavailable_in_linux`,
  `every_method_refuses_unknown_fields`, `errors_carry_their_data`, `tree_params_have_defaults_and_bounds`,
  `act_params_take_a_value_only_for_set_value`, `refs_are_a_tag_and_a_number`, `linux_cannot_read_the_tree`); its
  Windows tests, as LocalSystem
  (`the_resident_helper_serves_elements_beside_the_clipboard`,
  `the_process_walk_names_every_process_and_finds_this_one_in_its_session`) and with `--ignored` on the user's desktop
  (`reads_standard_controls_with_their_boxes`, `acts_on_standard_controls`, `an_unaware_window_has_physical_boxes`,
  `a_destroyed_control_is_stale`, `a_hung_window_is_unresponsive_in_time`,
  `a_ghosted_window_is_listed_as_windows_shows_it`); `AccessibilityTests`, `GuestTextTests`,
  `GuestAgentClientAccessibilityTests`, `VirtualMachineRunnerAccessibilityTests`, `VirtualMachineToolboxTests`
  (`listsElementsIndentedByDepth`, `boxesFollowTheCoordinateSpace`, `escapesWhatTheGuestNames`,
  `verifiesAnActionByItsEffect`, `verifiesAnInvokeByTheScreen`, `aStaleRefSaysToReadAgain`, `passesTheRequestAsked`,
  `aLinuxGuestHasNoTree`, `theProfilesTakeTheElementTools`), `ToolSchemaTests`,
  `WindowsSuitePlanTests`; `IntegrationTests.Windows` (`elements`) on a clone of `winbase-409f8a5` at 2880 x 1800 and
  scale 2, which printed Notepad's tree at 43 of 46 elements in 66 ms, Settings' at 113 of 113 in 106 ms, the screen
  with a hung window at 209 of 210 in 756 ms, and the clipboard after 0.37 s against the tree after 0.89 s; and
  `IntegrationTests.CloudImages`. The day-0 probe of 2026-10-17 on a clone of `winbase-409f8a5` (Windows 11 build 26300,
  Notepad 11.2607.14.0, 2880 x 1800 at scale 2), with a native client built from `windows` 0.62.2 and the managed
  `System.Windows.Automation` client beside it:
  - Notepad's document is a `Document` named "Text editor" (`RichEditD2DPT`) with the Value and Text patterns.
    `SetValue` took 13 ms, and the value, `GetText` and OCR inside its box read the text back. Its Find box is an
    `Edit` with Value. Notepad's control view walked 70 elements in 60 to 69 ms, Settings' 119 in 78 to 84 ms, the
    whole screen 164 to 203 in 138 to 207 ms, and an x86 `charmap.exe` 27 in 351 ms.
  - Settings is an `ApplicationFrameWindow` of `ApplicationFrameHost.exe` whose child is `SystemSettings.exe`'s
    `CoreWindow`; the control view walks both. Its navigation items have SelectionItem and ScrollItem only and empty
    AutomationIds; `Select` selected one in 18 ms.
  - Every OCR box of `vm text` fell inside the UIA box of its element, also for a window unaware of DPI.
  - The GetWindow chain and EnumWindows listed the same windows in every state. Neither lists Start, Search, or the
    taskbar while they show; the children of UIA's root do, in front. With Start open the foreground window is
    SearchHost's, which is no root of either.
  - A WinForms form that sleeps in its handler: its probe failed after 252 ms with error 1460 at 1 s and at once after
    5 s. Its ghost appeared within 8 s: class `Ghost`, process `dwm.exe`, title ending "(Not Responding)", in front of
    the form, which stayed visible and uncloaked. `OpenProcess` on dwm.exe fails with error 5; the ghost answers
    `WM_NULL`, UIA reads it in 1 to 54 ms with no children and `ReadyForUserInteraction`.
    `ElementFromHandleBuildCache` on the form returned `0x800705B4` after its 2 s `ConnectionTimeout`.
  - An elevated winver: its token reads integrity `0x3000` against the helper's `0x2000`; `WM_NULL` passed UIPI; UIA
    read the window and none of its controls.
  - While a User Account Control prompt shows, the foreground window is NULL, UIA's focused element is the desktop and
    its root children are the ordinary windows: a tree would show no sign of the prompt.
  - `HasKeyboardFocus` is true on every Windows App SDK island pane and on `CoreWindow`s, beside the focused element.
  - A cached pattern property reads its default on an element without the pattern: ToggleState Indeterminate,
    ExpandCollapseState LeafNode, Value.IsReadOnly TRUE.
  On 2026-10-17, with this tree's agent (`7114eb2e`) on another clone of `winbase-409f8a5` (`wg08-fi1`, deleted
  after): the agent's tests built for Windows passed as LocalSystem (146 of 147; `set_mode_reads_back_the_source_mode`
  needs the desktop, where it passed), among them the resident helper's and the process walk's. The six desktop tests
  passed five runs in a row at scale 2 and once at scale 1, and the whole `--ignored` set once; alone, the unaware
  window's test passed 8 runs in 8 and the hung form's 4 in 4. On the clone `wg08-vg1` before, those two had failed 3
  runs in 7: they read the form as soon as `FindWindowW` found it, which is before WinForms creates its button and
  shows it, and DWM may give a window that does not show yet its window rectangle as its frame; they now wait for the
  form and the button to show. With Notepad's File menu open through `expand`, its window was listed once, as a root,
  in the focused tree (71 of 75 elements in 94 ms) and the screen's (99 of 104 in 136 ms), each item with one ref and
  only "New tab" `focused`; on `wg08-vg1` every item had been listed twice. The native client gave that window and the
  first child of Notepad's island the same handle and class (`Microsoft.UI.Content.PopupWindowSiteBridge`). `invoke`
  on "New tab" then opened a tab, and Settings listed 112 of 112 in 192 ms.
  On 2026-10-18, with the same agent on the clone `wg08-vg2` (deleted after), the tests and hand checks passed again.
  After a resize to 2048 x 1536 all 39 boxes lay inside it and a ref read before it set a value.
  `charmap.exe` listed as a `dialog`, 24 of 26 in 94 ms. "Save as" through `invoke` returned in 0.40 s, the dialog shown
  and Notepad's window `blocked`. Edge's new tab page listed 197 of 228 in 196 to 234 ms. Claude Code 2.1.302 in print
  mode, given only `screen_elements` and `element_action` of this build's `osmates mcp`, set Notepad's document with
  `set_value`, Verified, and read it back in 4 turns.
  On the clone `wg08-fix4` (deleted after), with the agent `f33cc68f`: the resident helper's tree walked 36 elements
  in 52 ms beside a clipboard watch. A form hung for a second was listed `unresponsive` within 0.7 s, and within 0.1 s
  at 6 seconds. The ghost's test, which clicks its hung form, found the ghost in every run. A script that did the same
  showed the ghost within 0.3 s of the click, and `vm elements --scope screen` then listed it in front of the form: a
  window "OSMates ghost diag (Not Responding)" of `dwm.exe`, focused, without children, at the form's window rectangle
  with its resize borders; the form behind it was `unresponsive` at its own frame, its children not read.
  By hand, as the `elements` step does at 2880 x 1800 and scale 2, all 28 of its checks passed: Notepad's tree
  listed 42 of 45 elements in 55 ms, 93 ms through the CLI; `set-value` on its document was Verified and OCR found the
  text inside its box; Settings' listed 119 of 119 in 161 ms, 210 ms through the CLI; `invoke` on "Bluetooth &
  devices" ran SelectionItem and selected it; the search box took "display", which OCR found inside its box; a click
  at the box's centre focused it; the closed Notepad's ref was stale; with a hung form the clipboard answered after
  0.32 s and the tree after 0.74 s, the form `unresponsive`; the prompt answered `-32008` naming itself, and the
  elevated winver was then `denied` without children. Those runs changed the step three ways: Notepad's window shows,
  titled "Notepad", before its document, so the step waits for the document; `notepad.exe` started as the job's own
  program left no Notepad running ten times in ten, Windows creating and ending its process within a second, while
  one that `cmd.exe` or the shell started stayed, so the step starts it through `explorer.exe` and Notepad's
  application user model ID, as it starts Settings; and Notepad brings back what a killed Notepad held, so a rerun
  wrote the same text, which left the document unchanged and the action `Unverified`, and each run now writes its own.
  Earlier on 2026-10-17, on the clone `wg08-impl` (deleted after) with the agent from before the fix stages: a locked screen
  answered that the screen is locked. After a resize to 2048 x 1536 the boxes were of the new size and a ref read
  before it still acted. An x86 `charmap.exe` listed as a `dialog`; the screen with it walked 251 elements in 497 ms.
  Edge's new tab page listed 194 of 225 in 141 to 169 ms. Notepad's File menu opened through `expand`, listed its
  items, and `invoke` on "New tab" opened one; "Save as" through `invoke` returned in 0.38 s, with the dialog shown
  and Notepad's window `blocked`. Claude Code 2.1.301 in print mode, given only `screen_elements` and `element_action`
  of this build's `osmates mcp`, put a line in Notepad with `set_value`, Verified, in 5 turns. On that clone, UIA's
  root children took 4.1 s with a form one second into its hang, past a `ConnectionTimeout` of 1 s, and the XAML popup
  of Notepad's menu says it is offscreen with no rectangle while its items show; points 4 and 5 follow both.
  The agent built for Windows, release: 1,006,592 bytes before the `windows` crate and 1,181,184 after; a clean
  release build took 14 s before and 19 to 22 s after, at a host load of 4 to 9.

## Context

An agent sees a Windows guest as pixels (`screen_capture`) and as the text Vision finds in them (`screen_text`). It
cannot tell a button from a label, read a field's value, or find a control that is scrolled away. Windows' own answer
is UI Automation (UIA), which Narrator and test tools use. Linux has AT-SPI and macOS the AX API (roadmap LX-05 and
MG-04), so the surface has to fit all three.

What Microsoft documents:

- UIA returns and takes physical screen coordinates, never logical ones, and a client should be DPI-aware from its
  start.
- A client that also reaches its own UI makes every UIA call from a thread that owns no window, in the COM
  multithreaded apartment. The resident helper's one thread owns the clipboard's window (ADR-0045 point 8).
- A cache request fetches an element's properties in one cross-process call, in the control view by default.
- `IUIAutomation2` bounds the wait for a provider: `ConnectionTimeout`, 2 seconds by default, and `TransactionTimeout`,
  20 seconds. `AutoSetFocus` is on: Invoke and SetValue focus the element first, which "results in a more consistent
  user experience", and is better off "such as automating a drop-down menu".
- `Invoke` "should return immediately without blocking. However, this behavior depends on the implementation."
  `SetValue` needs `IsEnabled` and not `IsReadOnly`.
- `RuntimeId` is unique on the desktop at a time and can be reused later. `AutomationId` is neither unique nor stable
  across builds. `Name` is not unique among siblings.
- The Window pattern's `WindowInteractionState` says when a window is not responding or is blocked by a modal window.
- A top-level window that stops reading its messages for several seconds gets a ghost window of the same place and
  size. `DisableProcessWindowsGhosting` turns that off for a process.
- `SendMessageTimeoutW` with `SMTO_ABORTIFHUNG` returns at once for a thread that has not read its messages for five
  seconds. `IsHungAppWindow` is "not intended for general use".
- A medium-integrity program cannot reach an elevated program's UI. `uiAccess` lifts that only for a signed program in
  a protected folder, and only for assistive technology; the agent stays unsigned (owner decision).
- `DWMWA_EXTENDED_FRAME_BOUNDS` gives a window's visible frame, without its invisible resize borders.
- `GetWindowTextW` of another process's window reads the system's copy of its title without sending it a message, so
  a hung window does not block it.

What OSMates has:

- Display pixels are the guest's pixels, at scale 1 or 2 (ADR-0044). `display/set` shows the virtio GPU's monitor
  alone at (0, 0). MCP coordinates are display pixels, a scaled screenshot's pixels or a 0 to 999 grid (ADR-0036 point
  5).
- The agent parses the resident helper's answers with `serde_json`, which stops at 128 nested levels, and ends the
  helper on an answer it cannot parse, failing the clipboard's calls with it.
- The agent's Windows code uses `windows-sys`, which has no COM interfaces. `IUIAutomation` and `IUIAutomationElement`
  have about 60 and 90 methods. The `windows` crate 0.62.2 has them and shares `windows-link` with `windows-sys`
  0.61.2.
- W3C's Core Accessibility API Mappings 1.2 maps each WAI-ARIA role to a UIA control type, an AT-SPI role and an AX
  role. It maps one way, several roles to one control type.

## Decision

1. **Methods.** `accessibility/tree` and `accessibility/act`. Linux and macOS answer `-32007`: the agent cannot read the
   accessibility tree in their guests, until LX-05 and MG-04 implement the same two. Both refuse unknown fields.
   - Tree params: `scope` `focused` (default), `screen` or `element` with `ref`; `maxDepth` 1 to 100 (30);
     `maxElements` 1 to 2000 (500), which counts every element walked; `offscreen` (false); `timeoutMs` 500 to 20000
     (5000); `epoch`, 16 hex digits.
   - Tree result: `display` `{width, height}`, `scope` (the one used), `elements`, `walked`, `listed`, `truncated`
     (null, `depth`, `elements`, `time` or `size`) and `elapsedMs`. `elements` is one flat array in preorder, roots
     front to back, each element with its `depth`, 0 for a root. Nothing nests, so no tree reaches a parser's limit.
   - An element: `ref`, `depth`, `role`, `native`, `name`, `id`, `value` with `valueCut`, `box` `[x, y, width,
     height]` in display pixels, `states`, `actions`, `app` (always on a root, elsewhere where its process differs
     from the nearest listed element's), and `cut` when its children were not walked. Empty fields are left out.
   - Act params: `ref`, `action`, `value` for `setValue` only and always (at most 256 KiB), `timeoutMs`, `epoch`. A ref
     that is not five lowercase letters and a number is `-32602`. Result: `pattern` that ran, `answered`, `effect`
     (`changed`, `unchanged`, `gone` or `unknown`) and `element`, read again without children, or null.
   - `-32010`: the ref names no element now, with `data` `{ref, reason}`. An element that is disabled or does not take
     the action is `-32000` naming the actions it takes; a read-only one, and one its provider finds disabled during
     the call, `-32000` without them. A value a RangeValue element cannot take, not a number or out of its range, is
     `-32602`. `-32008` as for the clipboard: nobody signed in or the screen locked,
     and now also a User Account Control prompt, with `data` `{user, prompt: "elevation"}`, which the agent answers
     before it asks the helper, while `consent.exe` runs in the console session. A lock or a prompt keeps the refs.
2. **Where.** The resident helper of ADR-0045 serves `tree` and `act`. It makes itself per-monitor aware v2 before it
   creates its window. At its first accessibility request it starts a UIA thread: COM MTA, per-monitor aware v2, no
   window, one `IUIAutomation2` from `CUIAutomation8`, one request at a time from a queue of four. The message thread
   waits on the pipe, its window's messages and the UIA thread's event, and writes every answer, so a slow tree never
   holds up the clipboard.
3. **Time.** A request's deadline counts from its arrival in the helper. Before each UIA call the UIA thread sets
   `ConnectionTimeout` and `TransactionTimeout` to the time left, at most 2 and 3 seconds, and stops walking at the
   deadline with what it has. A request still queued at its deadline, or a fifth while four wait, is `-32003`. A call
   still running 2 seconds past its deadline means a provider that the timeouts do not bound: the helper answers that
   request and the queued ones `-32000` (a program in the guest is not answering UI Automation), answers parked
   clipboard watches as at the end of their wait, flushes the pipe and ends itself with `TerminateProcess`, so nothing
   waits on the stuck call. The agent starts a new helper at the next call. The agent waits the request's time plus 3
   seconds for the helper, and the host the request's time plus 15 seconds.
4. **Roots.** The top-level windows of `GetTopWindow` and `GetWindow(GW_HWNDNEXT)`, at most 4096 and stopping at a
   handle that is no longer a window, that are visible, not minimized, not cloaked (`DWMWA_CLOAKED`) and whose frame
   (`DWMWA_EXTENDED_FRAME_BOUNDS`) meets the display. In front of them come the children of UIA's root that the chain
   lacks, in UIA's order: Start, Search and the taskbar while they show, which neither the chain nor `EnumWindows`
   lists. UIA is asked for them only while the foreground window is not in the chain, as SearchHost's is while Start
   or Search shows: a window that has just stopped reading its messages holds that call for seconds, past UIA's
   timeouts. Each root's window handle drives the checks below.
   - `focused` takes the root whose subtree holds UIA's focused element, found by walking the control view's parents
     up to UIA's root, and, in front of it, the windows of its process or of the processes of its child windows (a
     frame of `ApplicationFrameHost.exe` hosts the app's window as a child): menus, flyouts and popups. It is not the
     foreground window, which is SearchHost's while Start or Search shows. UIA asks the foreground window's provider
     for the focus, so a foreground window that fails the probe below is the focused root without that call, and the
     call waits at most a second. With no focused element it takes `screen` and says so. `screen` takes every root
     front to back. `element` takes the subtree of a ref, after the same look for the focused element.
   - Before any UIA call, a window whose process's token reads an integrity level above the helper's is `denied`, and
     no message goes to it. Any other window, also one whose process cannot be opened, gets `WM_NULL` with
     `SMTO_ABORTIFHUNG | SMTO_BLOCK` and 250 ms, and a failure is `unresponsive`. `WM_NULL` passes UIPI, so it tells a
     hung window, not an elevated one. A denied or unresponsive window is listed with its title and frame, without
     children. A window whose `WindowInteractionState` is `NotResponding` is `unresponsive` too; one blocked by a modal
     window is `blocked` and walked.
   - A program elevated under another account has a token the helper cannot open (`OpenProcessToken` from a
     non-elevated process needs the same account, or `SeDebugPrivilege`, which the helper does not have), so its
     window goes through the probe and UIA as any other and is not `denied`. This follows from the code; no guest run
     has checked it.
   - A hung window stays visible and is listed as `unresponsive` with its own title and frame. Windows draws a ghost in
     front of it, a window of class `Ghost` in `dwm.exe` whose title ends in "(Not Responding)", which is listed as
     Windows draws it: without children, not `unresponsive`, and with `app` `dwm.exe`.
5. **Walk.** The control view walker steps with `GetFirstChildElementBuildCache` and `GetNextSiblingElementBuildCache`
   and a cache request of the element's own properties (`TreeScope_Element`, `AutomationElementMode_Full`): control
   type, localized control type, name, AutomationId, bounding rectangle, enabled, offscreen, keyboard focus and
   focusability, password, process id, window handle, dialog, the window's interaction state, whether each pattern
   of point 7 is available and their states. One call per element keeps the element budget, the depth and the
   deadline exact. In `windows` 0.62.2 a walker call that finds no element fails with code `S_OK`, which is the end of
   the level.
   - A pattern's state is read only when the pattern is available: elsewhere UIA gives the property's default, which
     would make every element read-only and mixed. A provider with the pattern may leave a property to that default.
   - `focused` marks only the element that equals UIA's focused element (`CompareElements`), never every one whose
     `HasKeyboardFocus` is true.
   - An element that is `IsOffscreen` with a rectangle, or wholly off the display, is left out with its subtree unless
     `offscreen` is set. One that says it is offscreen and has no rectangle, as the XAML popup that holds Notepad's
     menu while it shows, is walked and listed `offscreen`.
   - An element whose window handle is another root's in the request is left out with its subtree where the walk
     meets it, so it is listed once, as that root. Notepad's menu shows in a window Notepad owns, which the chain
     lists, and UIA also gives that window as the first child of Notepad's island: walked twice, every item had two
     refs, and both copies of the focused item were `focused`.
   - An element with no name, no value, no action, no focus and a container role (`generic`, `group`) is walked but
     not listed; its children move up a depth.
   - Values: an element with the Text pattern gives the first 1024 characters of its document range, asked for as
     twice as many UTF-16 units, without the first half of a surrogate pair the range cut; one with the Value pattern
     its value, one with RangeValue its number. A password element never has a value. Names are cut at
     512 characters, ids at 256, types at 64 and values at 1024, at a character; control characters in names, ids,
     types and apps become spaces.
   - Apps are the executables' names from one process snapshot per tree, which names processes that cannot be
     opened, such as `dwm.exe`.
   - A call that fails with `UIA_E_TIMEOUT` or `0x800705B4` (the error `ConnectionTimeout` ends a call on a hung window
     with) marks the element `unresponsive`, and `E_ACCESSDENIED` `denied`; each keeps what was cached, without
     children, and the walk goes on. A timeout that ends at the deadline, which cut it, stops the walk with `truncated`
     `time` and marks nothing: the timeouts are rounded up to the millisecond, so such a call ends at or after it.
   - `UIA_E_ELEMENTNOTAVAILABLE` for an element's children drops the element when nothing under it was listed, and
     the walk goes on from the sibling before it, which UIA no longer leads to the element. When that is not possible,
     or the same place fails again, as for a provider that keeps giving the element, the parent is `cut`.
   - The answer stops below 900 KiB of JSON, with `truncated` `size`.
6. **Coordinates.** Boxes are display pixels: the physical rectangle less the origin of the GPU's monitor (the active
   path of the virtio GPU, else the primary monitor while only the firmware's framebuffer shows), clipped to it. They
   are right at any scale. The answer carries the display's size, and the worker reads the tree again once, in the
   time left and at least 500 ms, when that is not the size the display shows, then fails asking for another read. The
   MCP tools give boxes as `[x0, y0, x1, y1]` in the call's `coordinate_space`, as `screen_text` does, so
   `input_actions` takes them as they are.
7. **Actions.** `invoke` runs the element's main action: Invoke, else Toggle, else SelectionItem's Select, else
   ExpandCollapse (expand what is collapsed or partly expanded, collapse what is expanded), which is how Settings'
   navigation items are invoked. `toggle`, `expand`, `collapse`, `select`, `setValue` (Value's SetValue, or
   RangeValue's for a number inside its range), `focus` (`SetFocus`) and `scrollIntoView` (ScrollItem) name theirs.
   - `AutoSetFocus` stays on, as a person focuses what they use, except for an element inside a menu, a menu bar, a
     menu item or a combo box, or in a window in front of the focused one of its process, where focus would close
     what is open.
   - Before acting the UIA thread reads the element again: one that is gone, or has another type or name than it was
     listed with, is stale; one disabled or read-only is refused. After acting it reads the element again and reports
     the effect; an element gone after `invoke` is an effect, not an error. A pattern call that does not return in
     time is `answered` false: the action may have happened.
   - No LegacyIAccessible default action and no synthesized input: `input_actions` is the way of a person's mouse and
     keys.
8. **Refs.** A ref is a tag of five lowercase letters and a number, `kqzxw41`. The helper takes the tag from its
   random seed and the epoch; the number only grows in its life, and a new tag comes when it would pass 2^32. Every
   listing gives each listed element a new ref, and nothing is matched across trees, since RuntimeIds are reused. The
   helper keeps the listed elements, at most 4096, the oldest listing dropped first, and acts on the element object it
   holds. A ref is stale, `-32010`, when its element is gone or has another type or name than it was listed with, when
   the helper dropped it, or when it has another tag: another helper's (idle end, a sign-out, another user, an agent
   update, a restart, a stuck provider), or one from before a new epoch. The machine's worker keeps a random epoch,
   renewed whenever it hands out a new connection to the agent, which a restore of the machine's memory makes too. A
   new tag equals an earlier one once in 11,881,376.
9. **Lifetime.** The resident helper ends 60 seconds after its last request with no watch held and no accessibility
   request waiting, as before, and, while it holds refs, not before 10 minutes after its last accessibility request.
   Refs older than that are dropped at the next request. This amends ADR-0045 point 8.
10. **Host.** `OSMatesDomain` has `AccessibilityTreeRequest`, `AccessibilityTree`, `AccessibilityElement`,
    `AccessibilityRole`, `AccessibilityState`, `ElementBox`, `ElementAction`, `ElementActionResult` and their limits.
    `GuestRequest` gains `.accessibilityTree` and `.elementAction`, which a paused machine refuses. `GuestAgentClient`
    checks every answer against its request: counts, depths without recursion, unique refs of one tag, the length of
    every string, no control characters in refs, names, ids, types and apps, boxes inside the display without a sum that
    could overflow, and roles, states, actions and patterns of the vocabulary; one that does not fit closes the
    connection, with a reason that every later call repeats and that quotes at most 64 scalars of the guest's text,
    escaped. Text from the guest is printed with its control and bidi characters escaped, in MCP text and the CLI's
    outline, where a quote or a backslash in it is escaped too, and in every message of the agent's; the CLI's JSON
    writes C1, DEL and bidi controls as `\u` escapes for every command. The runner adds its epoch, runs an action after
    the input already queued but outside the input turn, since UIA sends no input, and logs each request's counts and
    times, never a value. `-32010` is `ServiceError.staleElement(ref:reason:)`, its reason from `data.reason`; the
    prompt's `-32008` is `ServiceError.guestPromptShows(user:)`, which says to answer the prompt at the machine's window
    or with `osmates vm key`. An action and its verification are one use case of the application layer, which MCP and
    the CLI call, each with its own spelling of the actions (`set_value`, `set-value`).
11. **Roles.** WAI-ARIA 1.2 role names through OSMates' own table from UIA control types, by what each type is in
    Windows' own controls; Core-AAM 1.2 maps the other way and cannot be read back. AT-SPI and AX map to the same
    names in LX-05 and MG-04.

    | UIA control type | Role |
    | --- | --- |
    | Button, SplitButton | `button` |
    | CheckBox | `checkbox` |
    | ComboBox | `combobox` |
    | Edit | `textbox` |
    | Hyperlink | `link` |
    | Image | `img` |
    | List, ListItem | `list`, `listitem` |
    | Menu, MenuBar, MenuItem | `menu`, `menubar`, `menuitem` |
    | ProgressBar, Slider, Spinner, ScrollBar | `progressbar`, `slider`, `spinbutton`, `scrollbar` |
    | RadioButton | `radio` |
    | StatusBar | `status` |
    | Tab, TabItem | `tablist`, `tab` |
    | ToolBar, AppBar | `toolbar` |
    | ToolTip | `tooltip` |
    | Tree, TreeItem | `tree`, `treeitem` |
    | Group, Header | `group` |
    | Custom, Pane, SemanticZoom, any later type | `generic` |
    | Calendar, DataGrid | `grid` |
    | DataItem | `row` |
    | HeaderItem | `columnheader` |
    | Table | `table` |
    | Document | `document` |
    | Separator | `separator` |
    | Window | `window`, `dialog` when `IsDialog` |
    | Text, TitleBar, Thumb | `text`, `titlebar`, `thumb` (ARIA has none) |

    `native` keeps the control type's own name, the localized one for a custom control.
12. **Surfaces.** `screen_elements` in the read-only profile and `element_action` in the operator profile, beside
    `input_actions` in the screen group: two more tools. `osmates vm elements <machine> [--scope focused|screen]
    [--ref R] [--depth N] [--elements N] [--offscreen] [--timeout S] [--json]` and `osmates vm act <machine> <ref>
    <action> [value | -]`. Results say the frame they were read at and label the guest's text as untrusted. An action
    ends `Verified` when its effect is changed or gone, or, when it is unknown, when the screen changes within a
    second; an unchanged one is `Unverified`.
13. **Crate.** The agent takes `windows` 0.62.2 for UIA alone (`Win32_UI_Accessibility`, `Win32_System_Com`,
    `Win32_System_Ole`, `Win32_System_Variant`, `Win32_Foundation`); everything else stays on `windows-sys`, which
    gains `Win32_Graphics_Dwm`. The walk, the listing, refs, actions, the queue and its rules are plain Rust behind a
    `Source` trait, tested on the Mac with a fake tree.
14. **Suite.** `IntegrationTests.Windows` has the step `elements` after `clipboard`, at 2880 x 1800 and scale 2:
    Notepad's document takes a value, which the next tree and OCR inside its box show; Settings' tree is read within 5
    seconds, its navigation item is invoked by name and selected, its search box takes a value that OCR finds inside its
    box, and a click at the box's centre focuses it; a closed Notepad's ref is stale; a form that turns ghosting off and
    hangs is `unresponsive` within 8 seconds while the clipboard answers; a User Account Control prompt answers `-32008`
    naming it, and the elevated winver is then `denied` without children. It ends at 2560 x 1600, which the restart step
    expects.

## Consequences

- Agents find a Windows control by role and name and act on it without pixels; `input_actions` stays for what UIA does
  not expose, such as canvases, games and a drag.
- A program elevated under the user's account shows as one `denied` window, and a User Account Control prompt answers
  `-32008` naming it; a person's input or `vm key` answers those screens. One elevated under another account is not
  marked `denied`, as its token cannot be read.
- A program that hangs costs at most its timeouts: its window is `unresponsive`, its ghost shows as Windows draws it,
  the tree is cut at its deadline, and the clipboard goes on. A provider that blocks past every timeout ends the
  helper, which costs the clipboard a watch, retried within a second, and every ref.
- Refs live in the guest, not in the MCP connection, so ADR-0036 point 10 holds: any session may use a ref another
  read, and a new connection, a restart or another helper makes it stale rather than wrong. A ref names what was
  listed, so a button that changed its name since needs another read.
- `focus` and Invoke may leave a background window behind the active one, as ADR-0041 notes for new windows; a click
  activates it.
- The helper holds up to 4096 element references while it holds refs, and stays up to 10 minutes for them.
- The agent for Windows grows by 17 percent, which its updates carry (ADR-0040).
- Each new kind of control may need a role mapping, and an app whose provider lies about `IsOffscreen` or its
  rectangle shows wrong boxes; `offscreen` and `screen_capture` are the fallbacks.
