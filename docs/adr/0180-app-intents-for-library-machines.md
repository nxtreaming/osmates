---
status: accepted
date: 2026-11-11
---

# ADR-0180: Shortcuts, Spotlight and Siri start, stop, suspend and snapshot library machines through the app's App Intents

## Context

- App Intents (macOS 27 SDK):
  - An `AppIntent` declares `supportedModes`, background or a foreground mode, and since macOS 27
    `allowedExecutionTargets`: the main app, an App Intents extension or a widget extension. Apple: "By default,
    performing an intent will not foreground your app." On macOS a background intent has no time limit.
  - An `EnumerableEntityQuery` makes Shortcuts generate a Find action with filters. An `EntityStringQuery` resolves a
    spoken or typed name.
  - `AppShortcutsProvider` gives up to ten App Shortcuts, in Spotlight, Shortcuts and Siri from installation. Their
    phrases name the app and live in their own `AppShortcuts` table. Xcode's metadata keeps an App Shortcut's intent
    type, phrases, title and symbol, and no parameter value, so an App Shortcut built on a preset intent runs it with
    its defaults.
  - Spotlight on the Mac runs an action whose parameter summary holds every required parameter.
  - `requestConfirmation`, `requestChoice(between:dialog:)` and `continueInForeground(_:alwaysConfirm:)` ask the
    person while an intent runs; each throws when nobody can answer.
  - App Intents need no entitlement. OSMates.app has no App Sandbox, and its entitlements file holds only Enhanced
    Security's keys ([ADR-0181](0181-enhanced-security-for-mac-programs.md)). An App Intents extension is another
    program with its own signing identifier and the App Sandbox, and osmatesd admits one program per Mach service
    ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)).
- The app reaches osmatesd through one `DaemonConnection.app` for every port
  ([ADR-0047](0047-library-window-and-machine-creator.md)). The requests these actions need already take the app.
- Every surface takes a machine's actions from `MachineActions`, with each action's refusal
  ([ADR-0155](0155-library-window-and-shared-engine.md) point 6), and a failure's words and steps from its
  `Explanation` ([ADR-0104](0104-shared-errors-and-recovery-actions.md)).
- The library's Shut Down and `vm stop` ask the guest and turn it off 30 seconds later unless Windows is at work
  ([ADR-0060](0060-stops-wait-for-windows-servicing.md)); neither asks the person first. The library asks before
  Force Stop, with a warning that depends on what Windows does.
- An agent's lease holds other agents' sessions, never the person
  ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)). Whatever runs commands on the Mac as the person, an
  automation or an agent's shell among them, is the person.
- The trail records every change the app asks for as `by: app`, and the login job as `osmatesd` with the session
  `login` ([ADR-0098](0098-persistent-audit-trail-with-hash-chains.md)).
- Nobody has measured whether macOS shows the library window when it launches the app for an intent or a query.

## Decision

1. **In the app.** The intents, their entity and the App Shortcuts are declared in the app's target, in
   `OSMates/Shortcuts`, each intent and the query with `allowedExecutionTargets` `.main`. macOS runs them in the
   app's process and launches the app when it does not run. They use the app's one connection, given to App Intents
   as a `MachineShortcuts` dependency at every launch, a command's too. osmatesd gets no new request, service, role or
   caller.
2. **One engine.** `MachineShortcuts` (`OSMatesPresentation`) holds the logic: it reads the library's listing, builds
   each machine's `LibraryEntry`, and asks `MachineActions` whether the action is allowed, as the library's menus do.
   A refusal is the engine's (`ShortcutFailure.refused`), worded by `ShortcutWords` (`OSMatesInterface`) as a
   sentence that names the machine. What osmatesd refuses, the edition's machine limit, the macOS limit, a busy disk
   or a name in use, is its `Explanation`. An agent's lease does not refuse the person, as in the library.
3. **Machines.** `MachineEntity` is a library machine by its identifier, so a saved shortcut follows a rename, and
   each request names it by that identifier, as the library's start does. It carries its name, and its system and
   state as App Enums in the library's words, so Find Machines offers a picker for each. `MachineQuery` lists the
   library's machines in the library's order, temporary ones too, without creations, templates or machines from spec
   files; suggestions leave temporary machines out. A string resolves to the machine of that name, ignoring case and
   diacritics, or else to every name that holds it. While the background service is not ready, a query throws its
   words.
4. **Five actions**, one per engine action: Start Machine (Machine; Open Window, on; Wait Until It Runs or Its Guest
   Agent Answers), Shut Down Machine, Force Stop Machine, Suspend Machine and Take Snapshot (Machine; Name, the date
   and time when empty; Include Memory, on). Each returns the machine, or the snapshot's name, with a sentence of
   what happened.
5. **Nothing twice.** A machine already where it was asked to be gets no request: Start of a running machine, a stop
   of a stopped, failed or suspended one, Suspend of a suspended one. A suspension keeps its memory. A machine on its
   way is followed instead, on its events: a start waiting for a place until it runs, a starting one to the asked
   readiness, one shutting down until it is off. Shut Down, Force Stop, Suspend and Take Snapshot follow a starting
   machine until it runs, at most 2 minutes. A start that waits for a place is cancelled by a stop. A paused machine
   or one shutting down is not started.
6. **Stopping.** Shut Down sends the library's stop and waits until the machine is off, at most 3 minutes; past that
   it returns that the machine still shuts down, with what Windows does. A guest the host holds at a write cannot
   answer, so its Shut Down asks as Force Stop does. Force Stop always asks first, with `requestConfirmation` and the
   library's question and warning; a declined or unanswered question sends nothing.
