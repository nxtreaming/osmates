---
status: accepted
date: 2026-11-02
---

# ADR-0146: Agents read a Linux desktop's controls through AT-SPI, in a helper that runs as the signed-in user

## Context

ADR-0058 gave agents a Windows guest's controls through UI Automation and ADR-0081 a macOS guest's through AX, on one
walk, one table of refs and one queue. A Linux guest still answered `-32007`. ADR-0136 makes a desktop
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
  to GetAll. GetAll of Application failed on every app measured, GTK 3 and Gecko alike.
- `Component.GetExtents` gives screen, window or parent coordinates. On Wayland no client knows where its windows are:
  GTK 3 puts every toplevel at a fake (0, 0), and Qt and Gecko count from it too, so their window positions are their
  screen ones. GTK 3's start at the window's whole surface, the invisible margins it draws a shadow in included. GTK 3
  places a popup, as an open menu or combo box list, in that fake space where it shows next to its toplevel, but its
  window positions count from the popup's own corner (`gtk_widget_accessible_get_extents`).
- GTK 4, on every display server, answers (0, 0) for a screen position. For a window position
  (`gtk_at_spi_translate_coordinates_from_accessible`) it adds up each widget's corner within its parent
  (`gtk_widget_accessible_get_bounds`), but GTK places a child from its parent's content box, inside the parent's
  border and padding, which the sum leaves out; GTK 4.18 and main add up the same way. In measurements zenity's
  checklist on Debian 13 and on Omarchy came 22 to 25 logical pixels left of and 12 to 41 above where it shows, the
  window itself in place. GTK 4 also answers NotSupported to GrabFocus and ScrollTo; GTK 3 leaves ScrollTo
  unimplemented, and Qt has no ScrollTo. Gecko's ScrollTo works.
- Where a window is, each Wayland desktop says through its own documented interface:
  - Hyprland: its request socket, `$XDG_RUNTIME_DIR/hypr/<instance>/.socket.sock`, answers `j/clients` with each
    window's place and size in the layout's logical pixels, without the margins, its process, title, workspace and
    monitor, and `j/monitors` with each monitor's place, mode, scale and active workspaces. Its wiki asks for one
    connection per request, closed at once, since Hyprland serves the socket synchronously.
  - KDE Plasma 6: KWin loads a script through `org.kde.kwin.Scripting.loadScript` on the session bus and runs it
    through the script's own object. Its scripting API (develop.kde.org/docs/plasma/kwin/api) lists each window's
    client and buffer geometry, process, caption, minimized state and virtual desktops, and each output's name,
    geometry and scale, in logical pixels; `callDBus` calls any D-Bus method from the script.
  - GNOME tells no other program where windows are: mutter's `org.freedesktop.a11y.Manager` names only the window
    under the pointer, and only to Orca's connection, and `org.gnome.Shell.Introspect` gives no positions and answers
    only GNOME's portal. A GNOME Shell extension sees every window through mutter's Meta API: `Meta.Window`'s frame,
    client and buffer rectangles, process, title and workspace (gjs.guide documents how). Extensions name the GNOME
    versions they run on, and the Shell loads one it found at its start once the account's `enabled-extensions` names
    it, which `gnome-extensions enable` does. mutter counts in logical pixels in its logical layout mode and in the
    display's pixels in its physical one, which `DisplayConfig.GetCurrentState` names.
  - GNOME's AT-SPI inspector, Accerciser, places GTK 4's positions the same way: a window's origin from Wnck on X11, a
    KWin script or a Shell extension of its own, matched by title.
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

- walk.rs, refs.rs and queue.rs are plain Rust behind a `Source`; uia.rs and ax.rs keep each system's rules, tested on
  the Mac with fake trees. The resident helper's wire is shared.
- The Linux agent is a static musl executable that runs as root, 1,191,664 bytes in a recent release build, with serde,
  serde_json, sha2 and libc and no async runtime. Its crates go into the app's SBOM, held to the license policy at every
  build, and `IntegrationTests.Acknowledgments` holds each agent's crates to `cargo tree`'s.
