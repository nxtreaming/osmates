---
status: proposed
date: 2026-10-24
---

# ADR-0074: Held input ends with its caller and background windows wait for the person

## Context

The runner keeps one book of the keys and buttons callers' actions leave down and lets go of all of them at a
pause and when osmatesd goes away (ADR-0054 point 6). A request reaches the worker without its caller, and osmatesd
sets no cancellation handler on its clients' XPC sessions, so an `osmates mcp` killed during `hold_key`, or one that
ends after a `key_down` or `left_mouse_down` it never let up, leaves them down until another caller lets them go, the
machine pauses or osmatesd restarts. An XPC session is invalidated when either end disconnects (`xpc/session.h`), and
one CLI process or `osmates mcp` keeps one session with osmatesd until it exits or osmatesd does. osmatesd answers each
message in a Task of its own, so a release started from the session's end can overtake a `key_down` of the same
session that is still on its way, and `xpc/session.h` says nothing of the order of a session's messages and its end.

Of 43 `keyboard-wake` results recorded since 2026-10-17, 7 failed, 5 of them on an extra move, main's build among
them: the keys arrived once each and in order, and the window recorded the move two or three times, in 6 phases. 4 of
them were on Windows' defaults after 10 idle minutes, with no port suspended and the display turned on again by the
input, and 2 in the second round with selective suspend. The repeats took three shapes: the same point again after the
move; the previous round's point after the keys and before the move; and the point before the keys. The window counted
WinForms' `MouseMove`, that is `WM_MOUSEMOVE`. Windows makes that message from a flag on the thread's input queue when
the thread retrieves messages, and sets the flag itself when a window is shown, hidden or moved, so it can come with no
input and with the pointer where it already was (Microsoft's Old New Thing, "Why do I get spurious WM_MOUSEMOVE
messages?"). A low-level mouse hook is called for every mouse input event about to be posted to a thread's queue.

The tablet answers GET_REPORT with its current report. HID 1.11 section 7.2.1 says the request is useful at
initialization for absolute items, is not meant for polling, and that recurring Input reports use the Interrupt In
pipe. Windows returns an `IOCTL_HID_GET_INPUT_REPORT` answer to its requester, while mouhid reads the interrupt reports
in order, and the system opens mouse collections for its exclusive use.

On 2026-10-20 a machine window the DisplayControl suite started from the CLI got 17 presses of S and a Command
from the person, who was typing in another app. A worker starts inactive and orders its window front without making it
key, in front of every window but the active app's key window. Capture is the display's focus in the key window while
the machine runs (ADR-0048 point 5), the display was the window's first responder from the start, and a worker that
becomes active makes its window key. So any activation of a worker captured: a click on a window that appeared under
the pointer, whose activating click reaches no guest; macOS choosing the app of the next window when the app in use
quits or hides; or Command-Tab. The evidence does not say which one it was. Released, the window's keys reach its
menus, where ⌘W hides the window, ⌘R starts a stopped machine and ⇧⌘R asks the guest to shut down.

## Decision

1. **Callers.** osmatesd gives each client XPC session an `InputCaller` when it accepts it, on any of its Mach
   services; a client cannot name itself or another. Input requests to a worker carry the caller beside the input's
   origin. An agent's session's input passes its `AgentGate` first, which holds it to the session's grants and lease
   ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 3): the lease decides who may change a machine,
   the caller whose keys go up when it ends. The machine's window is one more caller, for Send Keys and, on the engine,
   the person's keys and buttons; OSMates' own presses, as signing in and a macOS set-up's typing
   ([ADR-0080](0080-macos-creation-installs-guest-agent.md)), are another, so they never count
   as the person's.
2. **The book.** The runner books which callers hold each key and button. A key or button down adds its caller; an
   up from any caller lifts it for all, since the guest has one key.
3. **A caller's end.** osmatesd counts a session's input requests from the moment it receives each to its reply. When
   the session has ended, its process having exited or closed it, and its last input request has replied, osmatesd
   tells each worker it sent a key or button down to; a request that still arrives after the end does the same once it
   replies. The worker lets go, in its next input turn, of the keys and buttons that only that caller held, each on its
   own and a button where the pointer is, as ADR-0054 point 6 does. Keys another caller or the person holds stay down.
   osmatesd bounds the call as input, after the input queued ahead of it
   ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) point 14).
