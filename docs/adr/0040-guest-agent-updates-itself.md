# ADR-0040: The guest agent updates itself to the app's build

- Status: accepted. Amends [ADR-0032](0032-agent-protocol-2.md), the `hello` and the consequence that a guest keeps
  its agent until it is updated by hand, [ADR-0028](0028-windows-guest-agent.md), point 6 and its consequence that a
  machine keeps its agent, and [ADR-0019](0019-macos-guest-agent.md), points 2 and 4. The consequence on the
  clipboard helper is amended by [ADR-0041](0041-programs-on-the-users-desktop.md) and by
  [ADR-0045](0045-clipboard.md). Point 3 is amended by [ADR-0057](0057-device-ids.md): the bootstrap holds the USB
  serial port's product string, `OSMates Serial Port`, which its interface association and communications interface
  name too and by which the Windows agent finds the port, and not its vendor and product IDs, which may change in a
  later build; `bootstrap.json` holds the channels. Roadmap FX-31 amends points 8, 9 and 10 in place: a restart of the
  guest during an update is no failure of it, and the update is sent again after the boot. Point 10's clock is
  amended by [ADR-0065](0065-windows-clock-keeps-local-time.md): the worker sets it on every run's first connection
  and on the first after a restart of the guest. Point 11 is amended by
  [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): the package is notarized inside the release's disk image.
  Points 3 and 7 are amended by [ADR-0081](0081-macos-accessibility-tree.md): macOS's agent is
  `/Library/Application Support/OSMates/OSMates Agent.app/Contents/MacOS/osmates-agent`, the staging file stays
  `/Library/Application Support/OSMates/osmates-agent-update.pkg`, beside the bundle, and the postinstall also
  restarts the session helper of the user at the screen. Point 11 and the consequence on Defender and Smart App Control
  are amended by [ADR-0089](0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md): the Windows agent
  carries a version resource and ships unsigned, a signed one ships only as the build with one signature added, and
  with Smart App Control on Windows does not run the unsigned agent unless the cloud predicts it safe, so OSMates has
  no agent there.
  Point 6 is amended by [ADR-0090](0090-linux-machines-from-any-arm64-disk-image.md): under OpenRC,
  supervise-daemon starts the new agent, as many times as it takes.
  Amended by [ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md):
  after an update and the clock, and before `agentConnected` and before it serves, the agent installs the app's Windows
  driver set when the start asks for it.
