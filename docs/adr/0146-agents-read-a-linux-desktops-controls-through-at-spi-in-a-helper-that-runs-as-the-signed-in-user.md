# ADR-0146: Agents read a Linux desktop's controls through AT-SPI, in a helper that runs as the signed-in user

- Status: proposed. Roadmap LX-05. Accepted once the tree rows of `IntegrationTests.LinuxDesktop` pass on Xfce and have
  run on GNOME and KDE Plasma, and this ADR holds their counts and times. Amends:
  - [ADR-0058](0058-windows-accessibility-tree.md): point 1 (Linux answers both methods, and a tree may come without
    `display`, then without boxes), point 2 (where Linux reads them), point 6 (Linux's coordinates), point 7 (AT-SPI's
    actions, and at most one element a read is focused, the deepest, for every source), point 9 (the Linux helper's
    life), point 10 (a tree without a display takes the size the worker shows; a Linux guest's `-32008` words, from
    osmatesd's record of the machine's system), point 11 (AT-SPI's roles) and point 12 (the tools' text);
  - point 13 of [ADR-0081](0081-macos-accessibility-tree.md): Linux reads AT-SPI through the same walk and answers
    `-32007` only without a desktop, a session bus or an accessibility bus; the walk, refs, the methods' params and
    AT-SPI's rules and source are the agent library's `tree`, and the executable keeps the walk's tests, UIA's and AX's
    rules and every system's calls. Point 9's naming of unnamed rows stays AX's: the AT-SPI source names a GTK 3 row
    cell by its own rule;
  - point 9 of [ADR-0136](0136-a-desktop-machine-is-debian-with-xfce-set-up-in-its-creation.md): the greeter's
    `-32008` carries `loginScreen` in its data, which tells it from nobody before the autologin;
  - points 2, 7 and 8 of [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md): a parser that runs as
    the account whose programs write its bytes, and whose results reach a more privileged process only across a
    boundary with its own target, may have no target of its own; the agent's target `agent_atspi_replies` is in
    `osmates-agent/fuzz` with its corpus in `fuzz/corpus/agent_atspi_replies`; the library gains `tree` and the
    `fuzz` feature, which gives the fuzz crate's build of it zvariant; `agent-replies` gains trees without a display.