- The parser fuzz tests gave the agent a library of the parsers its fuzz crate reads, and `osmates-agent/fuzz`.
- The desktop agent finds seat0's graphical session and its user with logind, builds that user's environment from the user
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
   the desktop environment of ADR-0136, a process group of its own and one end of a socket pair as its standard input and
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
   windows that contain a menu), the active window, the other windows in the registry's order, desktop frames last; with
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
   Elements that do not show are left out with their subtree unless `offscreen`. In measurements batches took a quarter to a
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
8. **Boxes.** A box is in the screenshot's pixels, and a size below zero is no box. A GTK 4 app's elements have none,
   since its positions within its window leave out its containers' border and padding, and no `GetExtents` is asked
   of them.
   - On X11 it is the screen extents, clipped to the X screen, whose size `xrandr --current` gives at each read and
     action: the screenshot's pixels at scale 1, also after a resize. In measurements the boxes held the screenshot's
     OCR lines and window boxes included the window manager's frame.
   - On Wayland it is the screen extents, which count from the toplevel's fake (0, 0) and keep its popups in place,
     from where the desktop shows that toplevel, read once a request through the desktop's own interface. On Hyprland:
     `j/clients` and `j/monitors` on its request socket, a window shown when mapped, not hidden in a group and on its
     monitor's active or open special workspace. On KDE Plasma 6: a script written to a file only the user reads,
     loaded under a name of its own, run once and unloaded, reports each window's title without KWin's additions
     (`captionNormal`, from Plasma 6.2), client and buffer geometry, whether it shows on the current virtual desktop and
     activity, and each output, through `callDBus` to the helper, which answers only KWin's own connection. On GNOME:
     the Shell extension of OSMates' Ubuntu desktop ([ADR-0234](0234-ubuntu-desktop-from-the-cloud-image.md)) answers
     `com.osmates.WindowPlaces.Windows` with each window's client and buffer rectangles and whether it shows on the
     active workspace, and `GetCurrentState` gives mutter's outputs and units. Another Wayland desktop, or a GNOME
     without the extension, gives no box.
   - The window is the one of the element's process titled as its toplevel's name, white space folded, whose size is
     the toplevel's own: equal on a desktop that counts logical pixels, as toolkits do, and 1, 2 or 3 times it on one
     that counts the display's pixels, as mutter's physical mode does, within a pixel either way.
     GTK 3's positions start at the window's whole surface, so its window is the buffer rectangle where the desktop
     gives one; Hyprland gives none, and a GTK 3 window with a shadow there matches nothing. The match runs over every
     window the desktop has, shown or not, since a toolkit lists a window on another workspace or minimized as a shown
     one: no match, two, or one the desktop does not show is no box. A toplevel read in the same batch places itself;
     an element read by ref reads its toplevel's name and extents first.
   - On Wayland the tree's `display` is display 0: the output whose EDID names port 0
     ([ADR-0226](0226-displays-extend-one-desktop.md)), else the desktop's only output, in its own pixels. A desktop
     that names no windows or no such output gives a tree without `display`, its elements without boxes, and no
     `GetExtents` is asked. In measurements on Omarchy a GTK 3 window's controls held their OCR lines.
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
    `atspi/replies.rs` (the bodies' decoding), `atspi/places.rs` (where the desktop shows each window: the match, the
    offset and the desktops' answers' decoding), `atspi/source.rs` (the walk's source over a `Bus` trait, and `Reads`,
    which connects again after a closed connection with refs of a new tag) and `atspi/fake.rs` (a fake desktop and a
    bus that answers from a script, for the tests and the fuzz target). The executable's `accessibility/linux.rs` is
    the zbus `Bus`, beside `windows.rs` and `macos.rs`, with `accessibility/linux/places.rs`, which asks each desktop
    where its windows are, and `helper/linux.rs` the helper and its start, whose
    `Helpers::ask` answers a locked screen before the helper; it re-exports the library's walk with the walk's tests,
    which drive it through UIA's rules.