- Date: 2026-10-09
- Evidence: the agent's tests (`cd osmates-agent && cargo test`: `keeps_the_bootstrap`, the `update`, `install` and
  `server` tests), `GuestAgentChannelTests`, `GuestAgentClientTests`, `VirtualMachineRunnerTests`,
  `GuestAgentPackagesTests`, `GuestAgentIdentityTests`, `VirtualMachineToolboxTests.describesTheAgent`;
  `IntegrationTests.AgentUpdate`, and `IntegrationTests.MacOS` and `IntegrationTests.Windows` (build 26300) with
  `OSMATES_AGENT_VARIANT`, beside `AgentCore`, `AgentProtocol`, `CloudImages`, `DaemonRestart`, `DisplayControl`,
  `GuestAgent`, `HypervisorEngine`, `MultiInstanceWorker`, `NetworkHandoff` and `Snapshots`;
  `scripts/build-guest-agent.sh` run again with another Cargo folder and with another rustup folder, which gave the same
  three agents, into another target folder, which gave the same Linux and Windows agents and another macOS one, and
  twice ad hoc, which gave one macOS agent and left the signed one as it was. On Windows 11 24H2 and macOS 27.0.1
  development machines: updates to the next build of the app and back to the older one; on Windows, a new agent that
  panics at start, put back after 60 seconds with that reason and replaced by the next build; the worker killed at the
  `updating` event, 5 and 6 seconds after it, and once the new agent answered, each time followed by a start whose agent
  answered and ended as the app's build. A Debian machine restored from memory under the next build, updated in 3
  seconds, with its clock set. On Windows, the System log holds no 7000, 7009, 7023, 7031 or 7034 for OSMates Agent
  through these runs, and no 7036 for any service; after them, `C:\Program Files\OSMates` held only `osmates-agent.exe`.
  Not done: a power cut inside Windows' `install`, between the service's stop and the new agent's first `hello`, which
  takes under a second. Roadmap FX-31, 2026-10-18 and 19: `VirtualMachineRunnerTests`
  (`sendsAnUpdateARestartCutShortAgain`, `sendsAgainUntilTheWaitHasPassed`,
  `aFailureTheAgentNamesAfterARestartEndsTheUpdate`, `triesAPairARestartFailedAgain`) and the `install` tests
  `a_shutdown_at_the_stop_outlasts_the_old_agent_without_a_record`,
  `a_shutdown_before_the_process_is_known_sleeps_for_good_without_a_record` and
  `a_shutdown_after_the_move_puts_the_old_agent_back_without_a_record`. On a Windows clone, with the agent of
  `OSMATES_AGENT_VARIANT` installed, `shutdown /r /t 0 /f` once the update's `install` started while a handle kept the
  old executable from being replaced: the app of 067b3da refused that agent, which named 'the new agent did not start: A
  system shutdown is in progress. (os error 1115)'. With an earlier draft of this change, agent 8205a223, the old agent
  served after the boot naming no failure, and the update sent again ended 19 seconds after the `updating` event, twice,
  and 20 seconds when restarted once the update's file appeared. The final agent 1e6225ff, on a clone of
  `winbase-b53f485` with Windows Update off, ended the same three trials in 14, 14 and 13 seconds. With Windows Update
  on, its preshutdown held the restart about 18 seconds, `install`'s 15-second move on the held file failed first, and
  the worker refused the agent for that named failure. Three suite runs in a row on new clones of `winbase-409f8a5`,
  whose agent 6893db37 was older than the build, passed `first-desktop` and `agent`, each update ending in 6 to 11
  seconds, and the third passed every step but `install`; a run from the ISO passed every step. Not done: a shutdown
  that reaches `install` before the service has stopped, which no run hit.

## Context

The host and the guest agent must speak one build's protocol (ADR-0032). Linux machines get the app's agent from
the seed, but cloud-init installs it late in each boot, after the agent of the last boot has started, and not at all
on a restore from memory (ADR-0016). macOS machines keep the agent of the package someone installed (ADR-0019), and
Windows machines the one Setup installed (ADR-0028). They are updated by hand.

Every build of the agent says it is 0.2.0, its `CARGO_PKG_VERSION`, and the protocol number stays 2 while the
protocol changes, as it does here, since nothing is released. Neither tells two builds apart.

Whatever the host says to an agent to replace it has to work with every agent from the first release on.

Each system replaces a running program its own way:

- Linux: `rename(2)` replaces a file atomically, and the running program keeps the old one. The agent's unit has
  `Restart=always`.
- macOS: Apple's "Updating Mac Software" says to replace signed code with a new file and never to change it in
  place, because the kernel caches its signature; the `installer` tool does this. `installer` hands the install to
  `installd`, which runs the package's scripts from `package_script_service`, outside the caller's processes.
  launchd restarts a `KeepAlive` daemon and ends what is left in its process group.
- Windows: a running executable cannot be overwritten. The service control manager stops and starts services, and
  gives a service's process id only while it runs. `MoveFileEx` with `MOVEFILE_REPLACE_EXISTING` renames one file
  over another. `ReplaceFile` keeps a backup, but one of its documented failures (1177) leaves no file under the
  replaced name. Windows does not end a process's children when it ends.

Windows Installer also stops, replaces and starts a service, and rolls back a failed install. It needs WiX or
msitools to build, a new product code or version for every build and a setting to allow a downgrade, and its
rollback ends with the install, before anyone knows whether the new agent serves.

