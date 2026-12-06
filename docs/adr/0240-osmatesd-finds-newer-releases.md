---
status: proposed
date: 2026-12-06
---

# ADR-0240: osmatesd finds a newer release and tells it once, and the app shows it without a window of its own

## Context

- Sparkle's alert was the only sign of a newer release. It waits for OSMates.app to be the active app, and the app
  checks only while it runs, once a day ([ADR-0083](0083-notarized-releases-and-sparkle-updates.md) point 5). People
  work in machine windows, which are other processes, and the app is often closed. The Dock, a machine window, the
  terminal and an agent's session said nothing.
- osmatesd runs whenever machines do. It decides what the person is told, and only the app posts
  ([ADR-0110](0110-daemon-decides-app-delivers-notifications.md)).
- Sparkle 2.10.1 keeps its appcast parser private (`SUAppcast`'s init is unavailable), and a check through
  `SPUUpdater` stamps the app's `SULastCheckTime`. Its standard user driver takes a delegate whose gentle reminders let
  the app hold a scheduled check's alert and show the update its own way.
- Pro's year of updates decides which release Sparkle offers
  ([ADR-0164](0164-free-pro-and-team-editions.md) point 19).

## Decision

1. **osmatesd checks.** `ReleaseCheck` reads the app's `SUFeedURL` once its last read is a day old, at its start too,
   and again an hour after a read that failed. `XMLParser` reads each item's `sparkle:version`,
   `sparkle:shortVersionString`, `sparkle:channel`, `sparkle:minimumSystemVersion` and `pubDate`. osmatesd keeps the
   items on the allowed channels that run on this Mac and takes the release through `UpdateCoverage`, the rule the
   app's Sparkle delegate takes in `bestValidUpdate`: the newest past the running build, within Pro's year. It checks
   no signature: Sparkle checks the feed's and the archive's before it installs, and a wrong offer costs one "You're up
   to date".
2. **When it doesn't.** No check in a Debug build, or in a build without `SUPublicEDKey`, as one from source is;
   while `SUEnableAutomaticChecks` reads false, by the person's choice or the organization's managed value; or while
   the edition can't tell its year. Checks off drop what osmatesd held. Include beta versions reads as the app reads
   it. As in Sparkle's own checks, nothing up to the version the person skipped in Sparkle's window counts: the app's
   delegate keeps its build in the app's default `skippedVersion` until the person's next answer there.
3. **Once per version.** osmatesd keeps the release, its last read and the build it last told in its own defaults.
   It publishes the notice `update` in the thread `update`: "Update available", "OSMates 0.4.0 beta is available.",
   level active, no sound, no action. A newer release takes its place and alerts; an installed one withdraws it. After
   a restart, osmatesd holds the release it told as handled from its first page, so the app neither alerts again nor
   withdraws it.
4. **The app posts it** unless OSMates is the active app, and sets the Dock badge until OSMates becomes active or
   osmatesd withdraws the notice. Its request for permission adds the badge. A click brings OSMates forward with
   Sparkle's update window.
5. **Terminal and agents.** `osmates status` adds "Update: OSMates 0.4.0 beta is available. Install it in OSMates.",
   and its JSON `status.update`: `available`, `checked` and `checks` (`on`, `off` or `managedOff`). An MCP session's
   instructions add one sentence while a release is available. No other output or exit code changes.
6. **In the app.** `SPUStandardUserDriver` gets a delegate with gentle reminders: a scheduled check's alert shows by
   itself only for a critical update. One Update toolbar item shows in the library and the Welcome while there is
   something to do, trailing in its own glass group (`ToolbarSpacer`). Check for Updates… in the app menu gets a badge,
   or reads Update OSMates… where a menu shows none. Settings > Updates starts with a status row: the current version,
   the available one, and Update…. Automatic install stays off by default.
7. **Tests.** A Debug osmatesd reads no feed but the file its default `TestUpdateFeed` names, without Sparkle's key,
   so the app's surfaces show in a Debug build.

## Consequences

- People learn of a release while OSMates is closed or behind a machine window: one notification per version, the
  Dock badge, and the next `osmates status` or agent session.
- osmatesd asks the appcast's host once a day, also while the app is closed.
- A Pro Mac hears of nothing past its year of updates; Settings > Updates names it as before.
- osmatesd and Sparkle can disagree for up to a day, when one has read a feed the other hasn't, or on a filter only
  Sparkle reads, such as a phased rollout. Sparkle's window then says the app is up to date.

## Alternatives

- Sparkle in osmatesd: its parser is private, and a check stamps the app's schedule.
- Checking the feed's EdDSA signature in osmatesd: Sparkle checks before it installs, and the notice installs nothing.
- The app alone, with gentle reminders and a check at each launch: nothing knows while the app is closed, which is
  when people work in machine windows.
- An action on the notification, an item in a machine window or the menu bar extra: an action would only open the
  app, and a machine window is a screen people record.
- A Sparkle user driver of OSMates' own, with the whole flow in the library: 16 methods to keep up for no signal the
  standard driver lacks.
- Automatic install by default: Sparkle installs whenever OSMates quits, and no machine starts until the update is
  finished ([ADR-0093](0093-daemon-updates-restore-running-machines.md)).