7. **Choices.** A failure's actions that an intent performs and that discard nothing are offered with
   `requestChoice`: Start Without Network, Wait to Start, Take Snapshot Without Memory, Open Login Items Settings, See
   Plans and Account Settings. A start or snapshot chosen runs once, and its own failure ends the action. A retry,
   Start From Disk, Delete and Revert stay words. Nothing is retried behind the person's back.
8. **The background service.** Before any request an intent reads the LaunchAgent's status. Not registered, another
   build of osmatesd and an update to finish offer to continue in OSMates, which opens as Finder opens it, and the
   action still fails with the words; waiting for approval offers Open Login Items Settings; a read-only volume and a
   launch that runs a command of the app say so. Intents never register, unregister or finish an update.
9. **Guest words left out.** An action's error and dialogs render each guest piece of an explanation as "(what the
   guest said is left out)". Siri reads them aloud, where no mark holds. OSMates' own windows keep the guest's words.
10. **Who acts.** The person, through the app. The app runs its intents' requests inside
    `AuditContext.$origin.withValue(.shortcuts)`, the XPC client sends the origin beside the process and the tool
    call, and osmatesd takes it from the `.app` caller only: the trail records `by: app` with the session
    `shortcuts`, `audit show` prints `app (shortcuts)`, `--session shortcuts` lists them, and Activity reads "You,
    through Shortcuts".
11. **App Shortcuts.** Four, each on its own intent type: Start, Shut Down, Suspend and Take a Snapshot of a machine,
    with system symbols, their phrases naming OSMates. Force Stop has none, so no spoken phrase cuts power. The app
    refreshes their machine names once the library has loaded and whenever the library's names change, temporary
    machines and templates left out.
12. **No OSMates window.** The intents run in the background (`[.background, .foreground(.dynamic)]`); the foreground
    serves point 8 alone. A machine's own window opens as at a start from `vm start`. The app logs at debug level
    whether a launch was a default one, for the check of a launch for an intent; no rule hides the library until
    that check has run.
13. **Words.** Titles, descriptions, parameters, the App Enums' cases and summaries are in the app's String Catalog,
    the phrases in `OSMates/AppShortcuts.xcstrings`, English only. `make build` syncs both from what the build
    extracts, the summaries and phrases from the App Intents metadata. What depends on the machine comes from
    `ShortcutWords`; the choices carry the library's button titles.
14. **Checks.** `scripts/release/release.sh` refuses an app whose App Intents metadata lacks the five intents or the
    entity, or whose App Shortcuts are not four on four intent types. `IntegrationTests.Shortcuts` runs four shortcuts
    made once by hand in the Shortcuts app, with `shortcuts run`, when `OSMATES_SHORTCUTS=1`.

## Consequences

- Shortcuts, Spotlight and Siri start, stop, suspend and snapshot library machines, also while OSMates is quit, and
  a shortcut chains them with Find Machines.
- macOS may launch OSMates for an intent or a query; it then stays open in the Dock, as after osmatesd's hidden
  launch.
- A shortcut's Shut Down can lose unsaved guest work after 30 seconds, as the library's can. An automation runs it
  with nobody to answer, which is why it does not ask.
- A shortcut run from an agent's shell is recorded as `app (shortcuts)` and names no client, where the same command
  would name its client.
- Siri and Spotlight learn the library's machine names on this Mac; Apple may extract anonymized App Shortcuts data.
- An unattended shortcut cannot force a machine off, answer a choice or open OSMates; it fails with the explanation.
- With two copies of OSMates installed, macOS picks the app that runs an intent; one of another build than osmatesd
  says so and offers to open OSMates.
- Saved shortcuts name the intents' types and parameters; renaming one breaks them, the check shortcuts in
  [docs/development/guest-tests.md](../development/guest-tests.md#shortcuts) too.

## Alternatives

- An App Intents extension: another program with its own sandbox, a fifth Mach service and a caller osmatesd does not
  know, a second path for what the app's connection does.
- The intents in a Swift package with `AppIntentsPackage`: their words would live apart from the app's catalog, and
  the logic is tested in a module anyway.
- Stop Machine with a How parameter for Shut Down and Force Stop: App Shortcuts keep no preset value, and one intent
  per engine action keeps the rule of each action where the engine has it.
- Force Stop without asking, or none at all: the library asks, and Shortcuts follows the library.
- Shut Down asking first: the library's and `vm stop`'s do not, and an automation runs with nobody to answer.
- Holding the person to an agent's lease: the library does not, and the person, an automation included, outranks a
  session.
- The guest's words in errors, marked as for MCP: Siri speaks them.
- Machines in Spotlight's index: the App Shortcuts and the query offer them, and an index keeps names apart from the
  library.
- Pause, Resume, Restart, Revert, Delete and Open Window intents: not part of this decision; Revert and Delete lose
  data.
- A test that makes shortcuts: no public API makes one; four shortcuts are made once by hand in the Shortcuts app.

## Amendments

- Amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): `allowedExecutionTargets` is
  `@available(macOS 27.0, *)`; before macOS 27 an intent of the app's target runs in the app's process, as `.main` asks
  on 27.
- Amended by [ADR-0235](0235-machine-names-and-host-names.md) on 2026-12-05: Find Machines and Siri match a machine's name and its host name.