Block at first sight asks the cloud only about files from the internet, and SmartScreen checks downloaded files,
so neither looks at a file the agent writes. The agent has no Authenticode signature yet (RL-08). Smart App
Control, when it is on, blocks unsigned code it cannot vouch for.

## Decision

1. **Identity.** An agent's build is the SHA-256 of its executable, which it reads when it starts: `/proc/self/exe`
   in Linux, its own path elsewhere. `scripts/build-guest-agent.sh` gives the source files of the dependencies and
   of the standard library one name for every builder, as panic messages carry them, and the Windows agent is
   linked without a time stamp. A signature is part of the macOS agent's bytes, and one made with an identity
   carries its time, so the script signs that agent again only when the unsigned binary or the signing changed. The
   version stays, for people.
2. **One build.** The host uses an agent of its own build only. An agent of any other build, older or newer, is
   replaced before any request reaches it, so an older app downgrades what a newer one installed. Two builds share
   nothing but the bootstrap, so the protocol number tells the host nothing and no rule bumps it.
3. **Bootstrap.** These stay as they are from the first release on. Messages may gain optional fields, which the
   other side ignores. `osmates-agent/tests/fixtures/bootstrap.json` holds them, and the agent's tests and
   `GuestAgentChannelTests` compare both ends with it.
   - The channels: vsock port 1023, and the USB serial port with its DTR and DCD (ADR-0028) and its device IDs,
     which RL-07 sets before the first release.
   - The frame of ADR-0032, the JSON-RPC 2.0 envelope, and the errors -32001, -32002 and -32003.
   - `hello` with `{"version": n}`, first on every connection. Its result carries `identity`: `version`, `build`,
     `os` (`linux`, `macos` or `windows`), `arch`, and `failedUpdate` with `build` and `reason` after an update
     that failed. An agent that does not serve `n` answers -32002 with `versions` and `identity` in the error's
     data.
   - `update/write` and `update/apply`, which any answered `hello` opens. Every other method needs a `hello` whose
     version the agent serves.
   - What an update relies on in each system. Linux: `/usr/local/bin/osmates-agent`, started without arguments.
     macOS: the package identifier and launchd label `com.osmates.agent`, and
     `/Library/Application Support/OSMates/osmates-agent` (since [ADR-0081](0081-macos-accessibility-tree.md),
     `OSMates Agent.app/Contents/MacOS/osmates-agent` in that folder). Windows: the service `OSMatesAgent`,
     `%ProgramFiles%\OSMates\osmates-agent.exe`, `<new executable> install`, which exits with 0 when it is done,
     `osmates-agent-previous.exe` and `osmates-agent-next.exe` beside it, and the failure record
     `update-failure.json`, `{"build", "reason"}`. Everywhere: the staging file, `osmates-agent.update` in Linux,
     `osmates-agent-update.pkg` in macOS and `osmates-agent-update.exe` in Windows, beside the agent.
4. **Transfer.** `update/write` adds a chunk of at most 512 KiB at the file's end, as bytes beside the JSON; offset 0
   starts a new file, and a file holds at most 64 MiB. One connection at a time owns the update, and another gets
   -32003; a file whose connection closes before `update/apply` is deleted. The agent names the file, in a folder
   only administrators can write. `update/apply` takes the size, the SHA-256 and the build the file installs,
   checks the first two, and flushes the file to disk. After it answers, the agent ends every connection and serves
   no one until it is replaced or the replacement failed.
5. **What travels.** Each system gets what installs the agent there: the executable for Linux and Windows,
   `OSMates Agent.pkg` for macOS. An update then installs the agent as a first install does, with a new launchd item
   or service setting when a build brings one. The build writes `Contents/Resources/GuestAgents.json`, which names
   each system's file, its SHA-256 and the SHA-256 of the agent it installs, all taken after signing. The worker
   reads the files into memory when it starts and checks them, so it sends its own build even if the app is
   replaced while it runs. The daemon finds the seed's and the answer disc's agents through it.
