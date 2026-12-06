---
status: accepted
date: 2026-10-29
---

# ADR-0110: osmatesd decides what the person is told, and only the app tells them

## Context

What OSMates told the person before this decision:

- An agent's question, while the app is not in front: the Dock icon bounces once and a notification with Don't Allow
  shows ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)). A workspace's diff taken at a stop and an update
  to finish post too. Each asked for permission on its own.
- Nothing when a long installation ends, when the library's volume runs low or when a guest stops answering. The
  library shows each, but closing the library quits the app, so it is often not running while machines and creations
  run, and it announces nothing that happened before it started. A diff taken while it is not running is never shown.

What the platforms give:

- `UNUserNotificationCenter` is the center "for your app or app extension", and its delegate "can only be set from an
  application". osmatesd is a bare executable in the app's bundle, started by launchd; a worker is an app of another
  bundle identifier.
- A request with the identifier of a delivered notification replaces it and alerts again. `threadIdentifier` groups
  notifications. A category fixes its actions, and the center replaces the categories as a set.
- Interruption levels: passive, active (the default), Time Sensitive, which breaks through a Focus and needs its
  capability, and Critical, which needs Apple's approval. People set banners, sounds, previews and Focus per app in
  System Settings.
- The HIG: concise; one notification per thing; no action that only opens the app; nondestructive actions first; with
  the app in front, show it in the app; Time Sensitive only for what needs attention within the hour.
- A Virtualization.framework machine pauses when its volume's raw free space falls under 4 GiB, and the engine holds a
  write that fails for room ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md),
  [ADR-0046](0046-hypervisor-disk-io.md)). `volumeAvailableCapacityForImportantUsage` also counts purgeable space,
  which ADR-0073 rejected as the trigger.
- The worker records `guestUnresponsive` once the agent has been silent and the screen still 30 seconds, never while
  the guest is held, once until the agent answers ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md)).

## Decision

1. **Only the app posts.** OSMates.app posts every notification through `UNUserNotificationCenter` and its one
   delegate. osmatesd and the workers never post. osmatesd decides what is due, because it runs whenever machines do
   and sees every machine and the library's volume.
2. **Notices.** `Notices`, a use case of osmatesd, gets every event the supervisor records pushed in process, through
   the `MachineEventSink` port, and reads the library volume's free space through `NoticeSource`. It keeps each notice
   in memory with a stable id, a sequence and its subject, at most 100. The app follows them with
   `notices(after:waiting:delivering:)`, a long poll of at most 30 seconds answered by a change, the end of the wait or
   a sequence past osmatesd's own, and acknowledges each with `handleNotice` and the sequence its page had once it
   posted or skipped it, so that a notice published again under its id meanwhile stays due. Only the app's service may
   send either; both are safe to resend, and neither is audited or recorded. A withdrawn notice stays 10 minutes.
   Notices are not kept across a restart of osmatesd, but for the newer release osmatesd told, which the next one holds
   as handled from its start ([ADR-0240](0240-osmatesd-finds-newer-releases.md)); each page carries osmatesd's start.
   When it changes, and at an app's first page, the app removes what it delivered that osmatesd no longer holds, but
   diffs. A post waits in its own task, as the first one does for the person's answer to macOS' prompt; a withdrawal
   meanwhile cancels it.
3. **Opening the app.** When a notice becomes pending and no app has polled for 40 seconds, osmatesd opens the app
   hidden and not activated (`NoticePresenter.openAppHidden`), at most once every 10 minutes, unless an app of its
   bundle identifier runs or the last app said that macOS does not let it notify. A notice that gets no open waits for
   the next app. A question's open stays as ADR-0077 point 7 has it.
4. **What notifies.**
   - Ready: a creation the person started, from the library or the command line, that joined the library 2 minutes or
     more after it started, its last `creationStarted` or, for an installation taken back after a restart, its
     record's start. Windows from an ISO and macOS always qualify, a Linux machine only when its download was slow.
     Withdrawn at its start or deletion.
   - A creation that stopped 2 minutes or more after it started: its explanation, or for a stopped installer or
     set-up or a file to hand over again, the interruption's words and Resume. Only a creation this osmatesd ran, its
     start seen or its installation's worker back: one found interrupted at osmatesd's start would be told again at
     each start. Withdrawn at resume or deletion. A quicker failure happens with whoever started it in front. The
     update's stop, which carries `updatePending`'s code, is none: the next osmatesd goes on with it
     ([ADR-0093](0093-daemon-updates-restore-running-machines.md) point 7).
   - An agent's question, as ADR-0077 point 7, and a workspace's diff taken at a stop, as ADR-0082 point 11.
   - A volume almost full, machines paused for room (point 7), and a machine not responding (point 8).
   - A newer release of OSMates that osmatesd's check of the appcast found, once per version; withdrawn once it is
     installed or checks are turned off ([ADR-0240](0240-osmatesd-finds-newer-releases.md)).

   Agents' creations and their machines' hangs, clones, failed starts, a Windows stop code, a Linux panic and a start
   that waited for a macOS place are not notified: events and the library say them.