- Date: 2026-11-02; implemented 2026-11-03.
- Evidence: the agent's tests (`cd osmates-agent && cargo test`): in `src/tree/atspi/tests.rs` `roles_follow_the_table`,
  `native_names_the_role_and_values_past_atspis`, `states_become_marks`,
  `a_toggle_cell_lists_toggle_and_reads_unchecked_without_checked`,
  `a_row_cell_is_one_element_named_by_its_first_named_cell`, `action_names_come_from_get_name_not_the_localized_list`,
  `actions_follow_names_interfaces_and_states`, `scroll_into_view_is_listed_only_for_gecko`,
  `invoke_presses_else_selects_else_expands`, `expand_on_an_expanded_element_makes_no_call`,
  `select_in_a_table_adds_the_row_selection`, `select_on_a_selected_element_makes_no_call`,
  `select_in_a_list_selects_the_child_at_its_index`, `set_value_on_a_slider_sets_its_number`,
  `a_table_cell_holding_a_link_keeps_the_link`, `a_true_do_action_is_judged_by_the_read_after`,
  `set_value_uses_editable_text_else_value_in_range_else_is_read_only`, `a_failed_grab_focus_does_not_stop_set_value`,
  `boxes_come_on_x11_only_and_never_for_gtk_4`, `extents_at_i32_limits_never_overflow`,
  `a_size_below_zero_gives_no_box`, `a_reference_with_an_empty_name_is_a_fault_not_a_panic`,
  `a_well_known_name_in_a_reference_is_read`, `a_null_reference_is_skipped`,
  `unknown_state_bits_and_interface_names_are_ignored`, `a_body_of_another_signature_is_a_fault`,
  `strings_are_cut_at_their_limits`, `the_replies_corpus_replays`, `registry_apps_give_their_showing_windows_as_roots`,
  `focused_takes_the_active_window_and_its_apps_popups_in_front`, `a_childless_active_window_is_not_the_active_window`,
  `application_properties_are_read_by_get_and_never_switch_the_app`, `the_deepest_focused_element_is_marked`,
  `action_names_are_read_with_the_children`, `no_active_window_reads_the_screen_and_says_so`,
  `desktop_frames_come_last`, `a_modal_window_blocks_its_apps_other_windows`,
  `an_app_that_does_not_answer_in_250_ms_is_unresponsive_and_the_next_is_walked`,
  `a_chunk_is_read_in_one_batch_within_the_budget`, `an_app_whose_getall_errs_is_read_by_get_and_never_gone`,
  `an_unknown_object_answer_to_get_role_is_gone`, `an_element_gone_before_its_read_keeps_its_app_on_getall`,
  `a_closed_connection_says_so_and_the_next_job_connects_again`,
  `the_first_of_two_focused_elements_at_one_depth_is_marked`,
  `an_x_screen_that_cannot_be_read_fails_the_tree_and_not_an_action`,
  `a_container_that_manages_descendants_is_read_by_index_and_cut_after_a_chunk_that_shows_nothing`,
  `get_children_past_its_limit_reads_by_index`, `a_child_on_another_bus_name_is_named_by_its_process`,
  `hidden_subtrees_are_left_out_unless_offscreen`, `an_app_that_leaves_the_bus_makes_its_refs_stale`,
  `a_timeout_at_the_deadline_cuts_the_tree_without_blaming_the_app`,
  `an_exo_cursor_item_is_focused_only_while_its_view_is`, `the_focused_element_is_marked_once_in_the_active_app_only`,
  `apps_are_named_by_their_executable`, `a_false_answer_is_refused_naming_the_action`;
  `fuzzing::atspi::tests::a_seed_replays_the_fake_desktops_trees` and `fuzzing::tests::replays_every_corpus` with the 14
  seeds of `agent_atspi_replies`; `walk::tests::a_source_without_screen_positions_lists_no_box_and_no_display`,
  `accessibility::tests` (`a_linux_guest_without_a_desktop_has_no_tree`, `nobody_at_a_linux_screen_is_32008`,
  `a_desktop_without_a_session_bus_says_so`), `desktop::tests::the_greeter_is_32008_with_the_login_screen_reason`,
  `helper::linux::tests` (`the_helper_runs_as_the_screens_user_with_its_session_environment`,
  `a_new_session_or_user_ends_the_old_helper`, `a_locked_linux_screen_is_32008_locked_and_keeps_the_helper`,
  `a_closed_helper_is_started_again_at_the_next_call`, `an_idle_helper_ends_after_ten_minutes`,
  `frames_cross_the_socket_pair`), `main_takes_session_with_its_kind_on_linux`,
  `display::linux_tests::reads_the_x_screens_size`, and clippy for `aarch64-unknown-linux-musl`, which compiles the zbus
  side. Host: `GuestAgentClientAccessibilityTests` (`aTreeWithoutADisplayTakesTheShownSize`,
  `aTreeWithoutADisplayMayNotHaveBoxes`, and since 2026-11-05 `aMachineWithoutADisplayTakesOnlyATreeWithItsOwn`),
  `VirtualMachineRunnerAccessibilityTests` (`aWaylandTreeReadsAtTheShownSize`, and since 2026-11-05
  `aMachineWithoutADisplayAsksItsAgent`),
  `ElementToolsTests` (`aLinuxDesktopListsItsElements`, `aWaylandTreeHasNoBoxes`, `aLinuxGuestWithoutADesktopSaysSo`),
  `ToolSchemaTests.theElementToolsNameAllThreeSystems`, `ServiceErrorTextTests` (`aLinuxLoginScreenSaysToRestart`,
  `aLinuxDesktopBeforeItsAutologinSaysToTryAgain`, `aLockedLinuxDesktopSaysToUnlockAtTheWindow`),
  `GuestAgentClientTests.mapsALinuxLoginScreen`,
  `VirtualMachineSupervisorTests.anAgentErrorIsNamedWithTheMachinesSystem`, `GuestAgentFuzzTests` with the seeds
  `tree-without-display` and `tree-without-display-with-box`, `MCPStaticSurfaceTests.toolsListFitsItsBudget` (full
  58,128 of 64,000 bytes; `screen_elements` 3,263 of 8,000 bytes and its description 968 of 1,024 code units). The
  library's tree, resolved on 2026-11-03 for `aarch64-unknown-linux-musl` by `CargoMetadata`'s rule: 15 shipped crates
  become 67, all under licenses the license policy links, none linking C; macOS's stay 15 and Windows' 24. The Linux
  agent's release build (`make build`, 2026-11-03) is 3,270,720 bytes against 1,191,664 for main's of 2026-11-01, static
  (`file`), with no dynamic section (`readelf -d`, `-l`). Probe 1 on LX-03's `lx03-p1` (Debian 13, Xfce 4.20, GTK
  3.24.49, Firefox ESR 153, 2026-11-02): Settings Manager lists 13 elements of 32 walked in 7.44 ms and Thunar 89 of 126
  in 23.03 ms (medians of 5, chunks of 64, four Gets per element; one call at a time 28.87 and 118.49 ms); boxes lie on
  the screenshot's OCR lines at 1280x800; SetTextContents takes 0.60 ms; a stopped app costs its 250 ms probe and the
  rest is read. Group run 10 on main `6ae2a8a8` (2026-11-03), where the Xfce tree rows failed (roadmap LX-05): Thunar
  lists 52 of 81 walked, medians of 10 reads 40 ms in the guest and 125 ms through the CLI; Settings Manager 17 of 32,
  26 and 173 ms. On Wayland, with no boxes: nautilus 70 of 176 in 115 ms and gnome-control-center 80 of 179 in 100 ms
  (GNOME, GTK 3.24.52); dolphin 41 of 80 in 42 ms and systemsettings 42 of 101 in 41 ms (KDE Plasma, Qt 6.11.2), where
  GetAll erred on every Qt element (115 of 115, 132 of 132). On the kept Xfce machine: xfwm4's root window is offscreen
  with no box; the focused read names alpha's table cell alone and the location entry's text alone; the entry's icon
  lists invoke; GTK 3's ScrollTo answers false and moves nothing; Application's GetAll fails with "Property
  unavailable". To come: the tree rows passing in a group run, one guest at a time, whose numbers this ADR then
  records as ADR-0058 and ADR-0081 do.

