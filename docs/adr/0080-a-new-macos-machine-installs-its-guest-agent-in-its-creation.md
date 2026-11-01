# ADR-0080: A new macOS machine installs its guest agent in a set-up boot of its creation

- Status: accepted. Roadmap MG-01. Amends [ADR-0017](0017-macos-machines.md) point 5: for macOS 27 or later the
  creation's set-up boot makes the account, a password is required, and Remote Login is on only when asked. Amends
  [ADR-0019](0019-macos-guest-agent.md) point 3: the share also carries the agent's binary; and point 4: OSMates
  installs the package in a machine of macOS 27 or later, a person only in an older one. Amends
  [ADR-0047](0047-library-window-and-machine-creator.md) point 10: the creator asks for the macOS password unless an
  IPSW is chosen. Amends [ADR-0063](0063-a-creations-worker-ends-with-its-creation.md): the set-up boot's worker is
  the creation's, and is taken back like an install worker. Amends [ADR-0072](0072-guest-side-faults.md): the
  set-up's own shutdown, after its last step, makes the machine. Point 5 and the consequence on the app's
  second Mach-O are amended by [ADR-0081](0081-macos-accessibility-tree.md): the package installs an app bundle, so
  the binary on the share is built from the same source and signed on its own as a bare executable, not a copy of
  the package's. Its SHA-256 is not the one `GuestAgents.json` names, and the set-up does not check its build.
  Point 10 was amended on 2026-10-27, after group run 3: the set-up shuts macOS down through the agent's `power/off`
  of [ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md) point 3, and presses the power button only
  when that fails. It was amended again the same day, after that change's review: the set-up asks the agent the
  runner holds at the stop, which answers `power/off` before it runs `shutdown -h now`, and a stop past its wait shows
  the screen read then, or none. It was amended a third time the same day, after group run 4: the set-up ends a
  Terminal that does not quit through the agent, checks that Finder's Utilities window closed, and gives Finder 20
  seconds to save its windows before the shutdown.
  Points 9 and 10 are amended by
  [ADR-0125](0125-a-new-macos-machine-takes-its-language-region-time-zone-and-keyboard-in-its-set-up.md):
  the set-up presses cmd+q and cmd+w first, on provisioning's layout, then runs its guest steps, the locale's, then
  the settle; a Resume whose agent answers at the start maps those two keys through the guest's layout, or presses
  neither and ends Terminal through the agent.