6. **Linux.** The agent renames the new file over its executable and flushes the folder before it answers, so a
   failure is the answer's error. Then it exits, and systemd starts the new one. The seed's script stages under
   another name, and whichever puts the app's build in place first wins.
7. **macOS.** The agent runs `installer -pkg ... -target /` in a process group of its own. The package's postinstall
   boots the daemon out and bootstraps it again, retrying for 10 seconds while launchd still removes the old job, as
   when someone installs it. `installer` writes to a file with no name rather than a pipe, since it still writes after
   postinstall has ended the agent. If it fails, the agent is still running, serves again and gives its last line as
   the reason. If it succeeds and the agent is still running, the agent exits and launchd starts the new one. Nothing
   rolls back once postinstall has booted the old agent out.
8. **Windows.** The agent starts the new executable's `install` outside any job object and waits for it. `install`:
   - notes the service's settings and process, copies the installed executable to `-previous` and itself to
     `-next`, and flushes both;
   - stops the service, which fails unless it reaches STOPPED within 30 seconds, and waits up to 15 seconds for the
     process to end;
   - moves `-next` over the old one with `MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH`, retrying for 15
     seconds while a helper still runs the old one;
   - sets the service up as its build wants, starts it, and waits up to 60 seconds for the new agent to delete
     `-previous`, which the agent does once it has answered its first `hello`;
   - otherwise stops the new service, moves `-previous` back, restores the settings, writes the failure record and
     starts the old agent. A `-previous` that cannot be moved back stays, the only copy left of the old agent.

   A file sits under the service's name at every step. If `install` fails before it stops the service, the old
   agent serves again. Setup's first logon runs the same command, with nothing to back up.

   Once Windows shuts down, the service control manager refuses the calls `install` makes, from opening it to starting
   the service, with `ERROR_SHUTDOWN_IN_PROGRESS`. That is the shutdown's doing, not the new agent's: `install` then
   writes no failure record. Refused before the old agent has stopped, it removes the copies it made and does not exit
   while that agent runs, since the agent waits for `install` and would serve on with its exit as the reason: it waits
   for the agent's process with no limit, or, before it has the process, until the shutdown ends `install` too. Refused
   the new agent's settings or start, it moves `-previous` back and tries to restore the settings, which the service
   control manager refuses as well, so the service keeps any settings `configure` wrote, the same for every build so
   far. The old agent serves after the boot naming no failure, and the host sends the update again (point 10).
9. **Failures.** An agent that kept running, or was put back, says why in its next `hello`, but for one put back
   because Windows shut down (point 8). On Windows the reason goes through `update-failure.json` beside the agent,
   since the agent put back is a new process. The next `update/write` at offset 0 clears it.
10. **Host.** The worker connects, updates and hands out connections in one step, one step at a time:
    - it picks the package by the machine's system, and a `hello` that names another system or architecture is a
      fault;
    - it sends the chunks one at a time, then `update/apply`, and waits up to 3 minutes for an agent to answer
      again. An agent of the app's build ends it, however it got there. A transfer cut short before `update/apply` is
      sent again within those 3 minutes, which also clears a failure an earlier attempt recorded, and so is one the
      agent answers with -32003 while a connection the worker gave up on still owns the update;
    - after `update/apply`, the old build that answers again without naming a failure of this update gets it again
      within those 3 minutes. By point 9 only an end of its process before the update took leaves that, such as a
      restart of the guest, which a Windows clone's first start can bring
      ([ADR-0055](0055-windows-suite-on-a-base-install.md)). The update fails when the agent names a failure or the 3
      minutes pass, never because the guest restarted;
    - it tries each pair of builds once while it runs; starting the machine again tries again. A reason that comes
      after it gave up is still recorded. A pair that failed only because the 3 minutes passed is tried again when an
      agent of that build answers later without naming a failure;
    - an agent it could not update serves no requests. They fail with the reason, cut to 1 KiB of printable text.
      The worker keeps that agent's connection open and idle, and looks again once the agent has gone;
    - requests wait for the update. Status, the heartbeat and the flush before a snapshot do not wait; they see the
      update, and such a snapshot is crash-consistent. A paste waits 10 seconds, as for a booting agent, and lets
      the next input go;
    - after a restore from memory, it sets the clock on the first connection it hands out.