## Context

ADR-0058 gave agents a Windows guest's controls through UI Automation and ADR-0081 a macOS guest's through AX, on one
walk, one table of refs and one queue. A Linux guest still answered `-32007`. LX-03 (ADR-0136) makes a desktop
machine: Debian 13 with Xfce on X11 under LightDM, signed in by itself, with the accessibility bus turned on at the
session's start, and GNOME and KDE Plasma on Wayland as test rows. AT-SPI is how Linux desktops expose their controls.

What AT-SPI and its implementations do:

- AT-SPI2 is a set of D-Bus interfaces on a bus of its own, the accessibility bus, which at-spi-bus-launcher starts for
  the session. Its address is `org.a11y.Bus.GetAddress` on the session bus and, on X11 only, the root window's
  `AT_SPI_BUS`. Setting `org.a11y.Status.IsEnabled` writes the person's GSettings key `toolkit-accessibility`.
- The launcher's `accessibility.conf` admits root to the accessibility bus. A session bus without user rules admits only
  the uid that owns it, under dbus-daemon (dbus-daemon(1)) and under dbus-broker, which denies every connection but its
  own uid's. On Debian 13 root's connection to the person's session bus closes in authentication, and given the
  address the accessibility bus admits root.
- The registry lists the apps. Every object is a bus name and a path; its name, description, child count and id are
  properties, its role, states and interfaces are methods, and each interface (Component, Action, Text, EditableText,
  Value, Selection, Table) is calls of its own. `Cache.GetItems` returns an app's cached objects in one call, in a
  signature Qt has not taken up; GTK 3 apps on Debian 13 answer it UnknownMethod. GetChildren refuses an object with
  more than 65536 children.
- GTK serves `Properties.GetAll` of Accessible; Qt answers only `Properties.Get` of one property and returns an error
  to GetAll. GetAll of Application failed on every app of probe 1, GTK 3 and Gecko alike.