4. **Everyone's end.** A pause, an agent's lease that stops driving the machine
   ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 9) and osmatesd's end let go of every caller's keys
   and buttons as before, but those only the window holds: they are the person's, which capture's end lets go.
5. **Input in flight.** A session's end ends its agent's lease
   ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 9), and every end of a lease stops the agent's
   input in flight ([ADR-0085](0085-the-agents-pointer-and-taking-control.md) point 5): what had not reached the guest
   never does, and what it got goes up with the machine's release. Input of a caller without a lease, such as the
   command line, and an agent's input that reaches the worker after its lease ended, run to their end within
   ADR-0066's budget and go up at the caller's end (point 3). A session that closes its standard input gets its calls'
   answers first, so only a killed `osmates mcp` loses input.
6. **A window opened in the background.** A machine's window that opens without the person asking for it opens released:
   the display area has the focus, not the display. Whatever makes it key, a click, Command-Tab, Mission Control, the
   Window menu or macOS choosing the next app, captures nothing. Until the person comes to it, the window drops the keys
   AppKit hands it, before the menus, so a key meant for another app reaches neither the guest nor the worker's
   commands. A window whose machine stops first keeps dropping them, so Return or ⌘R typed for another app does not
   press its Start.
7. **The person's attention.** A mouse down in the window or its child windows while the window is key, a click on
   the worker's Dock icon, Machine > Capture Keyboard, and osmatesd's request to show the window give the window the
   person's attention for the worker's life. The click that makes the window key only does that (ADR-0048 point 8); a
   click into the display of the key window captures, so a window opened in the background takes two clicks to type
   in. The display takes the focus only from the person, so a window whose display has it has their attention.
8. **Shown for the person.** The library asks osmatesd to show the window, then yields activation, for Show Window, also
   while the machine stops, and for its Start, only while OSMates is the active app, as NSApplication says; a stopped
   window's Start asks it for the new worker before it hands over when the person came to that window, and else the new
   window waits for a click too. The worker answers once the window has the person's attention and, if it had none, the
   display's focus, also when the window is made after the request, so these windows open captured as before. A request
   that fails still yields, and the window waits for a click; osmatesd gives the worker 10 seconds, as for its other
   quick answers ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) point 14). Only the app and a machine's
   worker may ask: an agent's session and the command line are refused. A start without a window
   (`vm start --no-window`, [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) point 13) opens none until the
   person asks for it, and a window the person asked for before it was made shows when it is.
9. **Saying so.** A worker that becomes active while its window lacks the person's attention shows "Click in the
   window to type in “dev”." for 2.5 seconds, which VoiceOver reads, and logs the app that was active before it.
10. **keyboard-wake.** Its recorder runs a low-level keyboard hook and a low-level mouse hook on a thread of their own
    beside the window. The hooks and the window add their lines to one list, and every 100 ms the window appends the new
    ones to its file outside the list's lock, so a hook returns at once and a read between inputs sees the whole file.
    The window gets each key once, in order, and exactly one move, at the display's point within 2 pixels of its own
    screen; the move may come before, between or after the keys, since Windows makes `WM_MOUSEMOVE` when the window
    retrieves its messages. The hooks see exactly one move: a tablet report the guest takes twice lands where the
    pointer already is, and Windows makes no second `WM_MOUSEMOVE` for it. The rest of what the hooks saw is a note.
    The step reads the lines again a second after they settled, so a late repeat fails too.
11. **The probe.** On a clone whose display turned off after a minute without input, keys and a move went in once the
    display was off: 42 rounds on Windows' defaults, 36 with HID selective suspend on, 16 short rounds of the second
    round's shape and the step's three, 92 of them read whole. No round repeated the window's move. Each round the
    guest took one tablet report and the hooks saw one move, not injected; no GET_REPORT reached the tablet; in 15
    rounds the hooks saw the move before a key's release, as Windows reads the keyboard and the tablet apart, and in
    one the window got it between the keys. The step itself, on this build and a fresh clone, then repeated the
    window's move once on Windows' defaults, at the target after the keys, while the hooks saw each key go down and up
    once and one move. One repeat without the count of reports taken does not show the cause, so the step judges the
    keys and the window's moves by the hooks only once a probe shows repeats with one report taken and one hook move.
