---
status: proposed
date: 2026-12-05
---

# ADR-0236: The first run is a Welcome window that asks the goal and creates a first machine from it

## Context

- [ADR-0106](0106-first-launch-setup-and-machine-creation.md) made the welcome one sheet on the library: the
  background service, a headless Debian machine in one click, agents, updates and what OSMates sends, under one
  button that only makes the machine. It never asks what the person came for. Its one offer fits neither someone who
  wants a desktop nor someone whose agents need the template for agents
  ([ADR-0162](0162-template-for-agents.md)), which the creator hides. It ends before anything works: the progress
  leaves for the library, no window opens, agents are a link to Settings, and Not Now ends it for good.
- The sheet has to yield to every other sheet of the library and come back after them, and its progress cannot stay
  in it. The Human Interface Guidelines keep sheets for short tasks and suggest a window for a longer flow. An
  auxiliary window does one task and has a button that ends it.
- SwiftUI gives a welcome window that shows at launch only while it is needed: `Window` with
  `defaultLaunchBehavior(.presented)` or `.suppressed`, and `restorationBehavior(.disabled)`, from macOS 15. macOS has
  no page control, so pages are views swapped in one window. A step-by-step assistant puts one decision on each page.
- `SMAppService` shows macOS's notice about a background item when the app registers it. No API says when the person
  approves it in Login Items; `openSystemSettingsLoginItems()` opens the pane.
- Debian 13 Desktop downloads about 630 MB and is ready a few minutes later, with 3D on every macOS OSMates runs on
  ([ADR-0223](0223-linux-desktops-on-the-engine.md)). The template for agents downloads the same Debian image. The image
  cache shares one download between creations of one image, and a creation's set-up boot waits only for one of Apple's
  two macOS places. macOS 27 installs and runs only from macOS 26.6 on, and sets its account up by itself only on a Mac
  with macOS 27 ([ADR-0221](0221-current-and-previous-macos.md)). Windows needs the person's ISO.
- A creation's start lived in the app's memory, for the welcome's machine only (`LibraryModel.startWhenCreated`).
  New Machine and the welcome each handed their creation to the library their own way.
- Testers of 0.1.x and early access buyers passed the old welcome before the account, Connect and the report switches
  existed.
- A copy on a disk image or translocated asks to be moved before any window
  ([ADR-0213](0213-drag-to-install-disk-image.md)). For a translocated copy, Show in Finder selects the copy in
  Gatekeeper's temporary folder. `FileManager.mountedVolumeURLs(includingResourceValuesForKeys:options:)` lists the
  mounted volumes, and `Bundle(url:)` reads an app's identifier and build.

## Decision

1. **A window.** The first run is the Welcome to OSMates window, an auxiliary `Window` scene that opens at launch while
   the app's defaults have no true `WelcomeFinished`, is never restored, and keeps the library hidden at launch until it
   is finished. Window > Library still opens the library, and so does an update that needs the person, whose sheet is
   the library's: the launch's update check runs from the app, not from a window. A launch that opens the welcome
   restores no window, since SwiftUI presents no welcome beside a library window an earlier quit left to restore. The
   window is 640 points wide and as tall as its page, with a 480-point column; it shows one page at a time with one
   decision each, Back in the title bar, present and off on the first page shown, the library's Update item trailing
   in the title bar while there is an update to install or finish
   ([ADR-0240](0240-osmatesd-finds-newer-releases.md)), and at most two buttons floating at the bottom: the page's
   skip or other action, then its primary one, which Return takes. Escape takes a skip. From the first machine's page
   on, the bar's leading side shows the creations, half the window wide on every page. Its look
   follows [ADR-0231](0231-current-macos-design-language.md).
2. **Seven pages, in order.** What the person wants to use OSMates for; the background service; the first machine,
   whose download starts there; sign in for Pro, with Sign In Later; crash reports and usage statistics; connect AI
   agents, with Set Up Later; done. The later pages are answered while the download runs, and a status line at the
   bottom shows each creation on every page after the machine's.
3. **Only what is left.** At the first launch a page shows only while it has something to ask: the goal and the first
   machine while the library has no machine, read again once the service is on, the service while it is not on,
   sign-in in a build with the account while the Mac is signed out, reports while the person can change them, agents
   while agent apps are on this Mac and none is connected or the goal includes agents, and the last page always.
   Help > Welcome to OSMates shows every page of the build. The library's Get Started… is about a machine: the goal
   when none is remembered, the service while it is off, the first machine, agents as at the first launch, and the
   last page; sign-in and reports, which the first run asked, stay in Settings. A page once shown stays in the
   journey, and Back returns along the pages shown. The old `WelcomeShown` is not read, so a person who passed the
   old welcome sees this one once, with the pages still to do.