11. **Trust.** The agent checks the SHA-256 and no signature. The host is the authority the agent obeys as root
    already, and only the host reaches its channel. Release builds sign for the systems' own checks: Developer ID and
    notarisation for the package (ADR-0019), Authenticode for Windows (RL-08). OSMates never adds a Defender
    exclusion and never turns Smart App Control off; until RL-08 a refused update is reported, with Windows' reason.
12. **What the user sees.** Nothing in the guest. The machine's events say `updating the guest agent from ... to
    ...`, then `guest agent ... connected` or `the guest agent could not be updated: ...`, each agent as its version
    and the first 8 digits of its build. `vm info` and `vm_info` show the agent that answers, an update in progress,
    and why an agent is not used. `vm start --wait agent` and `vm_start` return after the update. The update has no
    command of its own and no way to turn it off.

## Consequences

- Windows and macOS machines follow the app without a manual step, and so do Linux machines restored from memory.
- The bootstrap is fixed for good. Everything else changes freely, protocol numbers included, since two builds never
  use more than the bootstrap with each other.
- Agents built before this change do not identify themselves. The worker refuses them at once with that reason, as an
  agent it could not update, and development machines get the new agent by hand once.
- A Windows agent that cannot serve after an update is put back, so the next app can try again, unless the machine
  stops while `install` waits for it. On macOS it stays until the package is installed by hand, as the first time;
  on Linux until the next boot installs the seed's.
- An update ends the old agent and drops the processes it started: systemd ends them, elsewhere they run on with no
  agent. Ids a client holds from before a restore stop working.
- On Linux only the executable changes; the unit stays as cloud-init wrote it at the first boot.
- A clone of a machine with an old agent updates it at every start, throwaway runs too (ADR-0033), until the source
  itself has been started once.
- Until RL-08, Defender or Smart App Control may refuse a new agent. Its `install` then does not run, the old agent
  says why, and requests fail with that reason. With Smart App Control on, an unsigned agent does not run at all.
  On the Windows 11 development machine, where Smart App Control is in evaluation mode, Defender found nothing after
  any update. Windows may switch it on later, and it then refuses the next unsigned agent.
- A program that runs the agent's executable, today the clipboard helper for at most 10 seconds, holds an update on
  Windows until it ends. A helper that lives in a user session (WG-01, WG-03, WG-08) has to end when the service
  stops.
- The guest has no agent while an update runs, on Windows for up to about two and a half minutes, the sum of
  `install`'s waits, when the new one fails its check. From the `updating` event to the new agent's answer, an update
  took about 3 seconds on Linux, 9 to 23 on macOS and 1 to 13 on Windows.
- A restart of the guest during an update, as a Windows clone's first start can bring, costs the update a boot and a
  second transfer within the 3 minutes: 13 to 20 seconds on Windows from the `updating` event to the new agent's
  answer. The worker log says when it sent an update again.
- The macOS agent's build also depends on the folder it is built in, through the linker's UUID. Signed with an
  identity, it stays while `target/macos-signed` keeps that identity's copy, which is signed again only when the
  binary changes: a clean build, or a build of another commit and then of this one again, gives a new build, so
  macOS guests update once more. Ad hoc builds, as in CI, keep a copy of their own, and an ad hoc signature has no
  time. Linux and Windows agents are the same from any folder and any builder with the pinned toolchain.
- The reason of a failed update is text from the guest, which the host shows as it shows the guest's host name.