- `Component.GetExtents` gives screen, window or parent coordinates. On Wayland no client knows where its windows are:
  GTK 3 puts every toplevel at a fake (0, 0). GTK 4, on every display server, answers a request for screen coordinates
  with coordinates within the element's own window.
  GTK 4 also answers NotSupported to GrabFocus and ScrollTo; GTK 3 leaves ScrollTo unimplemented, and Qt has no
  ScrollTo. Gecko's ScrollTo works.
- By convention an object's first action is its default. GTK 3's buttons and menu items name theirs 'click', combo boxes
  'press', switches 'toggle'; every tree view cell lists 'expand or contract', 'edit' and 'activate', and a toggle cell
  lists 'toggle' first without being CHECKABLE. exo's icon views, which Thunar and Xfce's Settings Manager use, install
  their accessible through ATK's factory registry, which GTK 3 does not consult for containers, so on GTK 3 they are
  plain containers without items. GetActions gives each action's localized label ('Click'), GetName the toolkit's
  name ('click'). at-spi2-atk answers DoAction true before it runs the action.
- GTK 3 marks a window ACTIVE while it has the focus, a widget SHOWING only while it is on screen and FOCUSED only as
  the focus widget of a focused window. AT-SPI gives no stacking order and no window id.
- GTK 3's tree views are tables, or tree tables when their model is a tree. A column of several renderers is one cell
  per row holding a cell per renderer, which carries the row's text even where it draws nothing and takes its size
  from another row. The view's Selection.SelectChild works only with one column, Table.AddRowSelection always; the view
  and its cursor cell are FOCUSED together. Gecko and GTK 3 answer -1x-1 extents for some elements.
- xfwm4 keeps a window of its own ACTIVE, showing and childless beside the active app's.
- The Rust crate `atspi` (Apache-2.0 OR MIT) has proxies for every interface above on `zbus`, the pure Rust D-Bus
  implementation (MIT), whose default runtime is async-io and which re-exports zvariant. Its common types are strict:
  a reference with an empty name and a non-null path trips an assertion, a reference to a well-known name is refused,
  its role enum stops before ATSPI_ROLE_SWITCH, which at-spi2-core 2.56 added and GTK 4's switches use, and unknown
  state bits or interface names fail the whole reply.

What OSMates had:

- walk.rs, refs.rs and queue.rs are plain Rust behind a `Source`; uia.rs and ax.rs hold each system's rules, tested on
  the Mac with fake trees. The resident helper's wire is shared.
- The Linux agent is a static musl executable that runs as root, 1,191,664 bytes in a recent release build, with serde,
  serde_json, sha2 and libc and no async runtime. Its crates go into the app's SBOM, held to the license policy at every
  build, and `IntegrationTests.Acknowledgments` holds each agent's crates to `cargo tree`'s.
- SF-10 part 3 gave the agent a library of the parsers its fuzz crate reads, and `osmates-agent/fuzz`.
- LX-03's agent finds seat0's graphical session and its user with logind, builds that user's environment from the user
  manager, reads an X11 session's mode with `xrandr --current`, and answers `-32007` for Wayland modes.
- The host checks every tree against the display it shows and reads again once when they differ. A guest's `-32008` says
  to sign in and offers the sign-in, which Linux refuses.

## Decision

1. **Library.** The Linux agent links `atspi` 0.30.0 with its proxies only, `zbus` 5.19.0 with `async-io` only, and
   `async-io` and `futures-lite` from the same tree, as Linux-only dependencies; the Windows and macOS agents' dependencies
   and SBOMs stay the same. The reply decoding takes zbus's re-export of zvariant in Linux, the `fuzz` feature's zvariant in the fuzz
   crate's build, and a dev-dependency in the tests on the Mac: a dependency that is both a dev-dependency and a
   Linux-only one would show in `cargo metadata --filter-platform` for macOS with its normal kind, and the macOS
   agent's SBOM would list crates `cargo tree` does not. The helper runs the calls under `async_io::block_on`, so the
   agent keeps no runtime of its own. Proxies cache no property. atspi's proxies carry the calls that act; children,
   role, states, interfaces, properties, extents, texts, values and action names come through zbus as plain D-Bus
   bodies, decoded and checked by OSMates, so no reply can stop the helper and a role, state or interface atspi does
   not know reads as `generic` or is ignored.