- Date: 2026-10-24
- Evidence: `RestoreImageTests.providesAnAccountFromMacOS27`, `MachineRequestValidationTests`
  (`theNewestMacOSNeedsAPassword`, `aHandedIPSWIsCheckedOnceItsVersionIsKnown`, `refusesALineBreakInThePassword`),
  `MacScreenTextTests.showsThePromptOfTheAccount`, `MachineCreationTests.describesTheSetUpSteps`, `MacOSSetUpTests`
  (`opensTerminalAndInstallsTheAgentOverTheSetUpPort`, `typesNothingUntilTheMenuBarShowsTheApp`,
  `typesNothingUntilFinderShowsUtilities`, `typesNothingWhileAnotherAppIsInFrontOfUtilities`,
  `typesTheCommandOnlyAtTheAccountsPrompt`, `neverTypesThePassword`, `skipsTheKeyboardWhenTheAgentAlreadyAnswers`,
  `failsWithTheScreenWhenTheSetUpAgentDoesNotListen`, `keepsTheLast4KiBOfTheInstallersOutput`,
  `failsWhenTheRootAgentDoesNotAnswer`, `failsAtItsBudgetNamingTheStep`, `failsWhenMacOSDoesNotShutDown`,
  `aShutdownPastItsWaitShowsTheScreenAfterTheRequest`, `aShutdownPastItsWaitShowsNoScreenWhenItCannotBeRead`,
  `powersOffOnlyOnceUtilitiesIsGone`, `aHoldDuringTheSettleDoesNotCount`, `theSettleEndsWithTheBudget`,
  `logsAUtilitiesWindowThatStaysAndGoesOn`, `endsTerminalThroughTheAgentWhenItDoesNotQuit`,
  `endsTerminalThroughTheAgentWhenTheScreenCannotBeRead`, `endsTerminalThroughTheAgentWhenTheKeyboardRefusesCmdQ`,
  `logsATerminalItCannotEndAndGoesOn`,
  `cutsTheGuestAgentsErrorToGuestText`, `pressesThePowerButtonWhenPowerOffFails`,
  `aPressThatMeetsAStoppedMachineEndsTheSetUp`, `failsWhenThePowerButtonCannotBePressed`,
  `pressesNothingOnceTheGuestPowersOffBeforeItAnswers`, `shutsDownThroughTheAgentTheRunnerHoldsAtTheStop`,
  `asksTheAgentItHadWhenNoneAnswersAtTheStop`, `runsLaterGuestStepsBeforeTheStop`, `aFailedGuestStepAsksNothingToStop`,
  `waitsOutAPauseWithoutCountingIt`, `reportsItsSteps`), `GuestQuietTests.addsUpEveryHold`,
  `VirtualMachineRunnerTests` (in `VirtualMachineRunnerSetUpTests.swift`: `runsTheSetUpForASetUpInstallation`,
  `theSetUpsStopReportsNoStopping`, `theSetUpPressesThePowerButtonWhenPowerOffFails`,
  `aFailedSetUpTurnsTheMachineOffAsFailed`, `theSetUpWaitsOutAPause`, `readiesVisionForTheSetUp`,
  `aLibraryMachineRunsNoSetUp`),
  `VirtualMachineSupervisorTests` (in `VirtualMachineSupervisorSetUpTests.swift`:
  `aMacOSCreationJoinsTheLibraryOnlyAfterItsSetUpStopped`, `theSetUpBootCarriesTheAccountAndRemoteLogin`,
  `skipsTheSetUpForAnImageBeforeMacOS27`, `anAdoptedMacOSInstallGoesOnToItsSetUp`, `adoptsASetUpWorkerThatRejoins`,
  `aRejoinCarriesTheSetUpsLastStep`, `aRejoinOfTheSameDaemonCarriesTheSetUpsLastStep`,
  `takesStepsOnlyFromTheSetUpsWorker`, `aSetUpPastItsTimeFails`, `aSetUpWithoutItsWorkerIsInterruptedAfterARestart`,
  `resumesASetUpWithoutInstallingAgain`, `theSetUpsOwnShutdownIsNotAStopOnRequest`,
  `aGuestThatStopsBeforeTheSetUpFinishesFailsIt`, `aFailedSetUpFailsTheCreationWithItsReason`,
  `stoppingTheSetUpMachineFailsTheCreation`, `cancellingDuringTheSetUpDiscardsTheCreation`,
  `aWindowsCreationIsUnchanged`; `aLibraryMachineStartsWithoutProvisioning`), `MachineLibraryTests`
  (`givesTheSetUpBootTheAccountTheNetworkAndRemoteLogin`, `theSetUpBootLeavesRemoteLoginOffUnlessAsked`,
  `resumesASetUpWithoutRoomForAnInstall`, `noSetUpWithoutAnAccountImage`, `refusesAnIPSWOfMacOS27WithoutAPassword`,
  `aLibraryMachineStartsWithoutProvisioning`), `FileMachineStoreTests.readsAStagedMachineBack`,
  `CreationProgressTests`, `LibraryModelTests.showsAMacOSSetUpAsAnInstallation`,
  `MachineCreatorModelTests.macOSAsksForAPasswordUnlessAnIPSWIsChosen`, `MessageEnvelopeTests`,
  `PeerRoleTests.workersCheckInReportAndActForThePersonButNeverAnswer`, the set-up port in the bootstrap's channels
  (`GuestAgentChannelTests.keepsTheBootstrap` and the agent's `keeps_the_channels`), the agent's
  `main_takes_setup_and_session_on_macos_only` and its build-time check that `SETUP_PORT` is not root's;
  `IntegrationTests.MacOS` from an IPSW, which creates without `--user` and `--remote-login` and types nothing to
  install the agent, and whose first start shows neither Utilities nor Terminal's prompt

## Context

- Virtualization's `VZMacGuestProvisioningOptions` (macOS 27) holds a full name, a user name, a password, automatic
  login and Remote Login, off by default. It has no SSH key, script, language or layout. macOS reads the options on
  the first boot after the restore only, cannot be reconfigured with them later, and guests older than 27 ignore
  them.
- A macOS creation ended when the installer stopped. The account was made at the first start, and someone installed
  `OSMates Agent.pkg` from `/Volumes/My Shared Files` by hand (ADR-0019).
- Remote Login with a password would work, but `osmatesd` would then open a TCP connection to the guest. Local
  Network Privacy asks the person about that once per Mac user, and an unattended creation cannot answer. It also
  needs the guest's address and sends the password across the guest network.
- At the first login the keyboard and screen work. `IntegrationTests.MacOS` opened Terminal through Finder's Go menu,
  since Spotlight finds nothing while the first login indexes, and typed in it, reading the menu bar and the
  account's prompt with Vision. That login is in English: provisioning sets no language.
- sudo drops what is typed before it asks, and the terminal echoes it, so typing a password would wait on reading a
  prompt. ADR-0034 types a password only where the screen asks for it.
- A macOS guest lets only root listen on a vsock port below 1024, so the agent's port 1023 is root's. An account's
  process can listen on 1024. vsock reaches only this machine.
- macOS guests can ignore Virtualization.framework's `requestStop`, the power button, which `vm stop` met on
  2026-10-20 and 25 ([ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md)). Point 10 first pressed it:
  in group run 3 on 2026-10-27, from restore image 26B123, five creations, a Resume among them, failed at Finishing
  with "macOS did not shut down within 2 minutes of the request" after the agent was installed.
- `power/off` runs `shutdown -h now`, which ends the login session without a logout, so the next login brings back
  what macOS saved last. In group run 4 on 2026-10-27, on macOS 27.2, the first start after both of the suite's
  creations showed Finder's Utilities window: cmd+w had closed it about 2 seconds before `power/off`. One creation at
  load 207 also left Terminal: cmd+q had not taken, and the set-up's log said the shutdown would close it.
- The probe of that day on macOS 27.2 closed Finder's last window and stopped the machine after a wait. After 2 or 10
  seconds Finder showed the window again at the next login, 5 times in 5; after 15, 20, 30 or 60 seconds it did not, 8
  times in 8. One more case came back 47 seconds after the probe last saw a window close, where Go > Utilities and
  cmd+w had come 10 seconds before the stop with no window read open. SIGTERM to Finder 40 seconds after the window
  opened brought it back at once. A Terminal that ran 80 seconds came back at the next login and one that ran 32
  seconds did not; one quit with cmd+q, twice, or ended with SIGTERM as the account, once, and followed by 20
  seconds, did not. No file in the account's Library showed when Finder saved.

## Decision

1. **Set-up boot.** A creation from macOS 27 or later boots its staged machine once more after the install worker
   exits, in phase `setUp`, with the creation's lock. The spec is the machine's own, with its network, display and
   the MacGuestTools share, and the provisioning options: the request's user as name and full name, the password
   from the Keychain, automatic login, and Remote Login as the request asked. Every set-up boot carries them; macOS
   ignores them after the first. The bundle joins the library only once this boot has stopped. A library machine
   never gets provisioning options. A creation from an older image has no set-up.
2. **Password.** A macOS machine of macOS 27 or later needs a password. A creation with no IPSW handed counts as
   one, since the newest image for a macOS 27 host is 27 or later; a handed IPSW is checked once its copy gives its
   version, before the install. A line break is refused on macOS and Windows. The owner gave no answer, so this is
   the default; the other option, a password left optional with Setup Assistant and a manual install without it, was
   not chosen.
3. **In the worker.** The worker runs the set-up, `MacOSSetUp`: it owns the keyboard, the screen, vsock and Vision,
   and readies Vision when the set-up boot starts. Each key waits until the menu bar shows the app it is for.
4. **Terminal.** Once the menu bar shows Finder, the set-up presses shift+cmd+u, waits for Utilities, types
   `Terminal`, presses cmd+o, and waits for Terminal and the account's prompt, `<user>@`.
5. **One fixed command.** It types `'/Volumes/My Shared Files/osmates-agent' setup && exit` and Return. The
   password is never typed. `osmates-agent setup`, in macOS only, runs as the account, listens on vsock port 1024
   for the host alone, serves one connection with the agent's protocol, and exits when it ends, or with 75 after 10
   minutes without one. It is the package's signed binary, beside the package on the share.
6. **Install.** The worker connects to port 1024 every second for up to a minute and runs
   `/usr/bin/sudo -S -k -p '' /usr/sbin/installer -pkg '/Volumes/My Shared Files/OSMates Agent.pkg' -target /` as the
   account, with the password and a line feed as its input, and 5 minutes. A non-zero exit fails the set-up with the
   last 4 KiB of each of its streams, the password masked. The connection then closes, and the shell with it.
7. **Proof.** The root agent must answer on port 1023 within a minute, through the runner's own connect step, which
   records `agentConnected`. Only root listens there and vsock reaches only this machine.
8. **Remote Login.** Provisioning's switch is the request's (`--remote-login`, `remote_login`, the creator's toggle).
   Nothing turns it on or off later. The owner gave no answer, so the keyboard and vsock path of points 3 to 7 is the
   default over SSH (Not chosen, below).
9. **Order.** After the proof the set-up runs its guest steps from one list, empty here. MG-11 adds its language,
   region, time zone and layout there, before the stop.
10. **End.** The set-up reports `finishing` and leaves the desktop alone for the first start. When the menu bar shows
    Terminal it presses cmd+q and waits up to a minute for a read of the menu bar that names another app. Unless one
    does, as when Terminal asks first, the screen cannot be read or the menu bar did not show Terminal, the agent the
    runner holds runs `/usr/bin/pkill -TERM -x Terminal` as the account; once the menu bar showed Terminal the set-up
    waits again and logs the screen if Terminal is still in front. When the menu bar shows Finder it presses cmd+w for
    the window Go > Utilities opened and reads the screen until no line ends in Utilities, up to a minute; if one does,
    it presses cmd+w once more, then logs what the screen shows and goes on. It then waits 20 seconds, which leave out
    the machine's holds, for Finder to save its windows. Each of these waits ends with the set-up's 15 minutes. It takes
    the agent the runner holds then, as `vm stop` does, since launchd may have restarted the one of point 7 meanwhile:
    it waits up to 5 seconds for one, as for an agent that answers already, and keeps the one of point 7 when none
    answers; ending Terminal takes its agent the same way. It has that agent flush the disks and sends it `power/off`
    itself, which answers and then runs `shutdown -h now` as for `vm stop`
    ([ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md) point 3), outside the runner's shutdown. Only
    when `power/off` fails, a closed connection included, does it press the power button, the machine's `requestStop()`,
    and its log says why, with the agent's error cut to 1 KiB of printable characters as in `vm stop`. A machine that
    has stopped by then gets no press, and a press that throws once it has stopped ends the set-up; a press that throws
    while it runs and is not held fails it. The runner reports no `stopping`, so the stop is the guest's own; it waits
    up to 2 minutes for it. A guest still running then fails the set-up with what it was sent, "macOS did not shut down
    within 2 minutes of the guest agent's power/off" or, after a failed `power/off`, "of the power button, pressed when
    the guest agent's power/off failed:" and that error, and the screen read at that moment, or none when it cannot be
    read, never one from before the request. The supervisor counts a stopped set-up as done only after `finishing`.
    `vm create` returns a stopped machine whose first start logs in with the agent running.
11. **Progress and limits.** The steps are Starting macOS for the first time, Installing the guest agent, and
    Finishing, which the worker reports through `reportStep` with its pid; `osmatesd` takes a step only from the
    machine's current worker, as it does a report ([ADR-0078](0078-network-start-and-readiness.md) point 3). The
    library shows the set-up as an installation, with its live screen and a confirmation before Cancel. The set-up
    has 15 minutes from its boot to the shutdown, and `osmatesd` 30 minutes; neither counts the Mac's sleep or
    the time the machine is paused. Windows and macOS installs' `installTimeout` now leaves out the Mac's sleep too,
    as the set-up's bound does. While the machine is held the set-up types nothing and reads no screen, and input a
    pause refused goes once the pause ends. A failure names what the set-up waited for and what the screen
    showed last, such as "Terminal did not show the prompt of ana within 1 minute; the screen showed: …", and turns
    the machine off as `failed` at once, as a restart loop's cut does
    ([ADR-0060](0060-stops-wait-for-windows-servicing.md)). The creation fails with "macOS could not be set up:
    <reason>".
12. **Interruptions.** A failed set-up fails the creation, which waits for Resume or Delete. Resume runs the set-up
    again, never the install, and skips the keyboard when an agent of the app's build answers already. A set-up
    worker that rejoins a restarted `osmatesd` is taken back and goes on; its installation carries the step it last
    reported, so a set-up that reached `finishing` and stopped while no daemon ran still counts. One that does not
    rejoin leaves the creation interrupted, "The set-up stopped with its worker, as when the Mac restarts; Resume
    starts it again." An install taken back the same way goes on to its set-up. A stop of the set-up's machine by
    anyone else fails the creation with "macOS was stopped before its set-up finished.", and one the guest makes
    before `finishing` with "macOS stopped before its set-up finished." Cancelling discards it.

Not chosen:

- SSH, as the roadmap line had it: provisioning takes no SSH key, so `osmatesd` would log in with the password over
  the guest network, with a Local Network alert once per Mac user that an unattended or MCP creation cannot answer,
  the guest's address from the undocumented DHCP lease file or the ARP table, and Remote Login turned off again
  afterwards.
- Typing the sudo command and the password: the password would wait on a prompt read in a localized language, which
  ADR-0034 avoids.
- Port forwarding from the Mac's loopback: a vmnet network with an explicit subnet carries no traffic on macOS 27.0
  (ADR-0008's canary).
- Writing into the guest's disk before its first boot: it changes the guest's data volume from outside.
- Ending Finder before the shutdown: macOS restarts it at once with the window it had saved, as the probe saw.
- Waiting for Finder's saved state on the guest's disk: no documented file or API says when Finder saved its windows,
  and the probe found none in the account's Library.
- A logout before `power/off`: the creation's stop would differ from `vm stop`'s, which it follows, and the probe
  measured none.
- A configuration profile or MDM enrollment: either needs a person or a registration.

## Consequences

- `vm create --image macos` gives a stopped machine with its account and the guest agent, so `vm exec`, `vm copy`
  and the MCP tools work from its first start with no manual step.
- No network is involved: no Local Network alert, no guest address, no password on a network, and Remote Login stays
  off unless asked. The password reaches only the guest that already has it, over that machine's vsock.
- A creation takes longer by its set-up boot, an estimate of 2 to 3 minutes until `IntegrationTests.MacOS` measures
  it: spike S1 measured 30 seconds to the desktop, and Terminal, the installer and the stop come after. Group run 4
  measured the set-up boot at 77 and 92 seconds, before Finder's 20 seconds were added. The first one after an app
  update can wait minutes more while Vision readies its model, inside the set-up's 15 minutes.
- The 20 seconds rest on the probe's 13 cases on one guest. A Finder that saves later, such as under load, shows
  Utilities at the first start, which `IntegrationTests.MacOS` checks.
- The set-up depends on Finder, Terminal and the zsh prompt at an English first login. A change there fails the
  set-up at its step, and `IntegrationTests.MacOS` is the canary.
- A machine of macOS 27 or later cannot be made without a password, and its Setup Assistant does not run. An IPSW
  of macOS 27 or later handed without one fails after its copy, before the install; Delete and create again with a
  password.
- The app carries the macOS agent's executable in `Resources/MacGuestTools` beside the package, signed with the
  hardened runtime as the package's copy is; the host never runs it. Apple's bundle rules put a Mach-O helper in
  `Contents/MacOS` or `Contents/Helpers` and keep `Resources` for what is not code. The guest sees one shared
  folder, so the binary and the package live in one host folder; moving the binary would need a folder assembled at
  run time or a multiple-directory share that changes the guest's path. `scripts/release.sh` checks the signature
  of every Mach-O in the bundle, this one included, and a notary log with any issue stops the release; the binary
  moves only if notarization flags it.
- A person typing into the creation's window during the set-up can disturb it; the failure then says what the screen
  showed.
- The set-up sends the agent the same `power/off` as `vm stop`; the power button stays only as the fallback
  for an agent that cannot shut macOS down, which macOS may ignore too, and then the creation fails at Finishing.
- macOS can end the agent before its answer to `power/off` goes out, as `vm stop` meets too. The set-up then presses
  the power button after the closed connection, which changes nothing, and its log says so. A creation from 26B123 on
  2026-10-27 did this: the connection closed about 4 seconds after the root agent answered, and the machine stopped
  about 6 seconds later, where the press alone had left the guests of group run 3 running for 2 minutes.
- An image older than macOS 27 behaves as before.