5. **Rate.** A notice alerts at most once every 30 minutes, but for an almost full volume turning into machines paused
   for room. A change of a notice that stands within that half hour is not posted again. A machine not responding
   again within the half hour waits for its end, and is told then unless the agent answered or the machine left
   running meanwhile.
6. **Words.** osmatesd words notices from their subject, as it words failures; titles in title case without ending
   punctuation:
   - "<name> Is Ready": "Windows finished installing.", "macOS finished installing." or "Its disk image finished
     downloading.";
   - "Creating <name> Stopped": the creation's explanation;
   - "<name> Is Not Responding": "Its guest agent has not answered for 2 minutes and its screen has not changed.",
     without the screen for a machine with no display;
   - "<volume> Is Almost Full": "<free> free, not counting purgeable space. Running machines pause if it runs out.";
   - "<name> Paused for Disk Space" or "<n> Machines Paused for Disk Space": "<volume> is nearly full", and when they
     continue: once it has <N> free, not counting purgeable space, or, for a full volume, once there is room. Up to
     three names, then how many more;
   - "Update available": "OSMates <version> is available.", the version as About writes it.

   A guest's piece of an explanation shows escaped and cut, as in the library's alerts.
7. **Room.** Every 15 seconds while a library machine's or an installation's worker runs, osmatesd reads the library
   volume's free space without purgeable space (`MachineStore.libraryFreeSpace`, statfs's `f_bavail`), the quantity the
   pause reads. The volume is almost full under 14 GiB (`HostRoom.warning`), the 4 GiB reserve plus 10 GiB: a machine
   writes 10 GiB before it pauses. The notice goes at 16 GiB (`HostRoom.warningCleared`) with nothing paused for room.
   There is no estimate of what the machines can still write: after a snapshot, a clone or the cloud image, an overwrite
   takes new room up to a disk's allocated size. A library machine or installation paused with `volumeLow` or
   `volumeFull` turns the notice into machines paused, which alerts; once none is paused it goes, also when they ended
   while paused. Another pause, the person's, the TPM's or the Mac's sleep
   ([ADR-0109](0109-machine-sleep-and-wake-behavior.md)), is no pause for room. Machines
   from spec files are left out. Nothing is read while no library machine or installation runs.
8. **Not responding.** A `guestUnresponsive` that lasts 90 seconds more with no answer, no restart, no resume from
   memory and no state but running: about 2 minutes since the agent last answered, counted on a clock that stands still
   while the Mac sleeps ([ADR-0109](0109-machine-sleep-and-wake-behavior.md)). A change of
   the running detail keeps the wait; a pause cancels it. The worker clears its report while the guest is held, so a
   guest still silent 30 seconds after a hold is reported again and waited for again. The notice goes when the agent
   answers or the machine leaves running. Machines an agent created get none. The notice carries the worker's process,
   for point 9.
9. **What the person looks at.** The app skips a notice, and never posts it later: a ready or stopped creation and a
   newer release while OSMates is the active app; a ready machine the library starts itself or started, by its id
   ([ADR-0106](0106-first-launch-setup-and-machine-creation.md)); a machine not
   responding while its worker is the frontmost app. Room notices and diffs always post, as a banner even with the app
   in front.
10. **Content.** A notice's id is its notification's identifier, so a repeat replaces it: `ready-<id>`,
    `creation-<id>`, `hang-<id>`, `room`, `update` and `diff-<osmatesd's start>-<sequence>`: event sequences start
    again with each osmatesd, and a diff's notification stays. Threads: `machine-<id>` for a machine's notices, its
    diffs and a question about it, `agents` for other questions, `volume` for the volume, `update` for a newer
    release. Level active for all. The default sound for the volume only. No badge but a newer release's, which the
    Dock icon shows until OSMates becomes active or the notice is withdrawn, and no Dock bounce but a question's. The
    title shows when previews are hidden.
11. **Actions.** The notice's actions that the library performs and that discard nothing, at most two, titled as the
    library titles them, each with a symbol. Start and a resume that needs a file bring the app forward; a resume
    without a file and the download page do not. Deleting and a start from the disk stay in the app, which asks
    again. A machine not responding has none: Shut Down cannot reach its agent and Force Stop loses its work. The
    categories are a fixed set of seven, registered when the app starts. An action waits for the library to load, and
    loads it when a hidden launch did not. A click, and an action that brings the app forward, wait up to 5 seconds
    for the system to make OSMates active, which the app follows from its launch. A click shows the subject: the
    library with the machine or creation selected, the window of a machine not responding, which the person asked for
    ([ADR-0074](0074-input-lifetime-and-background-windows.md)), the library for
    the volume, the patch for a diff.