4. **The goal.** A desktop for me, machines for my AI agents, or both. Both is selected when an agent app OSMates knows
   is on this Mac, from local files only; otherwise a desktop. Continue keeps it as `WelcomeGoal` in the app's
   defaults.
5. **The background service.** Page 2 says what the service does and that macOS may show a notice, and its Continue
   registers `osmatesd`, the login job and Remote's helper as Register does, so the notice follows the page that
   predicts it. Waiting for approval, the page opens Login Items & Extensions, reads the status every 2 seconds and
   when the app becomes active, and goes on by itself once approved. A failure offers Try Again and Report a Problem…,
   a copy without its service the download page. Without the service OSMates runs nothing, so the page has no skip.
6. **The first machine from the goal.** `FirstMachineOffer` reads the catalog `osmatesd` lists and the Mac's macOS:
   - a desktop: the Linux desktops, Ubuntu 26.04 LTS Desktop first
     ([ADR-0234](0234-ubuntu-desktop-from-the-cloud-image.md)), then Debian 13 Desktop, which leads where the image
     list lacks Ubuntu's, Fedora Workstation and Omarchy; Windows 11 with the person's ISO; macOS from Apple, asked only once the person picks
     it, which on macOS 26.4 and 26.5 can be chosen and not created when Apple's newest is macOS 27, and whose account
     the person sets up in Setup Assistant before macOS 27 on the Mac;
   - agents: the template for agents, without a password;
   - both: a desktop and the template for agents, which start at once, also when they share an image.
   Each machine takes New Machine's model for its name, password, file, rules and room. Create starts nothing unless
   each has room. Other Systems… and Customize… open New Machine on the window, and a creation it starts becomes the
   first machine; with both, the template for agents follows it, or says why it could not. Create Later goes on
   without one. `GuestImage.defaultID`, the headless `debian-13`, stays what the command line and MCP create when no
   image is named.
7. **One hand-off.** New Machine and the welcome hand each creation to `LibraryModel.handOff`, which selects it once
   listed, follows its job, keeps an import's source, keeps why `osmatesd` refused a job before listing it, and asks
   whether OSMates may notify for a Windows or macOS installation.
8. **Progress.** The status line shows each creation's step in the library's words. Time left comes from the bytes of
   the last 30 seconds, only after 10 seconds of data and not while the rate swings by more than half; 30 seconds
   without a byte reads as waiting for the network. The library's creation detail keeps Stop, Resume and Delete.
9. **The start.** Each desktop's request asks osmatesd to start it once made, as New Machine's Start when ready does
   ([ADR-0233](0233-creations-start-their-machine-when-ready.md)), so it starts also when OSMates quits first. Its
   window opens behind the welcome's, and the library brings it forward at Done or the window's close, or once it runs
   if it is still creating then, so that a machine's window never covers a page the person is answering.
10. **Sign-in.** In a build with the account, page 4 signs in with `AccountModel`, after the service that holds the
    tokens. A closed page asks again without a failure. The rest of the account stays in Settings > Account.
11. **Reports and updates.** Page 5 has the two report switches of
    [ADR-0126](0126-optional-crash-reports-and-usage-statistics.md), off, with Settings > Privacy's words and the
    links to the privacy policy and the terms of service. Its footer says that OSMates checks for updates once a day
    from its first launch. The welcome turns nothing on for updates: `SUEnableAutomaticChecks` is YES in
    `OSMates/Info.plist`, so an official build checks from its first launch, also when the welcome closes early, and
    the switch lives in Settings > Updates alone, where the person or a profile turns it off.
12. **Agents.** Page 6 lists the agent apps found, a Mac app with its own icon and a command with a terminal symbol,
    each with Connect… or Change…, through Settings > Agents' model and sheet, which scrolls inside the window's
    height. The first Connect asks whether OSMates may notify, as agents' questions do. Disconnect stays in Settings.
13. **The last page.** It says whether the first machine is creating, ready or failed, keeps every first machine's line
    while one of them is still being made, offers a prompt to copy into a connected agent, and shows an agent's question
    with Answer… while it is open. When a creation stopped, this page and the first machine's have Try Again, which
    resumes it, and Choose Another System, which deletes it and asks again on the first machine's page, in place of
    their other buttons. One whose copy of the person's file was cut resumes only with the file chosen again, through
    Choose the File and Resume… in the page, as the library's creation detail does
    ([ADR-0122](0122-file-opening-selects-machine-creator.md)), and its Try Again stays off. One `osmatesd` refused
    before listing it has nothing to resume and only Choose Another System. A creation made again from there returns to
    the last page, and the desktop's line stays above the template's.