13. **Host.** `GuestAgent.accessibilityTree(_:epoch:display:)` takes the size the worker shows, which the runner reads
    before it asks. A guest tree without a display takes that size and may have no box, else it breaks the protocol;
    the host's model, MCP output and the CLI's schema keep a display. Updated 2026-11-05: a machine without a
    display asks its agent all the same, with no size, so a Linux guest without a desktop says so with its `-32007`;
    a tree with a display of its own keeps that size, and one without fails with `ServiceError.elementsWithoutAScreen`,
    as nothing gives it one. CloudImages machines read "no display in a window" instead, from the
    display read before the agent. MCP's `screen_elements` still answers that a machine without a display has none,
    as its boxes are in a display's coordinates. A Linux guest's `-32008` has no sign-in, since
    `vm sign-in` refuses Linux: at a login screen it says to restart the machine; with nobody yet, most often the
    seconds before the autologin, it is temporary and says to try again in a few seconds, then to restart; when locked
    it says to unlock it at the machine's window. `ServiceError.guestNotSignedIn` carries `loginScreen` from the
    agent's data, and it and `guestScreenLocked` carry the system, which `naming(_:system:)` takes from osmatesd's
    record of the machine. Telling the two unsigned cases apart keeps an agent that
    reads right after `vm start` from restarting a machine about to sign in. The tools and the CLI name AT-SPI and the
    Wayland desktops that give boxes.
14. **Untrusted data.** `agent_atspi_replies` reads seven bytes of scope, budget and screen, then answers each call of a
    tree, of actions on the first elements that list any and of a subtree by ref with the next error name, timeout or
    D-Bus body of any bytes from its input, which `replies.rs` decodes as it decodes the real bus's; it fails on a
    panic, an overflow, a box outside the display, a string past its cut, an answer past `MAX_ANSWER`, a ref of another
    tag or two focused elements. Its seeds are a fake desktop's answers to the same calls. zbus's reading of message
    headers and `places.rs`'s reading of the desktops' answers have no target: they run as the account whose programs
    write those bytes, `places.rs` takes only finite places inside the layout's coordinates, at most 512 windows and
    titles cut where names are, and what the helper gives root crosses the helper's wire (`agent_helper_wire`) and the
    host's checks.
