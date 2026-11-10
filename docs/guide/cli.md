# Use the command line

Run `osmates` in Terminal to create machines, run programs and use the desktop from a script. The [Commands reference](https://osmates.com/docs/cli) lists every command and option, also available in [cli.json](../reference/cli.json).

## Set up Terminal

[Add the command line](install.md#add-the-command-line), then open a new Terminal window and try:

```sh
osmates --version
osmates --help
osmates vm create --help
```

The command lives at `/Applications/OSMates.app/Contents/Helpers/osmates`. `--version` works without the background service running.

For an AI agent's shell, use [`osmates agent`](agents.md#let-an-agent-use-the-command-line). Other commands act as you and use your access.

## Create, list and delete machines

1. See the available images with `osmates vm images`.
2. Create a machine. This example uses the default Linux image:

```sh
osmates vm create dev
```

3. List your machines or inspect one:

```sh
osmates vm list
osmates vm info dev
```

When you no longer need the machine, delete it with `osmates vm delete dev`.

To make many machines from one that stays as it is, make it a template and clone it:

```sh
osmates template make base
osmates vm clone base web
osmates template list
```

See [Make machines from a template](templates.md).

Commands accept a machine's name or identifier. `vm list` shows its disk size, the space its bundle uses on your Mac and its snapshots' share. `vm info` also shows the disk's actual space use. Counts follow `du`: blocks shared by a disk and snapshot count in both. Add `--json` for bytes.

While a machine runs, `vm info` shows its memory use and budget, measured as Activity Monitor measures them. If it stays over budget, it suggests a command to reclaim memory. See [See what machines take](app.md#see-what-machines-take).

### Continue an interrupted creation

OSMates records the creation before downloading or copying anything. If it fails or your Mac restarts, it stays in `vm list`.

1. Run `osmates vm create dev --resume` to continue.
2. Supply `--iso`, `--ipsw` or `--image` with the path again if OSMates needs the file.
3. To abandon it, run `osmates vm delete dev`.

Control-C cancels creation, turns off any installation and removes its files after the installation process exits. Downloaded files stay for next time. Stopping an installing machine from its window or with `vm stop` leaves a failed creation you can resume.

### Choose installation files and language

Use `--iso` for Windows, `--ipsw` for macOS or `--image` for a Linux disk image. The command opens the local file for the background service. OSMates reads a Windows ISO before copying it.

- [Create Windows](windows.md#choose-the-edition-language-region-keyboards-and-time-zone) covers `--edition`, `--product-key-stdin`, `--language`, `--region`, `--keyboard` and `--time-zone`.
- [Set macOS language and region](macos.md#choose-language-region-time-zone-and-keyboard) covers the last four options for macOS.
- [Set Linux language and region](linux.md#choose-language-region-time-zone-and-keyboard) covers them for Linux.
- [Use a Linux disk image](linux.md#make-one-from-any-disk-image) covers files, URLs and `--user-data`.

## Start a machine

```sh
osmates vm start dev
```

Add `--no-window` to start with the window closed. Screenshots and input still work. Click its Dock icon to open the window. A snapshot revert that restarts the machine keeps the window closed.

`vm start` also accepts a `VirtualMachineSpec` JSON file. A spec's `display` value gives it a screen, keyboard and pointer, for example `{"width": 1024, "height": 768, "scale": 1}`.

## Import a machine

Shut the machine down in its original app first. Read the preparation steps for [Windows](windows.md#move-windows-from-another-app), [Linux](linux.md#move-linux-from-another-app) or [macOS](macos.md#move-macos-from-another-app).

1. For Windows preparation, save the disc with `osmates vm import --preparation-disc ~/Desktop/OSMates.iso`.
2. Check what will come across:

```sh
osmates vm import --check ~/Machines/Windows-11
```

3. Import the machine:

```sh
osmates vm import ~/Machines/Windows-11 --name win11 --cpus 4 --memory 8G --password-stdin
```

The command opens the machine's folder and the files needed for the import. Use these forms when they fit your source:

```sh
osmates vm import ~/Machines/Windows-11.hdd --system-uuid B6D43842-9000-753E-9406-B310EAFA2B1E
osmates vm import ~/Machines/Windows-11 --new-identity
osmates vm import --resume win11 ~/Machines/Windows-11
osmates vm import ~/Machines/Debian --user alex --without-other-disks
osmates vm import ~/Machines/VM.bundle --new-identity
```

## Run a program

Run a command inside a running machine. Put the program and its arguments after `--`:

```sh
osmates vm exec dev -- uname -a
```

Control-C interrupts a running program. Before it starts, Control-C cancels the start. See [Check the exit status](api.md#check-the-exit-status) for program exit codes, JSON results and cancellations.

If the guest agent stops answering, the program keeps running. OSMates waits up to 10 minutes without an answer or disk write, and at most an hour in total. Then it reports the PID and leaves the program running.

## Run long work as a job

1. Start the program with `--detach` and keep the job identifier it prints:

```sh
osmates vm exec --detach dev -- make -C /srv
```

2. Follow its status or output, replacing `<job>` with that identifier:

```sh
osmates job list
osmates job status <job> --wait
osmates job output <job> --follow
```

3. To cancel it, run `osmates job cancel <job>`.

Completed jobs stay for an hour, unless the background service restarts first.

## Watch a machine

```sh
osmates vm events dev --follow
osmates vm logs dev --source console
osmates vm logs dev --source egress --follow
osmates vm screenshot dev --output screen.png
osmates vm text dev
osmates vm wait dev --until stable
```

`vm events` shows guest agent changes, the login screen, prompts and state changes. `vm logs` reads console, worker, event or network access logs. Network access logs can also be read by a deleted machine's identifier.

`vm text` reads the screen's text and gives a box for each result.

## Drive a machine

1. Take a screenshot with `osmates vm screenshot dev --output screen.png`.
2. Read coordinates from that image, in pixels from its top-left corner.
3. Click or type. Replace the example frame with the one the screenshot command printed:

```sh
osmates vm click dev 250 150 --frame 5e0c9b21-1287
osmates vm type dev "hello\n"
osmates vm key dev ctrl+c
```

The frame prevents a click after the display has changed size or the machine has restarted. Take another screenshot if the click is refused.

Other pointer actions include:

```sh
osmates vm click dev 250 150 --button right --holding shift
osmates vm drag dev 100 100 300 200
osmates vm scroll dev 250 150 --dy 3
```

Scrolling whole notches turns the wheel one detent each. On Windows, fractional notches scroll by that amount when the program supports it.

### Type on the guest's keyboard

`vm type` types at keyboard speed. Windows and macOS use the guest's keyboard layout. Linux types only on the US layout. On macOS, `vm key` sends a letter with Command or Control to that layout's matching key.

Use `--method paste` to paste through the guest's clipboard. The default, `auto`, pastes text the layout can't type. See [Windows keyboard layouts](windows.md#type-on-the-guests-keyboard-layout) and [macOS keyboard layouts](macos.md#choose-language-region-time-zone-and-keyboard).

### Use controls by their references

Read controls with `vm elements`, then pass a returned reference to `vm act`:

```sh
osmates vm elements win --mode interactive
osmates vm act win kqzxw41 set-value "hello"
osmates vm elements win --since 3f9a0c21
```

Replace the example reference and read identifier with values from your result. These commands work in Windows, macOS and Linux desktops. Wayland desktops return controls without position boxes.

`--mode interactive` lists controls that take actions. `--mode skeleton` reads three levels and counts their children; use `--ref` to read further. `--since` with a previous read identifier returns only changes.

## Change a machine

Shut the machine down before changing CPUs, memory, the network connection, disk size, processor name or Linux Rosetta. CPU and memory values must fit your Mac.

```sh
osmates vm set dev --cpus 4 --memory 8G --network shared:lab
osmates vm set dev --disk 64G
osmates vm set dev --rosetta
osmates vm set win --processor-name "Lab CPU"
```

[Run x86_64 programs with Rosetta](linux.md#run-x86_64-programs-with-rosetta) explains the Linux setting. [Change a machine's settings](app.md#change-a-machines-settings) covers the same controls in the app.

These settings can change while the machine runs:

```sh
osmates vm set win --shortcuts pc
osmates vm set win --clipboard both
osmates vm set dev --record on
osmates vm set win --no-mute --microphone
osmates vm set runner --keep-awake
osmates vm set runner --start-at-login
osmates vm set server --watchdog
osmates vm egress dev --mode allowlist --allow example.com
```

- `--record` takes `off`, `on` or `video`. See [Record what agents do](agents.md#record-what-agents-do).
- `--mute` and `--microphone`, with their `--no-` forms, control sound. See [Windows sound](windows.md#hear-and-record-sound), [macOS sound](macos.md#hear-and-record-sound) or [Linux sound](linux.md#hear-and-record-sound) for when changes apply.
- `--keep-awake`: see [Keep a machine running while you're away](app.md#keep-a-machine-running-while-youre-away).
- `--start-at-login`: see [Start a machine when you log in](app.md#start-a-machine-when-you-log-in).
- `--watchdog`: see [Restart a machine that stops responding](app.md#restart-a-machine-that-stops-responding).
- `vm egress`: see [Limit what a machine reaches](network.md#limit-what-a-machine-reaches), including when a change needs a restart.

## Change a disc

```sh
osmates vm disc insert win ~/Downloads/tools.iso
osmates vm disc eject win
```

Discs change while the machine runs. A shut-down machine receives the change at its next start. Use `--drive` to choose a drive other than the first.

If the guest is using a disc, it gets 10 seconds to release it. Otherwise eject exits 75. To remove it anyway, run `osmates vm disc eject win --force`.

A symbolic link, a file with an invalid disc-image size or a file in OSMates' own folders gives status 65. See [Insert a disc](app.md#insert-a-disc) for the app controls.

## Export a disk

Use `osmates vm export` to write a RAW or qcow2 file. See [Export a disk](files.md#export-a-disk) for commands, overwrite rules and how to import it again.

## Move a machine to another drive

Use `osmates vm volumes` to list the volumes, `osmates vm create --volume` to create a machine on one and `osmates vm move-to` to move a shut-down machine. See [Keep machines on another drive](volumes.md) for what a move copies and what happens while a drive is away.

## Back up machines

Use `osmates backups include` or `osmates backups exclude` to change whether Time Machine backs up machines. See [Back up machines with Time Machine](app.md#back-up-machines-with-time-machine) for defaults and exclusions.

## Give a machine a token

Use `osmates credential add` to keep a token in your Keychain and `osmates credential grant` to give a machine its placeholder. See [Keep tokens out of your machines](credentials.md) for hosts, grants and trust.

## Read the audit trail

```sh
osmates audit show dev --since 2026-10-28
osmates audit show --session 812@1793170992 --json
osmates audit show --newest-first --limit 100
osmates audit machines --json
osmates audit verify
osmates audit verify --against /Volumes/Backup/OSMates-Audit
```

`audit show` prints records oldest first, or their stored JSON lines with `--json`. `--newest-first` reads from the end and can't be combined with a machine or session. `--limit` caps the number of records.

`audit verify` checks record hashes and the chain between them. It names the file and line of changed, rewritten or deleted records. Status 0 means no problems found; 1 means a check failed.

Use `--against` to compare a saved copy, such as a Time Machine backup. Reading a backup requires Full Disk Access for Terminal. See [See what agents did](agents.md#see-what-agents-did) for what the trail keeps.

## Read recordings of agents' sessions

```sh
osmates recordings list dev --json
osmates recordings show rec-0123456789ab
osmates recordings show rec-0123456789ab --json
osmates recordings export rec-0123456789ab --to ./session
```

Replace the example identifier with one from `recordings list`. The list shows the machine, agent, start and end, calls and size. `show` lists each step's tool, result and screens. With `--json`, it returns the whole trajectory. It doesn't print program output.

`export` writes `trajectory.json` and the `images/`, `trees/`, `casts/` and `video/` folders into a new or empty folder. It exits 1 for missing or changed files, a mismatch with the audit trail or a recording still in progress. It notes calls without a recorded result, such as one interrupted by the background service exiting.

See [Record what agents do](agents.md#record-what-agents-do) for what recordings contain.

## Serve MCP over HTTP

Follow [Turn on MCP over HTTP](remote.md#turn-it-on), then [make a token](remote.md#make-a-token) and [point your client at it](remote.md#point-a-client-at-it). Each procedure includes its Terminal commands.

`osmates remote status` shows whether the server is on and counts its tokens and sessions. See [Check or disconnect clients](remote.md#check-or-disconnect-clients) to inspect or remove access.

## Pair your Macs

Follow [Pair from Terminal](remote.md#pair-from-terminal) on both Macs. Use `osmates remote devices --json` to list their identifiers and keys.

`osmates mcp --mac studio` serves the paired Mac's machines over standard input and output. To register it with a client, follow [Drive another Mac's machines](agents.md#drive-another-macs-machines).

If the keychain refuses access, follow [Restore access to this Mac's key](remote.md#restore-access-to-this-macs-key).

## See this Mac's edition

```sh
osmates account
```

It shows the edition, how many machines can run at once and the Pro features. Add `--json` for a script.

OSMates Free runs two machines at once. A third start is refused. Add `--queue` to `osmates vm start` and it waits for one to stop.

## Read the output from a script

```sh
osmates vm list --json
osmates vm info dev --json
osmates mcp clients --json
```

See [Write scripts for OSMates](api.md) for JSON output formats, errors, schemas and compatibility between releases.

## Recover from a failed command

Read the suggested commands below an error. `vm info` also shows recovery steps for a failed machine. See [Check the exit status](api.md#check-the-exit-status) when handling failures in a script.

For an unfinished update, follow [Finish an update with machines running](install.md#finish-an-update-with-machines-running). `osmates status` shows both versions and the machines or jobs still running.

If your command belongs to a different version in another app copy, retrying won't help. The error names both copies and gives a command using the correct one. It also gives a replacement link command when you used `~/.local/bin`. MCP errors instead give the matching `mcp install` command. These failures exit 1, or 125 for `vm exec` and `osmates run`.

## Collect diagnostics

Use `osmates diagnostics` to save an archive or add `--list` to preview it. See [Collect diagnostics from the command line](diagnostics.md#collect-diagnostics-from-the-command-line) for options and output locations.