2. **A helper as the user at the screen.** The root agent starts `/usr/local/bin/osmates-agent session x11` or `session
   wayland` as the user of seat0's active graphical session, with `setgroups`, `setgid` and `setuid` to that account,
   LX-03's desktop environment, a process group of its own and one end of a socket pair as its standard input and
   output, which speaks the resident helper's wire. The helper asks the session bus for the accessibility bus's address
   and reads it as that user. It ends when its socket closes, 10 minutes after its last request, with the agent's unit,
   when an app holds its accessibility thread 2 seconds past a request's deadline, or when the agent ends it because
   seat0's session (logind's Id) or user changed; its refs go with it. A connection to the accessibility bus that
   closes, as when at-spi-bus-launcher ends, fails that request saying so, and the next request connects again, without
   the old connection's refs.
3. **Answers before the helper.** No logind is `-32007`; nobody at seat0 without an enabled display manager is `-32007`
   'a Linux guest without a desktop has no accessibility tree'; a greeter is `-32008` with `loginScreen` in its data,
   and nobody before the autologin `-32008` without it, as `process/start` and `display/set` answer; a locked session
   (LockedHint) is `-32008` locked, which keeps the helper and its refs; a session without a bus socket or the manager's
   `DBUS_SESSION_BUS_ADDRESS` is `-32007` 'the desktop has no session bus; it needs dbus-user-session'. The helper
   answers `-32007` when nothing provides `org.a11y.Bus`. Nothing in the agent sets IsEnabled.
4. **Roots.** The registry's apps; each app's first call is a 250 ms probe that also reads its toolkit name and version
   by Get and its process from the bus daemon, and one that does not answer is one `unresponsive` root named by its
   executable. Showing windows are roots in this order: the active window's app's popups (popup menus, tool tips and
   windows that hold a menu), the active window, the other windows in the registry's order, desktop frames last; with
   `offscreen` the windows that do not show follow. `focused` is the active window with its app's popups, else
   `screen`. An app showing a modal window has its other windows `blocked`. The active window is the first in the
   registry's order that is ACTIVE, shows and has children. The focused element is FOCUSED in the active window or its
   popups; an item of a list, layered pane, table or tree counts only while its container is FOCUSED too.