12. **GET_REPORT.** The tablet keeps answering with its current report, and the reports that wait for the interrupt
    pipe stay queued. Answering by report type and ID is separate USB request support.

## Consequences

- An agent killed while it holds keys or a button leaves nothing down; the person's keys stay. One agent's session
  drives a machine at a time, and its lease's end lets go of every caller's keys but the person's
  ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 9), so two agents never hold keys on one machine
  together: an agent's process that ends lets go of its keys through both ends, and its caller's end also takes a
  `key_down` still on its way. `IntegrationTests.DisplayControl` runs its sessions one after another.
- A caller without a lease, as the command line, that types for long when its session ends lifts its keys only after
  its typing, up to 39.5 seconds.
- A session that ends while an earlier input to its worker is past its bound and unanswered keeps its keys until
  another caller lets them go, the machine pauses, an agent's lease ends or osmatesd restarts: the release is not
  sent ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) point 14).
- An `osmates mcp` that hangs without exiting keeps its keys until its lease ends, the machine pauses or osmatesd
  restarts, as a person who keeps a key down.
- On Virtualization.framework the person's keys bypass the runner, so a key other than a modifier that the person and
  an ended caller both hold goes up; modifiers stay through the framework's joined flags.
- Machines that the CLI, MCP, tests or agents start never take keys from the app in use: neither the guest nor the
  worker's menus get them until the person clicks in the window. A person who starts a machine with `osmates vm start`
  clicks twice to type in it; windows the library opens are captured as before. Such a window that stops before the
  person came starts its machine again only from a click or the menus, and the new window waits for a click too.
- Command-Tab or Mission Control to such a window shows it released, with the notice; keyboard navigation in it starts
  after a click or Machine > Capture Keyboard from the menu bar.
- On Virtualization.framework the pointer over a key window that is released still reaches the guest, as for any
  released window; the agent pointer cover takes the pointer away while an agent drives.
- `keyboard-wake` no longer fails when the window gets its move before or between the keys. It still fails when the
  window records the move twice, and its notes then say whether the hooks saw the input once or twice; the repeated-move question
  stays unresolved until a probe shows such a repeat. It fails when the hooks see the move twice, as for a report the guest
  takes twice, or not at all, as for a hook Windows removes after its timeout.

## Alternatives
- A caller per process, from its pid and start time: an XPC session already lives as long as its process within one
  osmatesd, and a restart of osmatesd lets go of everything anyway. ADR-0077's agent sessions span XPC sessions
  for their leases, which keep their own watch of the process.
- A caller the client names in its request: a client could name another's and let its keys go.
- Letting go of every caller's input when any session ends: it would lift keys other callers hold.
- Letting go when the session's cancellation handler runs: a `key_down` of the same session still on its way would
  stay down.
- A window that cannot become key until the person comes: the click on a window that just appeared would still make it
  key and capture, and the Window menu, the Dock's window list and Full Keyboard Access could not make it key.
- One click that captures, as before: a stray click on a window that just appeared hands the next keys to the guest.
- Letting a released window's keys reach its menus before the person came: ⇧⌘R typed for another app would shut the
  guest down.
- A nonactivating panel for the machine window: it is a titled window with a toolbar, menus and full screen.
- An accessory app until the person comes: background machines would lose their Dock tile (ADR-0009).
- Yielding activation back when the worker becomes active without the person: Command-Tab cannot be told from macOS's
  own choice.
- The library scene's phase for whether OSMates is the active app: a macOS scene stays active while another app is in
  use, so a Start whose worker came after the person switched apps would show its window for them.
- Ordering a background window behind the person's: people watch agents' machines, and the agent pointer display shows the agent's
  pointer there.
- Raw input for `keyboard-wake`: Windows may coalesce mouse moves there, which would hide a repeated report.
- Accepting any number of window moves without the hooks: a device that sends its report twice would pass.
- Counting the window's moves alone: with each tablet report queued twice by a test patch, the window got one move
  and the hooks two, and the step passed.
- Judging the keys and the window's moves by the hooks before a probe shows a repeat: the step would take a cause no
  run has shown.
- Requiring the move after the keys, by the window or by the hooks: Windows reads the keyboard and the tablet apart,
  and the probe saw the move before a key's release.

## Input cancellation and request costs (2026-10-28)

### Context

