# Save and restore a machine

Take a snapshot before you change a machine, then revert if it goes wrong. A machine needs 6 GiB of free space on its volume to take one.

## Take and revert snapshots

1. Select the machine and choose **Machine > Take Snapshot…**.
2. Enter a name. Select **Include Memory** to save the running state too.
3. Click **Take Snapshot**.

To go back, choose **View > Snapshots** (⌘2), select the snapshot and click **Revert…**. The confirmation says what you'll lose.

In Terminal:

```sh
osmates snapshot create dev --name clean --memory
osmates snapshot list dev
osmates snapshot revert dev clean
```

A snapshot with memory resumes where the machine was, with the same CPUs, memory and display. A stopped machine's snapshot holds only disks.

Reverting discards everything since the snapshot. A running machine is turned off without a shutdown, so unfinished writes to shared folders are lost.

The current state is saved first, unless you turned that off in the snapshot settings.

### Limits

- Temporary machines can't take snapshots.
- A running machine pauses for a moment. Saving memory adds about half a second per GiB in use.
- A Windows snapshot with memory needs free space equal to the machine's memory plus 1 GiB.
- A Linux machine with [3D acceleration](linux-use.md#use-3d-acceleration) on can't save memory. Turn 3D off and restart it first.
- A Linux machine with a display needs the USB controller driver in the guest to save memory. See [Linux guest isn't using its USB controller](known-issues.md#linux-guest-isnt-using-its-usb-controller).
- A fragmented disk makes snapshots slower. Windows can stall during the pause: see [Windows stalls around snapshots](known-issues.md#windows-stalls-around-snapshots).

## Use the Snapshots view

Choose **View > Snapshots** (⌘2) with a machine selected. In a machine window, choose **Machine > Show Snapshots**.

Select a snapshot to see its screen, its size and what a revert will do. Click a column heading to sort.

The **Contents** column reads **Memory and disk**, **Disk** or **Disk, as after a power cut**. The last one means the guest agent couldn't flush cached data first.

Listed sizes include blocks shared with the machine's disk, so deleting a snapshot frees less. `osmates snapshot list` shows the space a deletion frees.

To undo what an agent did, see [Take control from an agent](agent-control.md#undo-an-agents-changes).

## Keep, rename and delete snapshots

- **Keep:** select **Keep** in the row or inspector. A kept snapshot is never deleted automatically.
- **Rename:** select it and press Return. Names are unique within a machine.
- **Delete:** select it, press Delete and confirm.

In Terminal:

```sh
osmates snapshot edit dev clean --name fresh --keep
osmates snapshot delete dev fresh
```

## Schedule automatic snapshots

1. Open **Machine Settings… > Snapshots**.
2. Set **While Running** to **Every Hour** or **Every Day**.
3. Choose whether to include memory and how many snapshots to keep.

In Terminal:

```sh
osmates snapshot auto dev --every daily --memory
```

Without options, `snapshot auto` shows the current policy. Lowering **Keep** asks first, because it deletes the older snapshots.

While your Mac is hot or low on memory, a scheduled snapshot waits up to 30 minutes. Snapshots you take yourself don't wait.

These snapshots are taken for you:

| When | Kept |
|---|---|
| Before a revert | Newest 5 |
| Before the first start on a new OSMates version | Newest 5 |
| Before you install Windows drivers | Newest 5 |
| Before a macOS update. See [Update macOS inside a machine](macos.md#update-macos-inside-a-machine) | Newest 5 |
| Before a Windows firmware update. See [Update the firmware](windows-use.md#update-the-firmware) | Newest 5 |
| At the start of an agent session | Newest 3 |

Snapshots you take yourself are never deleted automatically. Agent snapshots show **Agent** as their origin, and **Keep** counts them together.

## Recover after an OSMates update

Before a machine first starts on a new version, a snapshot named `Before OSMates <version>` is saved. Revert to it if the update breaks the machine.

If the snapshot can't be saved, the machine doesn't start and the error says why. Temporary machines and `osmates run` clones don't get one.

## Go back to an earlier version

1. Read **Changed** in the release notes of the version you're leaving. It says whether older versions can still open the machines it started.
2. In **Settings > Updates**, turn off **Download and install updates automatically**.
3. Download the earlier version. Each release's notes link the one before it. During the beta, sign in at [osmates.com/beta](https://osmates.com/beta).
4. Replace OSMates in Applications and open it. If machines were running, see [Finish an update with machines running](install.md#finish-an-update-with-machines-running).
5. Revert each machine to `Before OSMates <newer version>`, then start it.
6. When the newer version is offered, choose **Skip This Version**.

Replace the app before you revert. Otherwise the next start runs the reverted machine on the newer version again.

## Let programs in a machine save and restore it

Let a program inside a machine ask for a snapshot, a revert or a restart. This is off by default.

1. Open **Machine Settings… > Agents**.
2. Turn on **Programs in This Machine May Ask for Snapshots, Reverts and Restarts**.
3. In the machine, run `osmates-agent host` as root or an administrator.

In Terminal on your Mac:

```sh
osmates agents allow guest --vm dev --scope snapshots --for always
osmates agents revoke guest --vm dev
```

Inside a Linux machine:

```sh
sudo osmates-agent host snapshot --name before-tests
sudo osmates-agent host list
sudo osmates-agent host revert before-tests
sudo osmates-agent host restart
sudo osmates-agent host status --json
```

- `snapshot` saves disks. Add `--memory` to save the running state. Without `--name`, the name is `Asked by <account>, <date and time>`.
- `list` and `revert` see only snapshots requested from inside the machine, not yours or your agents'.
- `restart` waits for the guest to shut down, then starts it again.
- `status` reports the last revert and restart. Add `--json` for one JSON object.

On Windows, run `osmates-agent host` from a command prompt. On macOS, use `sudo`. The program is `/usr/local/bin/osmates-agent` on Linux and macOS and `C:\Program Files\OSMates\osmates-agent.exe` on Windows.

Programs waiting on a snapshot or revert get these exit codes:

| Code | Meaning |
|---|---|
| `0` | Done |
| `1` | Refused, with a reason |
| `3` | The machine was reverted while the command waited |
| `64` | Invalid command |
| `69` | The guest agent or OSMates didn't answer |

Requests run one at a time, up to 10 per minute. A revert or restart is refused during an agent session or an update.

Your Mac shows no question for these requests. Find them in the library's **Activity** with **From** set to **Everyone**.