12. **Permission.** The app asks once per launch for alerts, sounds and the badge, in context: when the person starts a Windows or
    macOS creation, at an agent's first question, or at the first notice. Not provisional: questions need banners.
    Each poll tells osmatesd whether macOS lets the app notify; allowed, provisional and not asked yet count as yes.
13. **No window needed.** The app follows notices and questions from its start, not from its library window, which a
    hidden launch may never show; the launches that register, unregister or finish an update follow neither.
14. **Focus.** Active notifications wait through a Focus unless the person allows OSMates in it, and stay in
    Notification Center. Time Sensitive is for what needs attention within the hour, which a volume the pause
    protects and a hung guest are not, and needs a provisioning profile no build embeds. Critical needs Apple's
    approval. Neither is used, nor Focus filters.
15. **Settings.** None in OSMates: System Settings > Notifications > OSMates turns them off and sets their style,
    sounds and previews.
16. **Agents.** Nothing through MCP but a newer release, which a session's instructions name
    ([ADR-0240](0240-osmatesd-finds-newer-releases.md)). Agents read the same facts as events and refused calls; the
    tools and the command line are unchanged.
17. **Tests.** A Debug app writes what it posts, skips and withdraws to the file its `TestNoticeLog` default names, and
    replays notices and responses from `TestNoticeFixture` in place of osmatesd, a step waiting for a file the test
    makes; a Debug osmatesd reads the library's free space from its `TestLibraryFree` default at each check. Defaults,
    not the environment, so that an app osmatesd opens reads them too. Release builds have none of them.

## Consequences

- The person learns of a long installation, a filling volume, a pause for room and a hung guest while OSMates' windows
  are closed or behind others, and sees diffs taken while the app was not running.
- osmatesd may open OSMates hidden, with its icon in the Dock, at most once every 10 minutes.
- A volume that falls more than 10 GiB in 15 seconds pauses its machines before the warning; the pause still holds
  them. A machine whose disk cannot grow still warns at 14 GiB.
- A second hang of a machine within 30 minutes of the first is notified when the half hour ends, if it lasts; its
  events say it at once.
- A creation cut by a restart of the Mac is not notified: the library shows it interrupted.
- A guest the host stalls more than 2 minutes reads as not responding, and so does one whose agent stopped while the
  guest runs: the words say the agent did not answer.
- Events show `guestUnresponsive` again after each hold of a guest still silent.
- The words are English until localization is added.
- No Windows guest check: no existing check freezes a Windows guest, and the rule is the same on every engine.

## Alternatives

- Posting from osmatesd or a worker: Apple documents the center for apps and app extensions, and another identity asks
  for permission again and shows as another app.
- A login item app that posts: another identity and another permission for the same work.
- Notices as events: osmatesd could not tell whether an app follows them, and the command line and agents would read
  the person's notices.
- Following the supervisor's events by long poll: a loop ten times a second for osmatesd's whole life.
- Starting the app's loops from a view: a hidden launch may show none.
- The capacity for important use as the warning's trigger: it counts purgeable space, so the warning could come after
  the pause or never.
- What running machines can still write as the warning's lead: shared blocks make it too low.
- A share of the volume as the mark: a 2 TB volume would warn with 100 GB free.
- A notification for every creation, or for a quick failure: whoever started it is in front.
- Leaving out long creations from the command line: a terminal line is not a notification.
- Hang notifications for agents' machines: the agent reads the event, and its clones could flood the person.
- Shut Down or Force Stop on a notification of a machine not responding, and destructive actions on any.
- Categories made on first use: the center replaces them as a set.
- Time Sensitive, Critical, provisional permission, and badges for anything but a newer release.
- Switches per kind in OSMates' Settings.
- Keeping notices across a restart of osmatesd: jobs and questions are not kept either.

## Amendments

- point 7 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): a question shares one permission
  request and goes to its machine's thread.

- point 1 of [ADR-0073](0073-guest-disk-space-and-kernel-faults.md): the person is warned before
  machines pause for room.

- point 11 of [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): osmatesd decides a diff's
  notification, which shows also when the app was not running.

- point 4 of [ADR-0104](0104-shared-errors-and-recovery-actions.md): a notification
  renders an explanation with its nondestructive actions only.

- the silence monitor of [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md): a hold ends a silence, so
  a guest still silent after it is reported unresponsive again.

- Point 4 is amended by [ADR-0123](0123-machine-start-at-login.md): a machine left out of
  the person's login, or not running after a second try, is notified, `login-<id>`, until it runs or is
  deleted.

- Amended by [ADR-0117](0117-imported-windows-machines-keep-system-uuid.md): a ready notice
  carries how the machine came, and an import's says its disk finished converting.