On `eba5701`, `aCallersKeysAndButtonsGoUpWhenItsSessionEnds` passed, the killed `key_down` down at 5, 10, 20
and 50 ms. On `e11e29d`, it failed three times, at load 6 to 21: no killed `key_down` went down, and
nothing stayed down. `input_actions` asked osmatesd for the same things at both
trees: the machines, the display's state twice, `perform`, then the wait that verifies.

Between the trees, `a9eb700e` ([ADR-0085](0085-the-agents-pointer-and-taking-control.md)) made every end of an
agent's lease cancel its input in flight, the end osmatesd takes when the session's process exits among them. It also
made the worker's 50 ms pause when input moves between the keyboard and the pointer on Virtualization.framework
([ADR-0035](0035-frames-events-and-input.md) point 4, [ADR-0066](0066-keys-at-a-measured-pace.md) point 5) throw when
cancelled. The test's `left_mouse_down` leaves the input on
the pointer. Read from the code, a kill then gives:

- before the `perform` leaves `osmates mcp`: nothing reaches osmatesd;
- while osmatesd starts the lease: the lease ends, yet the start goes on to show it and send the key, which goes down
  after the handover and up at the caller's end (point 3);
- after the start: the stop reaches the worker while the key waits in the handover, and the key is never sent.

The middle window lasts the start less the exit's latency, a few milliseconds, so only the kill nearest the `perform`'s
send can land in it. That fits the failure on `e11e29d`. So does a path before the `perform` grown past 20 ms, which nothing in the
25 merges between the trees explains. This amendment takes the first reading as inferred. The killed sessions' records
in the audit trail ([ADR-0098](0098-persistent-audit-trail-with-hash-chains.md)) tell the two
apart, and the test now prints them. Run once on main `58ad414` before the change, they fit the first reading
(Measurements); a check of the change is needed to identify the cause.

On the same path:

- A lease's start awaited the session's snapshot, two library reads and the window's answer, then returned the lease
  whether or not it had ended meanwhile. It took the snapshot also for a lease that had already ended, and told the
  window of the lease as it was before the snapshot, so a person's pause meanwhile let the agent's input through.
- End Session or Undo during that snapshot marked the session's snapshots ended before the new one was written, so it
  stayed live and the session's next lease took none.
- osmatesd sent a lease's expiry to the worker from a task of its own, and the worker answers each request in a task of
  its own. A waiting session's lease could reach the window before the expiry's `nil`, which then hid it, and the
  person's touch paused nothing.

What one `input_actions` of one key costs on main `58ad414`, with the lease held:

| | Before | After |
|---|---|---|
| Requests to osmatesd | 5, 3 before the key | 4, 2 before the key |
| Requests to the worker | 4 | 3 |
| Listings of the library | 7 on a spec file's machine, 5 on a library machine | 1 |
| Configuration files read alone | 0 | 5 on a spec file's machine, 3 on a library machine |
| Listings of a machine's snapshots | 4 on a library machine | 0 |

