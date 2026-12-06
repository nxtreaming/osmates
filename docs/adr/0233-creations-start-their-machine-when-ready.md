---
status: accepted
date: 2026-12-05
---

# ADR-0233: A creation can ask osmatesd to start its machine once it is ready, also after OSMates quits

## Context

- The welcome's first machines started from the app's memory: `LibraryModel.startWhenCreated` started each once its
  creation joined the library stopped, and forgot it when the library closed or the app quit
  ([ADR-0106](0106-first-launch-setup-and-machine-creation.md) point 5, then
  [ADR-0236](0236-welcome-window-asks-the-goal.md) point 9 at the welcome's end). Closing the library's last window
  quits the app. New Machine never started its machine, and the guides told people to start it by hand. ADR-0106 kept
  the start out of osmatesd, since one click did not need a contract change.
- The Welcome window creates the first machine on its third page, and the person answers up to four more pages while
  it downloads and sets up (ADR-0236). Debian with Xfce takes a few minutes, Windows about 20 and macOS longer. Dat
  chose on 2026-12-05 that a created machine starts when it is ready, even if the app quit.
- osmatesd records a creation in its staging bundle's `creation.json` before anything is downloaded or copied
  ([ADR-0047](0047-library-window-and-machine-creator.md)). A restarted osmatesd goes on with the downloads its
  predecessor left, each as a job, and a worker that installs rejoins it
  ([ADR-0063](0063-creation-workers-end-with-creation.md)). An update's stop leaves a creation for the next osmatesd
  ([ADR-0093](0093-daemon-updates-restore-running-machines.md) point 7).
- `startMachine` is the one path of every start: its refusals, the room check, and the places of
  [ADR-0104](0104-shared-errors-and-recovery-actions.md) and
  [ADR-0164](0164-free-pro-and-team-editions.md), where a start may wait in line. A creation's set-up boot already
  waits in that line for a place.
- The worker opens the machine's window. A window that opens while another app is active stays behind it; the library
  brings a start's window forward while OSMates is active ([ADR-0074](0074-input-lifetime-and-background-windows.md),
  [ADR-0111](0111-running-machines-in-menu-bar.md)).
- osmatesd decides what to tell the person and the app posts it, a ready notice once a person's creation took 2
  minutes ([ADR-0110](0110-daemon-decides-app-delivers-notifications.md)). An agent that makes a machine holds every
  scope on it but copies and the network, the start included
  ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)).

## Decision

1. **The request.** `MachineRequest.start` is a `CreationStart` with `opensWindow`; absent, the machine stays stopped
   as before. The creation's record keeps it, so a restarted osmatesd, a Resume and the osmatesd after an update make
   the start too. A creation that ends as a template, agent-linux or macos-xcode, refuses it as a problem of the field
   `start`: "This creation ends as a template, which doesn’t start: its clones do."
2. **The start.** Once the machine joined the library and `created` is recorded, and before the creation's job ends,
   osmatesd starts it through `startMachine`, with its window as asked and its network. It waits in line for a place,
   as the creation's set-up does. A machine someone started first, or that is being deleted, is left as it is. A
   refusal is the event `notStartedWhenReady` with its explanation, which the audit trail keeps. A start that launches
   and then fails fails the machine, as any start does
   ([ADR-0078](0078-network-start-and-readiness.md), ADR-0104).
3. **Telling the person.** A person's creation that starts its machine has no ready notice: its window is the news. A
   refusal for a person's creation is the notice `ready-<id>`, "<name> is ready but didn’t start", whose body is the
   explanation and whose actions are its nondestructive ones. It posts whatever the creation's length and whether
   OSMates is active, and a later start of the machine withdraws it. An agent's creation tells nothing; the agent
   reads the start in its result.
4. **The command line and MCP.** `osmates vm create --start`, with `--no-window`, which goes with `--start` alone.
   `vm_create` takes `start`, and its machine opens its window as `vm_start`'s does by default: a window argument
   would not fit [ADR-0120](0120-mcp-tool-list-size-budget.md)'s budget of the full profile, which the change keeps by
   shortening the tool's other text. A resume keeps its first request's choice, so `--resume` and `resume` refuse a
   start. Once the job ended, `vm create` and `vm_create` read what became of the
   start from the machine's status and its `notStartedWhenReady` event (`CreationStartReport`) and say it: starting,
   running, waiting for a place, or why it didn't start. Without a start they still say how to start it.
5. **The app.** New Machine has the checkbox "Start when ready", on, at the sheet's foot above its buttons, with the
   help tag "Starts the machine once it’s made, even if you quit OSMates." It is there for every choice but a creation
   that ends as a template. A template's clone, made at once without a job, the library starts itself when the
   checkbox is on. A creation's detail says "Starts when it’s ready, even if you quit OSMates." The library brings the
   window of a machine osmatesd started this way forward, while OSMates is active, as it does for a start of its own.
   `LibraryModel.startWhenCreated` goes, and with it the app's skip of a ready notice for a machine the library starts.
6. **The welcome.** The Welcome window's machines go through New Machine's model, so each desktop asks for the start
   and the template for agents does not. osmatesd starts a desktop once made, also while the welcome shows; the worker
   opens its window behind the welcome's key window, and the library holds it there until Done or the window's close,
   then brings it forward. One still creating then comes forward once it runs. A desktop made through Customize… with
   the checkbox off stays stopped.
7. **Layers.** Domain: `CreationStart`, `MachineRequest.start`, the problem, the event and the notice subject.
   Application: the supervisor's start after a creation, `NoticeCreation.startsMachine`, `Notices` and
   `CreationStartReport`. The command line, `OSMatesMCP`, `OSMatesPresentation` and `OSMatesInterface` for the clients.

## Consequences

- A machine made with the option starts when it is ready whether or not OSMates is open, and its window appears then.
- A new macOS machine made while two macOS machines run waits and starts once one stops, which can be much later than
  its creation.
- A window that opens while another app is in front stays behind it; only OSMates in front brings it forward.
- New Machine starts what it makes unless the person unchecks the box.
- osmatesd dying between the machine's join and its start's launch loses the start; the machine is in the library,
  stopped.

## Alternatives

- **The app's memory** (ADR-0106 point 5, ADR-0236 point 9): lost when the app quits, which is when it matters.
- **The welcome asking for the start only at its end**: a quit during the welcome would leave its desktop stopped.
- **A job of its own for the start**: a client following a creation would follow two jobs, and nothing would follow
  the second once the app quit.
- **Failing the creation's job when the start is refused**: the machine exists, and a client would read it as a failed
  creation.
- **Refusing at once when no place is free**, as a start at login does
  ([ADR-0123](0123-machine-start-at-login.md)): the person asked for this start, and the creation's set-up already
  waits in the same line.
- **A mark in the machine's configuration after it joins**: the start follows the join in the same task, so only a
  crash between them would need it.
- **Off by default**: the guides told people to start each new machine by hand, and the first run's machine is meant to
  open by itself.

## Amendments

- The consequence on a machine that waits is rewritten in place by [ADR-0238](0238-free-for-every-use.md) on
  2026-12-06: the edition sets no limit, so only a macOS machine waits, for one of Apple's two macOS places.