14. **Leaving and coming back.** Done and the window's close open the library on the first machine, so the app stays. At
    the first run they also set `WelcomeFinished`; a quit does not, so the next launch opens the welcome again. A
    profile or `-WelcomeFinished YES` skips it. Help > Welcome to OSMates opens the window with every page of the build
    in its live state, the remembered goal selected; its close, as Get Started's, writes nothing new. The library's
    empty state has Get Started…, which opens it at the first machine with the remembered goal, or at the goal without
    one. A file opened while the window shows opens New Machine on the library beside it, and the creation it starts
    becomes the first machine, except in Help's walk-through.
15. **A copy that has to move.** ADR-0213's alert stays the one alert before any window, titled Move OSMates to
    Applications: "OSMates is open from its disk image, so it can't run machines or update itself. Drag OSMates to the
    Applications folder, then open it from there." Show in Finder selects the original when a mounted volume holds an
    app with this copy's bundle identifier and build, and the running copy otherwise.
16. **Code.** `WelcomeGoal` and `FirstMachineOffer` in `OSMatesDomain`; `WelcomeRecord`, `WelcomeJourney`,
    `ServiceStep`, `FirstMachineStep`, `AccountStep`, `AgentsStep` and `DownloadPace` in `OSMatesPresentation`, over
    `ServiceRegistration`, `LibraryModel`, `MachineCreatorModel`, `AccountModel`, `ReportsModel`, `AgentAppsModel` and
    `AgentQuestions`. The journey's buttons are actions that `OSMatesInterface` words, and its clock is injected.
    `WelcomeWindowView` and a view for each page in `OSMatesInterface/Onboarding/Welcome` draw it over
    `WelcomeHandlers`, what only the app has; the app's `WelcomeWindow` scene adds New Machine and Collect Diagnostics
    as sheets on the window, Settings > Account, the question window and the library. No new port, request or
    tool.
17. **Earlier decisions.** This replaces points 1, 2 and 4 to 8 of
    [ADR-0106](0106-first-launch-setup-and-machine-creation.md) and the welcome's sheet of point 15 of
    [ADR-0155](0155-library-window-and-shared-engine.md), and amends point 3 of
    [ADR-0047](0047-library-window-and-machine-creator.md), points 1 and 14 of ADR-0126, point 1 of ADR-0162 and point
    4 of ADR-0213.

## Consequences

- The whole journey runs in unit tests with fakes and a manual clock: pages per goal and build, the service's states,
  the first machine on macOS 26.4, 26.6 and 27 with and without Apple's answer, the desktop's start and its window at
  Done and the close.
- A first run takes one more click than before: page 2's Continue.
- Testers who passed the old welcome meet it once more, which the release's notes say.
- With both, the desktop's set-up and the template's set-up boot can run at once on a first run.
- A desktop the welcome made starts once made whether or not OSMates still runs.
- The creator offers the template for agents to the welcome by its id while New Machine's list still leaves it out.

## Alternatives

- One grouped sheet, as before: four unrelated decisions under one button, a sheet that yields to every other sheet,
  and progress that cannot stay.
- A step-by-step assistant in a sheet on the library: still modal over the library for a flow that waits on
  gigabytes, with New Machine and Connect as sheets on a sheet.
- The library's empty state alone: the service, the account, reports and agents would scatter into banners and tips.
  It stays as the way back in.
- Full screen: an app taking the screen for a setup that runs in the background.
- A TipKit tour: tips explain features in context and cannot gate the service or the first machine.
- Registering at launch without a click: macOS's notice would come with no word of what it is.
- No goal selected until the person picks one: slower, and Continue would stay off on most first runs.
- Keeping `WelcomeShown`: testers and early access buyers would never meet sign-in or Connect.
- Making the template for agents after the desktop when the two share an image: the image cache already shares the
  download, and a quit before the desktop is made would leave the template unmade with nothing to say so.
- Turning automatic checks on when page 5 shows: a welcome closed before it left them off for good, and the first
  check waited for the page. Sparkle sends no system profile, so the check before page 5 sends nothing the footer
  doesn't name.

## Amendments

- Point 11 is amended in place on 2026-12-06: `OSMates/Info.plist` turns automatic checks on from the first launch,
  in place of page 5, and the footer says so. This takes up the alternative of `SUEnableAutomaticChecks` in the
  Info.plist that [ADR-0106](0106-first-launch-setup-and-machine-creation.md) set aside.
- Point 1 is amended in place on 2026-12-06 by [ADR-0240](0240-osmatesd-finds-newer-releases.md): the title bar also
  shows the library's Update item while there is an update to install or finish, so a first run on an older build can
  update before its first machine starts.