A session's first input added 3 listings (4 on a spec file's machine) and, on a library machine, 2 snapshot listings.
Now it adds 1 configuration file (2 on a spec file's machine) and, on a library machine, 1 snapshot listing. The audit
trail's 2 writes stay.

### Decision

13. **The handover.** On Virtualization.framework, a key after pointer input and pointer input after a key wait 50 ms.
    A stop during that wait sends nothing, and the input stays on the device it was on. It is one more place where
    ADR-0085 point 5's cancelled input ends at once.
14. **What an input call costs.** `input_actions` asks osmatesd for the machines, then once for the display's state,
    which gives both the coordinates' size and the frame the result compares, then once per input step and once for
    the wait that verifies; `screenshot_after` adds one. osmatesd answers an agent's request that names a machine by
    its identifier from that machine's configuration file alone, the gate's, the grants' and the recorder's lookups
    among them. It lists the library only for a name, and counts a machine's snapshots only for a delete's question. A
    lease's start reads the machine and its snapshots once. `VirtualMachineToolboxRequestCountTests` and
    `AgentGateReadCountTests` hold these counts.
15. **A lease's start and the window's copy.** A lease's start checks that its session still holds the lease before it
    takes the session's snapshot, after the snapshot, and again after the window's and the recorder's answers. A lease
    that ended meanwhile is not used. One that ended before the snapshot takes none; one that ended by the check after
    it records no start; one that ends later records its start and then its end. Its request fails with "This
    session's lease of “dev” ended as it started, before this action reached the guest." A snapshot the start took
    ends with the session, unless the session's own release or the lease's expiry ended the lease. A lease the person
    paused while it started reaches the window paused, and its request fails as a paused lease's does. osmatesd sends a
    machine's worker one control message at a time, in the order it decided them, each with the machine's lease as
    osmatesd holds it when the message is queued, so the window ends with osmatesd's lease.
16. **Signposts.** `osmates mcp`, osmatesd and the worker mark the input path with OSSignposter intervals, subsystem
    `com.osmates.OSMates`, category `input-path`. `osmates mcp` has `call`, `lookup`, `display`, `step` and
    `verify`; osmatesd has `request`, `audit`, `library` and `worker`; the worker has `request`, `synthesize` and
    `handover`. Each interval carries OSMates' own name for its request, action or tool, never a client's or a guest's
    text. Instruments and `log stream --signpost` read them; `IntegrationTests.InputPath` gives each phase's median and
    p95.

## Alternatives

Input cancellation and request costs (2026-10-28):

- One request for a whole `input_actions`: each step goes to the runner on its own so that a touch stops the rest
  (ADR-0085), and the requests before the first input took about 5 ms on `eba5701`.
- A copy of the library in osmatesd: every write path and a restart would have to keep it right; one file per request
  is bounded, and its signpost shows its cost.
- Refusing an agent's input in a worker that shows no lease: a `beginControl` that failed would lock the lease's holder
  out.
- A sequence number on each control message, checked by the worker: a restarted osmatesd starts again from zero, and
  the worker's contract changes. One queue in osmatesd keeps the order.
- Making End Session, Undo and a session's end wait for a lease's start before they mark its snapshots: they would wait
  up to the 30 seconds a start waits for its machine.
- A wider kill window in the test: the window stays 0 to 50 ms. The test also starts from the keyboard, and bounds the
  path before the `perform` at 20 ms.

### Consequences

- A killed agent's key, click or typing that had not reached the guest never does.
- `aCallersKeysAndButtonsGoUpWhenItsSessionEnds` kills a `key_down` 0 to 50 ms after it was sent, twice: from the
  keyboard, where at least one goes down and every one goes up, and after a pointer action, where every one that goes
  down goes up. Each kill prints when osmatesd had the call and the `perform`, and the `perform`'s outcome; the 20 ms
  kill's `perform` must have reached osmatesd.
- The session's end, End Session or Undo while a lease starts fails that lease's request. A release or an expiry then
  leaves the session's snapshot live. A killed session's late first request takes no snapshot for Undo to go back to.
- The person's pause while a lease starts fails that lease's request, and the window shows the lease paused.
- A worker that does not answer a control message holds the machine's next ones, as each one alone waited before.
- Each lookup of a machine started from a spec file costs one failed open.
- man log does not document the `log stream` keys of a signpost. `IntegrationTests.InputPath` fails naming the object
  it could not decode, and Instruments' os_signpost instrument reads the same intervals by hand.

### Measurements

Killed sessions of the unchanged test on main `58ad414`, 2026-10-28, load 26 to 53, on the test guest, from osmatesd's
audit records (times in ms from the session's first record; the 0 to 50 ms loop after `left_mouse_down`). The test
failed as on `e11e29d`, with no killed `key_down` in the guest:

| Kill (ms) | osmatesd had the call | Had the `perform` | Session's end | `perform`'s outcome |
|---|---|---|---|---|
| 0 | none | none | 6 | |
| 5 | 6 | 9 | 14 | failed, `controlEnded`, 35 after the `perform` |
| 10 | 6 | 10 | 20 | failed, `controlEnded`, 30 after the `perform` |
| 20 | 5 | 8 | 35 | failed, `controlEnded`, 30 after the `perform` |
| 50 | 24 | 30 | 82 | failed, `controlEnded`, 55 after the `perform` |

osmatesd had every `perform` from the 5 ms kill on, 3 to 6 ms after the call's first request, and each ended with the
session's end before its key went down: the stop in the handover, not a path before the `perform` past 20 ms. The 5 and
10 ms kills' ends reached osmatesd while the lease was still starting (5 and 10 ms after the `perform`), yet gave no
key either: the start's lease reached the window before the end's nil. A key down during the start, the Context's
middle case, is a reading from the code that this run did not show.

The killed-session check records times from the line's send for
`aCallersKeysAndButtonsGoUpWhenItsSessionEnds`, starting from the keyboard and the pointer. It kills at 0, 5, 10,
20 and 50 ms, and records when osmatesd received the call and `perform`, the outcome, and whether the key went down
and up. The measurements distinguish cancellation in the handover after the lease ends from a delay before `perform`.

`IntegrationTests.InputPath.timesTwoHundredKeyPresses` measures 200 calls of `input_actions` pressing Shift on a
held lease on Debian 13 on Virtualization.framework, with 2 vCPUs and 2 GiB. `timesTheFirstKeyOfTwentySessions`
uses the test guest from a spec file: the first press of 20 new sessions, 10 from the keyboard and 10 after a
pointer action. The measurements record the build, machine and load, count, median and p95 in milliseconds for
an existing lease, and first-press median and p95 from the keyboard and pointer, for these phases:

- `osmates mcp`: call, lookup, display, step and verify;
- `osmatesd`: requests (`listVirtualMachines`, `displayState`, `perform`, `waitForDisplay`), audit, library
  (`list`, `machine`, `snapshots`) and worker (`displayState`, `beginControl`, `perform`, `waitForDisplay`);
- worker: requests (`displayState`, `beginControl`, `perform`, `waitForDisplay`), synthesize and handover;
- all processes: line to keys, from a call's begin to its synthesize's end.

With the change, on main `8da8bfb`, 2026-10-29, on the test guest at loads of 6 to 49,
`aCallersKeysAndButtonsGoUpWhenItsSessionEnds` passed ten times in a row:

- osmatesd had the 20 ms kill's `perform` every time, in both loops.
- From the keyboard, 3 or 4 killed `key_down` calls went down and then up in each run.
- Kills that landed while the lease started failed with `controlEnded`, and their key never went down.
- No key stayed down.

That confirms the first reading of the Context: the key stops in the handover, and the path before the `perform`
stays under 20 ms. An earlier series of ten on the same build, at loads up to 515, passed 8. Its two failures, at
loads of 440 and 227, had no `perform` from the 20 ms kill.

`IntegrationTests.InputPath` on the same build:

| Measure | Count | Median | p95 | Load |
|---|---|---|---|---|
| `input_actions` on a held lease (`timesTwoHundredKeyPresses`) | 200 | 204.5 ms | 234.8 ms | 9 to 26 |
| Line to keys on a held lease | 200 | 16.9 ms | 23.8 ms | 9 to 26 |
| First key of a new session from the keyboard, line to keys (`timesTheFirstKeyOfTwentySessions`) | 10 | 68.8 ms | 79.6 ms | not recorded |
| First key of a new session after a pointer action, line to keys | 10 | 125.9 ms | 140.3 ms | not recorded |

That run kept only these totals. Its signpost numbers for each phase listed above are gone, so the phases have no
median or p95 here.

## Amendments

- Amends point 4 of [ADR-0035](0035-frames-events-and-input.md): each input request to a worker names its
  caller, which osmatesd gives every client session.
- Amends point 6 of [ADR-0054](0054-keyboard-shortcuts-and-layouts.md) and its consequence on `hold_key`: what
  a caller holds goes up when that caller's session with osmatesd ends, and what other callers or the person
  hold stays.
- Amends point 5 of [ADR-0048](0048-the-machine-window.md): a window opened without the person's request opens
  released and takes no keys until the person comes to it, also once its machine stopped; and its point 16:
  the Start of a stopped window the person came to asks osmatesd to show the new worker's window before it
  yields activation.
- Amends point 8 of [ADR-0047](0047-library-window-and-machine-creator.md): Show Window and a Start from the
  library ask osmatesd to show the window before they yield activation, and only while OSMates is the active
  app.
- Amends point 11 of [ADR-0059](0059-usb-remote-wakeup.md): `keyboard-wake` takes the window's move before,
  between or after the keys, and low-level hooks must see the move once.
- Amends point 1 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): only the app and a machine's
  worker ask osmatesd to show a window, and an agent's input reaches the worker as its session's caller once
  its gate passed it.
- Points 4 and 5 are amended by [ADR-0085](0085-the-agents-pointer-and-taking-control.md): a lease that stops
  driving lets go through the machine's own release of what it holds, after its input in flight was cancelled.
- Point 5 incorporates ADR-0085's amendment on 2026-10-28, and points 13 to 16 are added: the handover is
  where a stop takes effect, what an input call costs, a lease's start and the window's copy, and the input
  path's signposts. Point 15 amends point 9 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md);
  point 13 amends step 2 of point 5 of [ADR-0085](0085-the-agents-pointer-and-taking-control.md).
- Point 14 is amended by [ADR-0108](0108-input-coordinates-reference-display-frames.md): the requests stay as
  they are, each `perform` carries the frame, and a call refused in `osmates mcp` for its frame ends after the
  display read.
- Point 8 is amended by [ADR-0111](0111-running-machines-in-menu-bar.md): the
  menu bar extra asks macOS to make OSMates active first, a request macOS declined bounces the Dock icon and
  waits 30 seconds for the person's click, and the library checks that OSMates is still active once osmatesd
  answered.
- Point 12 is amended by
  [ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md): the
  HID devices answer GET_REPORT by report type and ID, an input report with its motion and wheel at 0 and a
  feature report as the guest set it.
- Points 1 and 3, and the choice of a caller per XPC session, are amended by
  [ADR-0143](0143-agent-commands-share-mcp-sessions.md): an agent's session is
  one input caller across its XPC sessions, counted in flight across them, and that caller ends with the
  session.
- Point 8 is amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07), and its verification: a Show Window the person asks for, in the library or the menu bar extra,
  that osmatesd refuses no longer yields: it is the library's alert, "The window of <name> could not be
  shown", with the explanation, its machine selected and a search that hid it cleared, and nothing comes
  forward. Only a start's own show still yields when osmatesd refuses it, and that window waits for a click.
  `LibraryModelTests.showWindowThatOsmatesdRefusesStillShows` went with the old answer.