- Points 4, 6, 9 and 10 are amended on 2026-11-03 by
  [ADR-0149](0149-worker-memory-budget-and-notifications.md): a
  library machine whose worker stays over its memory budget, an agent's too, notifies as `memory-<id>` in its
  machine's thread, "<name> Uses Too Much Memory", without a sound or a button, always shows, and is withdrawn
  when the machine comes back within its budget, leaves running or paused, or is deleted.

- Points 1, 6 and 11 are amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07). Point 6: titles are in sentence case, as the app's own notifications are: "<name> is ready",
  "Creating <name> stopped", "<name> isn’t responding", "<volume> is almost full", "<name> paused for disk
  space" or "<n> machines paused for disk space", and
  [ADR-0123](0123-machine-start-at-login.md)'s and
  [ADR-0149](0149-worker-memory-budget-and-notifications.md)'s
  "<name> didn’t start at login" and "<name> uses too much memory". Point 1: a post the notification center
  refuses is logged with its identifier and tried once more (`NotificationPosting` and
  `NotificationRequests`), and a question's post still waiting when the question goes is cancelled. Point 11:
  a notice's actions find their machine or creation by its ID, whatever name it has since.

- Points 4, 6, 8, 9 and 10 are amended by
  [ADR-0158](0158-watchdog-restarts-unresponsive-machines.md)
  (2026-11-09): a machine its watchdog left stopped, the fourth time in an hour or after a start that failed,
  notifies as `watchdog-<id>` in its machine's thread, "<name> stopped responding", with the explanation and Start,
  always shows, and is withdrawn when the machine starts or is deleted; a machine with the watchdog gets no hang
  notice while its watchdog can act, and gets it once the watchdog records `watchdogRefused` in a silence.
- [ADR-0133](0133-macos-snapshots-before-os-updates.md) (2026-11-10): a library macOS machine counts as installing
  while Update macOS… installs an update, so its restart arms no not-responding notice. A `macOSUpdateNotSaved` event,
  the watch's save that failed while Software Update offers an update, notifies once for each machine and offered
  version for osmatesd's life as `macos-save-<id>-<version>`, "<name> wasn’t saved before macOS <version>", with the
  reason, always shows, and is withdrawn when the machine is deleted. Its one action, Show Snapshots, is the category
  `notice.snapshots`, which no recovery action names: the app shows the library with the machine's Snapshots view.
- Points 4, 6, 9, 10 and 11 are amended by [ADR-0168](0168-writable-shares-report-return-paths.md) on 2026-11-10:
  return paths a machine changed in its writable shares notify, an agent's machine's too, as
  `paths-<osmatesd's start>-<sequence>` in its machine's thread, "<name> changed files this Mac can run"; they always
  show, as a banner, are never withdrawn, and their category `share-return-paths` has Show in Finder.

- Amended by [ADR-0164](0164-free-pro-and-team-editions.md): a machine Start at Login left out because the Mac's edition lacks it is in the trail only; no
  notice asks for Pro.

- Points 4, 6, 9 and 10 are amended by [ADR-0170](0170-host-memory-heat-and-displays.md) on 2026-11-10: a Mac critically
  short of memory for 30 seconds while library machines run notifies once as `host-memory` in the thread `memory`,
  "Your Mac is low on memory", naming the machines that hold it, largest first; it always shows, has no sound, and is
  withdrawn once the pressure is normal or no library machine holds memory.
- [ADR-0180](0180-app-intents-for-library-machines.md) (2026-11-11): macOS also launches the app for an App Intent or a
  query, without the person; the app then follows osmatesd from its start, as after a hidden launch.
- Point 14 is amended by [ADR-0212](0212-account-sign-in-and-entitlements.md) on 2026-11-29: the official app's
  release embeds a provisioning profile, which doesn't allow the Time Sensitive entitlement. Point 14 stands on what
  Time Sensitive is for.
- Points 4, 9 and 10 are amended by [ADR-0233](0233-creations-start-their-machine-when-ready.md) on 2026-12-05: a
  person's creation that asks osmatesd to start its machine has no ready notice, and a start osmatesd could not make is
  `ready-<id>`, "<name> is ready but didn’t start", which always posts. The app no longer skips a ready notice for a
  machine the library starts.
- Amended by [ADR-0235](0235-machine-names-and-host-names.md) on 2026-12-05: notifications name a machine by its
  name, which is free text in one line.
- Points 2, 4, 6, 9, 10, 12 and 16 and an alternative are amended in place by
  [ADR-0240](0240-osmatesd-finds-newer-releases.md) on 2026-12-06: a newer release osmatesd's check of the appcast
  found notifies once per version as `update` in the thread `update`, "Update available", skipped while OSMates is
  active, with the Dock badge, which the request for permission now asks for; the release told stays held across a
  restart of osmatesd, and an MCP session's instructions name it.