5. **Walk.** An element is read in one batch (the Accessible properties, by GetAll or, for an app whose GetAll errs
   while the element's role and states answer, one Get each; role, states, interfaces), by its interfaces in a second
   (extents, the number of actions, value, text), and its first 16 actions' names in a third. Children come from one
   GetChildren and are read in chunks of up to 64 within the element budget, a chunk's calls sent before any reply is
   awaited. A container that manages its descendants, or has more than GetChildren gives, is read by index, its hidden
   children left out and the rest cut after a chunk that shows nothing. Calls wait the time left, at most 2 seconds. An
   element is gone only by its name leaving the bus, its GetRole or GetState naming an unknown object, or DEFUNCT.
   Elements that do not show are left out with their subtree unless `offscreen`. In probe 1 batches took a quarter to a
   fifth of the time of one call at a time, and a chunk of 32 was no faster.
6. **Roles.** OSMates' own table from the AT-SPI role, by what each is in GTK, Qt and Gecko:

   | AT-SPI role | Role |
   | --- | --- |
   | push button, push button menu, toggle button | `button` |
   | check box; switch; radio button | `checkbox`; `switch`; `radio` |
   | menu item, check menu item, radio menu item, tearoff menu item | `menuitem` |
   | menu, popup menu; menu bar | `menu`; `menubar` |
   | combo box | `combobox` |
   | entry, password text | `textbox` |
   | text, terminal, editbar | `textbox` when editable, else `text` |
   | label, static, caption, accelerator label, paragraph, description term and value, block quote | `text` |
   | heading | `heading` |
   | image, animation | `img` |
   | icon | `listitem` in a layered pane, else `img` |
   | desktop icon; list item | `listitem` |
   | link | `link` |
   | list, list box, layered pane | `list` |
   | tree, tree table | `tree` |
   | tree item, a table cell in a tree table | `treeitem` |
   | table; table row; another table cell | `table`; `row`; `generic` |
   | column header, table column header | `columnheader` |
   | page tab; page tab list | `tab`; `tablist` |
   | tool bar; tool tip; status bar, notification | `toolbar`; `tooltip`; `status` |
   | slider, dial; spin button; scroll bar | `slider`; `spinbutton`; `scrollbar` |
   | progress bar, level bar; separator | `progressbar`; `separator` |
   | frame, window, desktop frame | `window`, `dialog` when modal |
   | dialog, alert, file chooser, color chooser, font chooser | `dialog` |
   | document frame, web, text, email, spreadsheet, presentation | `document` |
   | title bar; calendar | `titlebar`; `grid` |
   | grouping, form, landmark | `group` |
   | panel, filler, scroll pane, viewport, split pane, section, any other | `generic` |

   `native` is AT-SPI's role name, 'switch' for 130 and 'role N' past it. A table cell whose children are table cells
   (GTK 3's row cell for a column of several renderers) is one element named by its first named child cell, focused
   when one of them is; those cells are not listed. This is the AT-SPI source's only rule for unnamed rows: it leaves
   walk.rs's `names_rows` off.
7. **States, names, values.** As ADR-0058 names them: focused, focusable, disabled (neither ENABLED nor SENSITIVE),
   offscreen (not SHOWING, or ICONIFIED), selected, checked and mixed (also on an element with a toggle action,
   unchecked without CHECKED), expanded and collapsed, readOnly, password, unresponsive and blocked; never denied. At
   most one element a read is focused, the deepest, the first in preorder among equals, which walk.rs holds for every
   source. A name is the Name, else the Description. The id is AccessibleId. A field's, terminal's or document's value
   is its first 1,024 characters, a Value element's its number. The app is the process's executable, by the pid the
   bus gives for its connection.
8. **Frames.** On X11 a box is the screen extents, clipped to the X screen, whose size `xrandr --current` gives at each
   read and action: the screenshot's pixels at scale 1, also after a resize. A size below zero is no box. In probe 1 the
   boxes held the screenshot's OCR lines and window boxes included the window manager's frame. A GTK 4 app's elements
   have no box, since what GTK 4 gives as screen coordinates is within its own window. On Wayland no element has a box and the tree has no `display`.
9. **Actions an element lists.** From its action names (GetName, not GetActions' localized labels), ignoring case, its
   interfaces and states: `invoke` for a press (click, press, activate, jump, open), toggle, select or expand path;
   `toggle` on an element that toggles; `expand` and `collapse` on an expandable element with 'expand or contract',
   expand or collapse, and `expand` on a combo box or menu button; `select` where the parent has Selection or Table;
   `setValue` for EditableText on an editable element or a Value with a range; `focus` on a focusable Component outside
   GTK 4, and in Qt only with its SetFocus action; `scrollIntoView` inside a scroll pane, viewport or document in
   toolkits known to implement ScrollTo, Gecko alone so far.
10. **Acting.** `invoke` runs the first press action, else selects, else expands or collapses, and names the pattern
    that ran: Invoke, Toggle, SelectionItem or ExpandCollapse; GTK 3's cells therefore run 'activate'. `toggle` runs a
    toggle or press action; `expand` and `collapse` change the state only when it differs; `select` is the parent
    table's `AddRowSelection` of the element's row, else the parent's `SelectChild`, with no call on a selected element;
    `setValue` focuses first outside menus and popups, a failed focus not stopping it, then `SetTextContents` (Value)
    or sets a number inside its range (RangeValue); `focus` is GrabFocus (SetFocus); `scrollIntoView` is `ScrollTo`
    anywhere (ScrollItem). The element is read again before (stale when gone or renamed) and after (the effect). A false
    answer is `-32000` naming the action; at-spi2-atk's DoAction is always true, so the read after gives its effect; an
    action the element does not list is `-32000` naming those it lists. No synthesized input.
11. **Refs.** A ref names a bus name and path the helper listed, in walk.rs's table, under its tag and the epoch. One
    whose name left the bus, whose object is gone or defunct, or whose role or name changed is stale.
12. **Code.** The agent library's `tree` holds the methods' params, `walk.rs`, `refs.rs` and `atspi.rs` (the rules),
    `atspi/replies.rs` (the bodies' decoding), `atspi/source.rs` (the walk's source over a `Bus` trait, and `Reads`,
    which connects again after a closed connection with refs of a new tag) and `atspi/fake.rs` (a fake desktop and a
    bus that answers from a script, for the tests and the fuzz target). The executable's `accessibility/linux.rs` is
    the zbus `Bus`, beside `windows.rs` and `macos.rs`, and `helper/linux.rs` the helper and its start, whose
    `Helpers::ask` answers a locked screen before the helper; it re-exports the library's walk with the walk's tests,
    which drive it through UIA's rules.
13. **Host.** `GuestAgent.accessibilityTree(_:epoch:display:)` takes the size the worker shows, which the runner reads
    before it asks. A guest tree without a display takes that size and may have no box, else it breaks the protocol;
    the host's model, MCP output and the CLI's schema keep a display. Amended 2026-11-05 (FX-131): a machine without a
    display asks its agent all the same, with no size, so a Linux guest without a desktop says so with its `-32007`;
    a tree with a display of its own keeps that size, and one without fails with `ServiceError.elementsWithoutAScreen`,
    as nothing gives it one. Group run 10's CloudImages machines read "no display in a window" instead, from the
    display read before the agent. MCP's `screen_elements` still answers that a machine without a display has none,
    as its boxes are in a display's coordinates. A Linux guest's `-32008` has no sign-in, since
    `vm sign-in` refuses Linux: at a login screen it says to restart the machine; with nobody yet, most often the
    seconds before the autologin, it is temporary and says to try again in a few seconds, then to restart; when locked
    it says to unlock it at the machine's window. `ServiceError.guestNotSignedIn` carries `loginScreen` from the
    agent's data, and it and `guestScreenLocked` carry the system, which `naming(_:system:)` takes from osmatesd's
    record of the machine. Telling the two unsigned cases apart keeps an agent that
    reads right after `vm start` from restarting a machine about to sign in. The tools and the CLI name AT-SPI and say
    a Linux Wayland desktop gives no boxes.
14. **Untrusted data.** `agent_atspi_replies` reads seven bytes of scope, budget and screen, then answers each call of a
    tree, of actions on the first elements that list any and of a subtree by ref with the next error name, timeout or
    D-Bus body of any bytes from its input, which `replies.rs` decodes as it decodes the real bus's; it fails on a
    panic, an overflow, a box outside the display, a string past its cut, an answer past `MAX_ANSWER`, a ref of another
    tag or two focused elements. Its seeds are a fake desktop's answers to the same calls. zbus's reading of message
    headers has no target: it runs as the account whose programs write those bytes, and what the helper gives root
    crosses the helper's wire (`agent_helper_wire`) and the host's checks.
15. **Suite.** `IntegrationTests.LinuxDesktop` reads Thunar (its files in Detailed List) and Settings Manager 10 times
    each for their counts and medians, keeps both full reads for `ElementReadBudgetTests`, checks boxes against OCR
    before and after a resize, runs each action on an element that lists it and reads again for its effect (a GTK 3
    toggle cell in the autostart list of Session and Startup, `xfce4-session-settings`; File System's folders in
    Thunar's Tree pane), checks `-32000`, `-32010`, both Linux `-32008` words and a stopped app, runs AG-26's lean reads
    on Thunar, and reads GNOME's and KDE's desktops on Wayland, whose fixtures set IsEnabled, at the size shown before
    and after a resize. The toggle cell is not zenity's checklist: Debian 13's zenity (4.1.90) is GTK 4, whose check
    buttons list no AT-SPI action; the suite records that zenity's check box lists no `toggle`.

## Not chosen

- Reading the tree as root: the accessibility bus admits root, but its address comes from the session bus, which refuses
  root under dbus-daemon and dbus-broker, or from X11's root window, which needs an X client with the user's cookie and
  does not exist on Wayland; the bus's socket path is the launcher's choice. A policy file admitting root to every
  session bus would change the guest's D-Bus rules for everyone.
- libatspi or GLib through FFI: C libraries in a static musl agent.
- D-Bus by hand, or another D-Bus crate with OSMates' own proxies: code atspi and zbus maintain (QA-10).
- atspi's typed references, roles, states and interfaces: one malformed reference from any app would panic the helper,
  and a GTK 4 switch or a newer state would fail its element.
- zvariant as a dev-dependency beside a Linux-only one: the macOS SBOM would list it (decision 1).
- A replay of the corpus from the executable's tests: SF-10 part 3's crate exists, and `ThreatModelTests` holds every
  agent target to a file in `fuzz/fuzz_targets` and a corpus folder.
- `Properties.GetAll` for every app without a fallback: Qt has none.
- walk.rs's `names_rows` beside the row-cell rule: two rules for one row, and `names_rows` takes a text child, which a
  GTK 3 row cell does not have.
- `scroll_into_view` for every toolkit but GTK: Qt has no ScrollTo either, so its elements would list an action that
  always fails.
- `atspi-connection`: event registration the walk does not use. zbus on tokio: a second runtime and more crates.
  `zbus::block_on`: hidden from zbus's documentation.
- `Cache.GetItems`: it reads a whole app whatever the budget and deadline, comes in two signatures, and GTK 3 apps on
  Debian 13 answer it UnknownMethod.
- GetActions' names for matching: they are localized labels.
- `Selection.SelectChild` for a table's cells: GTK 3 refuses it in a view of more than one column.
- zenity's checklist as the suite's toggle cell: Debian 13's zenity is GTK 4 (decision 15).
- The first ACTIVE window as the active window: xfwm4's own childless window is ACTIVE too.
- Opening a Settings Manager item through its search field's 'activate': nothing handles that signal; Return is a key
  press, which this item does not synthesize.
- X11's `_NET_CLIENT_LIST_STACKING` for the window order: AT-SPI has no window id to match, and Wayland has no such
  list. The default scope needs only the active window.
- Boxes relative to their window on Wayland: `input_actions` would click the wrong place. The compositors' own D-Bus
  APIs for window positions are each desktop's private interface; a Wayland client in the helper would still learn no
  window position.
- Setting IsEnabled from the agent: it would change the person's setting.
- Each app's default action for `invoke`: GTK 3's cells list 'expand or contract' first.
- The guest's own word for its system in a `-32008`'s words: osmatesd knows the machine's system from its record.

## Consequences

- Agents find a Linux desktop's controls by role and name and act on them without pixels, on the same tools, params,
  refs and errors as Windows and macOS. AG-26's read modes work on Linux trees unchanged.
- The Linux agent grows to 3,270,720 bytes, about 2 MiB more, and its SBOM by 52 crates, all MIT or Apache-2.0 and held
  to the license policy at every build. The Windows and macOS agents' dependencies and SBOMs stay the same; their
  code changes only where the walk is shared (a tree's optional display, the deepest focused element).
- A process of the user's runs while trees are read and for 10 minutes after; a cold read pays its start and two bus
  connections. Processes of the same user can stop or trace it, which costs only that user's own reads.
- `screen` lists windows another window covers, since AT-SPI has no stacking order; `focused` is unaffected.
- GTK 4's check boxes list no action, since GTK 4 gives a check button no AT-SPI action of its own; agents click what
  `screen_text` finds. A known issue says so.
- Elements on a Wayland desktop and in GTK 4 apps have no box; agents act on them by ref or click what `screen_text`
  finds. A known issue says so.
- Only Gecko's elements list `scroll_into_view` so far.
- Xfce Settings Manager's icons and Thunar's icon and compact views list no items, since exo's accessible does not load
  on GTK 3; agents use Thunar's Detailed List, or click what `screen_text` finds. A known issue says so; the case goes
  to exo upstream.
- Apps that register only while IsEnabled is true (Qt, Firefox) need the desktop to set it, as LX-03's Xfce does.
- A long list that manages its descendants and is scrolled far down spends element budget on the rows above; `scope:
  element` on it with a larger budget reads further.
- The tree's plain Rust is the library's: a change to the walk shows in the fuzz crate's build.