15. **Suite.** `IntegrationTests.LinuxDesktop` reads Thunar (its files in Detailed List) and Settings Manager 10 times
    each for their counts and medians, keeps both full reads for `ElementReadBudgetTests`, checks boxes against OCR
    before and after a resize, runs each action on an element that lists it and reads again for its effect (a GTK 3
    toggle cell in the autostart list of Session and Startup, `xfce4-session-settings`; File System's folders in
    Thunar's Tree pane), checks `-32000`, `-32010`, both Linux `-32008` words and a stopped app, runs the lean reads of ADR-0142
    on Thunar, and reads GNOME's and KDE's desktops on Wayland, whose fixtures set IsEnabled, at the size shown before
    and after a resize: KDE's Qt apps and Firefox on GNOME with their named elements inside their OCR lines' boxes,
    GNOME's GTK 4 apps without boxes. On Omarchy a GTK 3 window's controls lie inside their OCR lines alone, beside a
    second window, after it moves into the first one's place and after a resize, and zenity has no box. The toggle cell
    is not zenity's checklist: Debian 13's zenity (4.1.90) is GTK 4, whose check buttons list no AT-SPI action; the
    suite records that zenity's check box lists no `toggle` and no box.

## Consequences

- Agents find a Linux desktop's controls by role and name and act on them without pixels, on the same tools, params,
  refs and errors as Windows and macOS. ADR-0142's read modes work on Linux trees unchanged.
- The Linux agent grows to 3,270,720 bytes, about 2 MiB more, and its SBOM by 52 crates, all MIT or Apache-2.0 and held
  to the license policy at every build. The Windows and macOS agents' dependencies and SBOMs stay the same; their
  code changes only where the walk is shared (a tree's optional display, the deepest focused element).
- A process of the user's runs while trees are read and for 10 minutes after; a cold read pays its start and two bus
  connections. Processes of the same user can stop or trace it, which costs only that user's own reads.
- `screen` lists windows another window covers, since AT-SPI has no stacking order; `focused` is unaffected.
- GTK 4's check boxes list no action, since GTK 4 gives a check button no AT-SPI action of its own; agents click what
  `screen_text` finds. A known issue says so.
- Elements have boxes on X11, on Hyprland, on KDE Plasma 6 and on the GNOME of OSMates' Ubuntu desktop, outside GTK 4.
  GTK 4 apps, which are most of GNOME's, give none until GTK counts its window positions from each container's
  content box. Another Wayland desktop, a GNOME without OSMates' extension, as one made before it or by another app, a
  window that another window of its program matches in title and size, shown or not, and a GTK 3 window with a shadow
  on Hyprland give none either; agents act on those by ref or click what `screen_text` finds. A known issue says so.
- A read on KDE Plasma loads, runs and unloads a script in KWin, and a read on GNOME asks OSMates' extension in the
  Shell; any program of the user can ask that extension where the user's windows are.
- The extension names GNOME 50, Ubuntu 26.04's: a later GNOME takes it once it is checked there and named.
- Only Gecko's elements list `scroll_into_view` so far.
- Xfce Settings Manager's icons and Thunar's icon and compact views list no items, since exo's accessible does not load
  on GTK 3; agents use Thunar's Detailed List, or click what `screen_text` finds. A known issue says so; the case goes
  to exo upstream.
- Apps that register only while IsEnabled is true (Qt, Firefox) need the desktop to set it, as ADR-0136's Xfce does.
- A long list that manages its descendants and is scrolled far down spends element budget on the rows above; `scope:
  element` on it with a larger budget reads further.
- The tree's plain Rust is the library's: a change to the walk shows in the fuzz crate's build.

## Alternatives

- Reading the tree as root: the accessibility bus admits root, but its address comes from the session bus, which refuses
  root under dbus-daemon and dbus-broker, or from X11's root window, which needs an X client with the user's cookie and
  does not exist on Wayland; the bus's socket path is the launcher's choice. A policy file admitting root to every
  session bus would change the guest's D-Bus rules for everyone.
- libatspi or GLib through FFI: C libraries in a static musl agent.
- D-Bus by hand, or another D-Bus crate with OSMates' own proxies: code atspi and zbus maintain .
- atspi's typed references, roles, states and interfaces: one malformed reference from any app would panic the helper,
  and a GTK 4 switch or a newer state would fail its element.
- zvariant as a dev-dependency beside a Linux-only one: the macOS SBOM would list it (decision 1).
- A replay of the corpus from the executable's tests: the parser fuzz crate exists, and `ThreatModelTests` holds every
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
  press, which this decision does not synthesize.
- X11's `_NET_CLIENT_LIST_STACKING` for the window order: AT-SPI has no window id to match, and Wayland has no such
  list. The default scope needs only the active window.
- Positions from the toplevel's corner taken as boxes on Wayland: `input_actions` would click the wrong place, and a
  Wayland client in the helper would still learn no window position.
- Window positions (`ATSPI_COORD_TYPE_WINDOW`) on Wayland: GTK 3 counts those in a popup from the popup's corner,
  which no desktop names, so an open menu's items would land on the toplevel's corner.
- A match among the shown windows only: a window on another workspace, minimized or behind a group's tab would take
  the place of a shown one of its program with its title and size.
- A window's place guessed from the screenshot, its controls' names matched to OCR lines: wrong where windows overlap or
  names repeat, and nothing a desktop says.
- mutter's `QueryPointer`: it names only the window under the pointer, and mutter answers only Orca's connection.
- KWin's `queryWindowInfo` and `getWindowInfo` over D-Bus: the first waits for a click on the window, the second needs
  a window's id, which only a script lists.
- The KWin script's output from the journal, as Accerciser reads it: the journal is the system's log, open to more
  than the helper; `callDBus` hands the report to the helper alone.
- `hyprctl -j clients`: the same answer through one more process each read.
- GTK 4's window positions from where EWMH or the compositor shows its window: the window lands in place and its
  controls tens of pixels off, as GTK leaves out its containers' padding.
- Window positions for GTK 3, Qt and Gecko on X11: their screen positions need no match.
- Setting IsEnabled from the agent: it would change the person's setting.
- Each app's default action for `invoke`: GTK 3's cells list 'expand or contract' first.
- The guest's own word for its system in a `-32008`'s words: osmatesd knows the machine's system from its record.

## Amendments

- This decision changes [ADR-0058](0058-windows-accessibility-tree.md): point 1 (Linux answers both methods, and a tree may come without
  `display`, then without boxes), point 2 (where Linux reads them), point 6 (Linux's coordinates), point 7 (AT-SPI's
  actions, and at most one element a read is focused, the deepest, for every source), point 9 (the Linux helper's
  life), point 10 (a tree without a display takes the size the worker shows; a Linux guest's `-32008` words, from
  osmatesd's record of the machine's system), point 11 (AT-SPI's roles) and point 12 (the tools' text);
- This decision changes point 13 of [ADR-0081](0081-macos-accessibility-tree.md): Linux reads AT-SPI through the same walk and answers
  `-32007` only without a desktop, a session bus or an accessibility bus; the walk, refs, the methods' params and
  AT-SPI's rules and source are the agent library's `tree`, and the executable keeps the walk's tests, UIA's and AX's
  rules and every system's calls. Point 9's naming of unnamed rows stays AX's: the AT-SPI source names a GTK 3 row
  cell by its own rule;
- This decision changes point 9 of [ADR-0136](0136-debian-desktop-creation-with-xfce.md): the greeter's
  `-32008` carries `loginScreen` in its data, which tells it from nobody before the autologin;
- This decision changes point 3 of [ADR-0234](0234-ubuntu-desktop-from-the-cloud-image.md): the GNOME desktop's seed
  writes OSMates' Shell extension, and the session script enables it at each login;
- This decision changes points 2, 7 and 8 of [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): a parser that runs as
  the account whose programs write its bytes, and whose results reach a more privileged process only across a
  boundary with its own target, may have no target of its own; the agent's target `agent_atspi_replies` is in
  `osmates-agent/fuzz` with its corpus in `fuzz/corpus/agent_atspi_replies`; the library gains `tree` and the
  `fuzz` feature, which gives the fuzz crate's build of it zvariant; `agent-replies` gains trees without a display.

- Points 9, 10 and 15 are amended on 2026-11-18, from GTK 3.24's code (`gtkcellaccessible.c`,
  `gtkbooleancellaccessible.c`, `gtktreeviewaccessible.c`). A tree view cell's 'activate' emits the view's
  row-activated for its row and leaves the cursor and the selection as they were; Thunar opens its selected rows at
  row-activated, so `invoke` on a row opened the row selected before. `invoke` on a GTK 3 tree cell now runs GrabFocus
  first, which sets the view's cursor on the cell and selects its row alone, as a click does, and fails when GrabFocus
  answers false. A boolean cell's 'toggle' runs that same 'activate', and its 'edit' emits a signal the view does not
  have, so no AT-SPI call toggles it: the cell lists no `toggle` and still reads checked or not. GTK's own way is
  `focus`, which puts the view's cursor on the cell, then Space, which an agent sends with `input_actions`; the
  agent still synthesizes no input. The suite toggles Session and Startup's cell that way, and runs `toggle` on a
  GTK 3 check button instead, Prompt on logout on that window's General tab, which its 'click' toggles.