- Point 10 is amended on 2026-11-09: input that wakes the display can have Windows send the window one
  `WM_MOUSEMOVE` where the pointer already stood, which no hook sees: a guest run had the idle click's point
  after the keys, before the move, and the hooks saw one move. The step leaves out one window move at the
  pointer's place before the input, compared in the window's coordinates. A second such move, one at a place
  a hook saw, or one that is also at the requested place, counts.
- Point 16 is amended on 2026-11-10: on the Hypervisor.framework engine the worker's `synthesize` covers each
  request to the USB devices. Its end carries the tablet's reports waiting and taken before and after, whether the
  tablet's port was waking, how long the request waited for the guest to take them, and the time since a hold of
  every vCPU last ended; the `input` category's debug line repeats it. Windows' click took 0.31 s against its
  0.2 s bound, most of it in that wait, right after `control_acquire`'s snapshot held every vCPU.
- Points 10 and 11 are amended on 2026-11-10: `keyboard-wake` judges by the hooks, which Windows calls for every
  input event before it posts it. They must see each key go down and up once, in order, and one move to the
  requested point in the display's pixels, none of it injected and nothing else; the keys and the move may come in
  any order. The window must get the keys once each, in order, and its last move within 2 pixels of the point. Its
  other moves may only be where the pointer stood, before the input or at the point, since Windows makes
  `WM_MOUSEMOVE` there on its own; this takes in the 2026-11-09 amendment's move at the pointer. The runs that failed
  on 2026-11-05, 11-08 and 11-10 had the hooks see each key and one move once, while the window got the pointer's
  place before the move, or the point three times. A report the guest takes twice still fails on the hooks' second
  move, and one that lands off the point on the hooks' place.
- Points 1, 2 and 4 are amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-10: a view of the machine on
  a paired Mac is an input caller of its own, `InputCaller.view`, the person's as the window is. Everyone's end, a
  pause and a lease's stop keep what only person callers hold, the window and views, each let go by its own end; one
  caller can let go of one button, which goes up only when no other caller holds it.

Tests: `CallersHeldInputTests`, `VirtualMachineRunnerTests`, `letsGoOfACallersKeysAndButtonsWhenItsSessionEnds`, `keepsWhatAnotherCallerOrThePersonHolds`, `letsGoOnceTheCallersInputInFlightIsDone`, `showWindowAnswersAfterTheWindow`, `anAgentsSessionEndLetsGoOfWhatItHeld`, `VirtualMachineSupervisorTests`, `tellsOnlyTheWorkersACallerLeftInputDownOn`, `aSessionThatHeldNothingTellsNoWorker`, `aRefusedRequestLeavesNoWorkerToTell`, `showWindowGoesToTheWorker`, `showWindowGoesToAStoppingWorker`, `aCallersEndGoesAsInput`, `aWorkerThatDoesNotShowItsWindowAnswersAtTheQuickBound`, `SessionInputTests`, `PeerRoleTests`, `anAgentSessionsInputPassesItsGate`, `aSessionsInputAndEndReachTheWorkerAsItsCaller`, `onlyTheLibraryAndTheWindowShowAWindow`, `MessageEnvelopeTests.carriesTheCallerAndItsEnd`, `CaptureStateTests`, `anUnattendedWindowOpensReleasedAndDropsKeys`, `theActivatingMouseDownLeavesTheWindowUnattended`, `aClickIntoTheKeyWindowsDisplayCaptures`, `aDisplayWithTheFocusHasThePersonsAttention`, `osmatesdsShowGivesTheDisplayTheFocusOnce`, `aStoppedWindowThePersonNeverCameToStillDropsKeys`, `LibraryModelTests`, `showWindowAsksOsmatesdFirst`, `aRefusedShowWindowIsTheLibrarysFailure`, `aStartsWindowThatOsmatesdRefusesStillComesForward`, `startShowsTheWindowOnlyWhileActive`, `MachineWindowModelTests`, `startsAStoppedMachineAndReturnsItsNewWorker`, `aStartFromAWindowThePersonNeverCameToShowsNoWindow`, `aStartHandsOverWhenTheWindowIsNotShown`, `USBHIDDeviceTests.getReportLeavesTheReportsQueued`, `RecordedInputTests`, `IntegrationTests.DisplayControl`, `aCallersKeysAndButtonsGoUpWhenItsSessionEnds`, `aCLIStartLeavesTheAppInUseFrontmost`, `VirtualMachineSupervisorTests.aCallersEndGoesAsInput`, `IntegrationTests.HypervisorEngine.reportsISOAndJISKeysToUbuntu`, `IntegrationTests.Windows`, `BackgroundWindowUITests`, `LibraryUITests.testShowWindowBringsTheWorkersWindowForward`, `EngineWindowUITests.testForceStopsAndStartsAgainInTheSameFrame`, `reportsISOAndJISKeysToUbuntu`, `VirtualMachineToolboxRequestCountTests`, `AgentGateReadCountTests`, `VirtualMachineSupervisorLeaseTests`, `aLeaseWhoseSessionEndsWhileTheWindowIsToldIsNotUsed`, `aSessionThatEndsDuringItsSnapshotTakesNoLease`, `aSessionThatEndedBeforeItsLeaseTakesNoSnapshot`, `anEndSessionDuringTheSnapshotEndsTheSnapshotItTook`, `aReleaseDuringTheSnapshotKeepsItLive`, `aPauseDuringTheSnapshotStopsTheInputThatTookTheLease`, `controlMessagesReachTheWorkerInOrder`, `anExpiryReachesTheWorkerBeforeTheNextLease`, `LeaseBookTests.remembersWhyALeaseEnded`, `VirtualMachineSupervisorRecordingTests`, `findsARecordedMachineByItsIdentifier`, `aLeaseWhoseSessionEndsWhileItIsRecordedIsNotUsed`, `VirtualMachineRunnerTests.anEndedLeaseStopsInputInFlight`, `InputSynthesizerTests.aKeyStoppedInTheHandoverIsNeverSent`, `FileMachineStoreTests.readsOneMachineByItsIdentifier`, `IntegrationTests.DisplayControl.aCallersKeysAndButtonsGoUpWhenItsSessionEnds`, `IntegrationTests.InputPath`, `LibraryModelTests.showWindowThatOsmatesdRefusesStillShows`, `aRefusedShowWindowFromTheMenuIsItsFailure`, `aRefusedShowWindowAfterTheClickSelectsItsMachine`, `aRequestsLineCarriesTheTabletsBacklogItsWakeAndTheLastHold`, `notesWhenTheLastHoldThatStoppedTheGuestEnded`.
