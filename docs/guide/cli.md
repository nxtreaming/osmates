# The command line

`osmates` does what the app does, from a terminal or a script. This page covers what every command shares. The [Commands](https://osmates.com/docs/cli) reference has each command and option.

`osmates agent` is for AI agents rather than for you: it runs OSMates' tools in an agent's session. [AI agents](agents.md#let-an-agent-use-the-command-line) covers it.

## Find it

`osmates` lives in the app, at `/Applications/OSMates.app/Contents/Helpers/osmates`. Settings > General > Command Line puts it on your PATH, as [Install OSMates](install.md#add-the-command-line) says. `osmates --version` prints the build's version, and needs no `osmatesd`.

```sh
osmates --help
osmates vm create --help
```

## Name a machine

Commands take a machine by its name or its identifier. `vm start` also takes a spec file: a `VirtualMachineSpec` in JSON. A spec's `display`, such as `{"width": 1024, "height": 768, "scale": 1}`, gives the machine a screen, a keyboard and a pointer.

## Read the output from a script

Many commands take `--json`, and print machine-readable JSON:

```sh
osmates vm list --json
osmates vm info dev --json
osmates mcp clients --json
```

`vm events --json` and `audit show --json` print one JSON object a line. With `--json`, a command that fails prints its error as a JSON object on the last line of standard error. [Scripts and agents](api.md) has what stays the same from one release to the next, and the JSON Schema of each output.

## Check the exit code

`vm exec` and `osmates run` exit with:

- the program's status, or 1 when it's outside 0 to 255, as a Windows program's can be (`vm exec --json` has it whole);
- 128 plus the signal that ended it;
- 124 when it ran out of time;
- 125 when the command itself failed, with the reason on standard error.

That's what `timeout` does too. Control-C interrupts the program. Before the program starts, it cancels the start and exits 130.

Other commands exit 1 when they fail. They exit 75 when the same command can work later, as while two macOS machines run, and 65 when what you gave them is wrong, as an ISO for x64 PCs. A wrong command line exits 64. Control-C exits 130 once it cancelled what the command started, and a job someone else cancelled ends the command that followed it with 1, or 125 from `osmates run`. Below the error, they print a line for each step OSMates can take for you:

```
osmates: mac3 cannot start while mac1 and mac2 run: Virtualization.framework runs at most two macOS machines at once.
Shut one of them down, or wait for one to stop.
To start mac3 once one of the two stops: osmates vm start mac3 --queue
```

`vm exec` and `osmates run` print the same lines and still exit 125. `vm info` prints a failed machine's steps too. [Scripts and agents](api.md#exit-statuses) lists every status, and the error object `--json` prints instead of these lines.

A command that reaches the earlier osmatesd exits 75 while an update of OSMates isn't finished, and says what it waits for; `osmates mcp` answers each call with an error instead. Open OSMates to finish it, then run the command again. `osmates status` shows both versions and each machine and job the update waits for, with its id.

A command of another copy of OSMates than the one that runs the background service, of another version, names both copies and exits 1, or 125 from `vm exec` and `osmates run`. Running it again changes nothing. It prints the same command with the other copy's `osmates`, and when you started it through `~/.local/bin`, the `ln -sfn` line that points the link there. `osmates mcp` answers each call with the `mcp install` command to run with that copy.

A program keeps running through a guest agent that's slow or silent for a while. `vm exec` and jobs say so, and wait up to 10 minutes without an answer or a disk write, and an hour in all. Then they leave the program running, and name its PID.

## Run long work as a job

```sh
osmates vm exec --detach dev -- make -C /srv
osmates job list
osmates job status <job> --wait
osmates job output <job> --follow
osmates job cancel <job>
```

Jobs are kept for an hour after they end, and until `osmatesd` restarts.

## Create, list and delete machines

```sh
osmates vm images
osmates vm create dev
osmates vm list
osmates vm info dev
osmates vm delete dev
```

`vm create` records the creation before it downloads or copies anything.

- Control-C stops it, turns an installation off, and deletes what it made once the installation's process has quit. It keeps what it downloaded, for next time.
- A creation that fails, or that a restart of your Mac cut, waits in `vm list`. Carry on with `vm create <name> --resume`, or remove it with `vm delete`.
- Pass `--iso`, `--ipsw` or `--image` with its path again with `--resume` when `osmatesd` needs that file again.
- Stopping an installing machine, with `vm stop` or from its window, fails the creation the same way.

`vm import` brings in a machine from another Mac app: [Windows machines](windows.md#move-windows-from-another-app), [Linux machines](linux.md#move-linux-from-another-app) and [macOS machines](macos.md#move-macos-from-another-app) have the preparation and what stays behind.

```sh
osmates vm import --preparation-disc ~/Desktop/OSMates.iso
osmates vm import --check ~/Machines/Windows-11
osmates vm import ~/Machines/Windows-11 --name win11 --cpus 4 --memory 8G --password-stdin
osmates vm import ~/Machines/Windows-11.hdd --system-uuid B6D43842-9000-753E-9406-B310EAFA2B1E
osmates vm import ~/Machines/Windows-11 --new-identity
osmates vm import --resume win11 ~/Machines/Windows-11
osmates vm import ~/Machines/Debian --user dat --without-other-disks
osmates vm import ~/Machines/VM.bundle --new-identity
```

The command line opens the file `--iso`, `--ipsw` or `--image` names, and hands it to `osmatesd`, which reads a Windows ISO before it copies it. `vm import` hands the machine's folder the same way: what it holds, and the files the import reads. [Windows machines](windows.md#choose-the-edition-language-region-keyboards-and-time-zone) has `--edition`, `--product-key-stdin`, `--language`, `--region`, `--keyboard` and `--time-zone`, and [macOS machines](macos.md#language-region-time-zone-and-keyboard) has the last four for macOS. [Linux machines](linux.md#make-one-from-any-disk-image) has `--image` with a file or a URL, and `--user-data`.

`vm list` gives each machine's disk size, what its bundle takes on your Mac and its snapshots' part. `vm info` adds what the disk itself takes. They count as `du` does, so a snapshot's blocks it shares with the disk count in both. `--json` gives the bytes.

While a machine runs, `vm info` also gives the memory OSMates takes for it against its budget, as Activity Monitor counts it, with the command that gives the memory back once it stays over ([The app](app.md#see-what-machines-take)).

## Back up machines

```sh
osmates backups include
osmates backups exclude
osmates status
```

Machines stay out of Time Machine until you include them. `backups include` puts every machine's bundle back in, and `backups exclude` leaves them all out again. `status` says which is set. Snapshots stay on this Mac and don't replace a backup.

## Watch a machine

```sh
osmates vm events dev --follow
osmates vm logs dev --source console
osmates vm logs dev --source egress --follow
osmates vm screenshot dev --output screen.png
osmates vm text dev
osmates vm wait dev --until stable
```

`vm events` shows the guest agent, the login screen, prompts and state changes. `vm logs` reads the console, the worker, the events or the network access log, which it also reads by a deleted machine's identifier. `vm text` prints the text on the screen, with boxes.

## Drive a machine

```sh
osmates vm type dev "hello\n"
osmates vm key dev ctrl+c
osmates vm click dev 250 150 --button right --holding shift
osmates vm click dev 250 150 --frame 5e0c9b21-1287
osmates vm drag dev 100 100 300 200
osmates vm scroll dev 250 150 --dy 3
osmates vm elements win --mode interactive
osmates vm act win kqzxw41 set-value "hello"
osmates vm elements win --since 3f9a0c21
```

Coordinates are guest pixels from the top-left corner, as in screenshots. `vm scroll` turns whole notches one detent each; on OSMates' own engine a part of a notch scrolls that part, in a guest that scrolls by parts. With `--frame`, the frame `vm screenshot` printed, a click is refused once the display has shown another size, or the machine started again, since that screenshot. `vm type` types at the keyboard's pace, on a Windows or macOS machine on the layout the guest uses ([Windows machines](windows.md#type-on-the-guests-keyboard-layout), [macOS machines](macos.md#language-region-time-zone-and-keyboard)), and `vm key` sends a letter held with ⌘ or Control on macOS to the key that gives it there. `--method paste` goes through the guest's clipboard, and `auto` pastes what the layout cannot type. `vm elements` and `vm act` read and use the controls of a Windows or macOS machine, or of a Linux desktop, where a Wayland desktop gives no boxes. `--mode interactive` lists the ones that take an action, `--mode skeleton` 3 levels with each element's count of children, which `--ref` reads further, and `--since` the read id a read printed lists only what changed since that read.

`vm export` writes a shut-down machine's disk into a RAW or qcow2 file, as a job you can follow and cancel; [Linux machines](linux.md#export-a-disk) says how to bring it back:

```sh
osmates vm export dev ~/Desktop/dev.qcow2 --format qcow2
osmates vm export dev ~/Desktop/dev.img --replace
```

`vm start --no-window` starts a machine with its window closed. Screenshots and input still work, and its Dock icon opens the window. A snapshot revert that starts the machine again keeps the window closed.

## Change a machine

```sh
osmates vm set dev --cpus 4 --memory 8G --network shared:lab
osmates vm set win --shortcuts pc
osmates vm set win --clipboard both
osmates vm set win --processor-name "Lab CPU"
osmates vm set dev --disk 64G
osmates vm set dev --rosetta
osmates vm set dev --record on
osmates vm set win --no-mute --microphone
osmates vm set runner --keep-awake
osmates vm set runner --start-at-login
osmates vm egress dev --mode allowlist --allow example.com
osmates vm restart dev
```

CPUs, memory, the network, the disk, the processor's name and a Linux machine's Rosetta ([Linux machines](linux.md#run-x86_64-programs-with-rosetta)) change while the machine is shut down, CPUs and memory within the limits of your Mac. The rest change at once. `--record` is `off`, `on` or `video`, which also keeps a video of the display ([AI agents](agents.md#record-what-agents-do)). `--mute` and `--microphone`, and their `--no-` forms, are for Windows and macOS machines, on macOS from the machine's next start ([macOS machines](macos.md#hear-and-record-sound)): the microphone is off until you turn it on, and macOS asks once then; for a macOS machine, when a run first opens your Mac's input at its next start. `--keep-awake` keeps the Mac from going to sleep on its own while the machine runs; closing the lid, the Apple menu's Sleep and a low battery still sleep the Mac, and the machine pauses until it wakes ([When the Mac sleeps](app.md#when-the-mac-sleeps)). `--start-at-login` starts the machine without a window each time you log in to the Mac, and resumes it if it was suspended; with FileVault on, after a power loss that waits until someone logs in ([Start a machine when you log in](app.md#start-a-machine-when-you-log-in)). `vm egress` sets what the machine may reach, and `vm restart` shuts it down and starts it again, which an allowlist on a running Linux or macOS machine waits for ([Network](network.md#limit-what-a-machine-reaches)). [The app](app.md#change-a-machines-settings) has the same settings.

## Change a disc

```sh
osmates vm disc insert win ~/Downloads/tools.iso
osmates vm disc eject win
osmates vm disc eject win --force
```

The disc goes in or out while the machine runs, and a shut-down machine gets it at its next start. A guest that's using the disc gets 10 seconds to let it go; one that doesn't makes `vm disc eject` exit 75, and `--force` takes the disc out anyway. `--drive` picks a drive other than the first. A link, a file that isn't a disc image's size, or one in OSMates' own folders exits 65. [The app](app.md#insert-a-disc) has the same.

## Read the audit trail

```sh
osmates audit show dev --since 2026-10-28
osmates audit show --session 812@1793170992 --json
osmates audit show --newest-first --limit 100
osmates audit machines --json
osmates audit verify
osmates audit verify --against /Volumes/Backup/OSMates-Audit
```

`audit show` prints the trail's records, oldest first, or its own JSON lines with `--json`. `--newest-first` starts at the trail's end and takes no machine or session; `--limit` stops after that many records. `audit verify` checks every record's hash and the chain between them, and names the file and line of each one that was changed, rewritten or deleted. `--against` also checks a copy of the trail's files, such as one Time Machine keeps. It exits 0 when it finds nothing wrong and 1 otherwise. Reading a backup needs Full Disk Access for your terminal. [AI agents](agents.md#see-what-agents-did) has what the trail keeps.

## Read recordings of agents' sessions

```sh
osmates recordings list dev --json
osmates recordings show rec-0123456789ab
osmates recordings show rec-0123456789ab --json
osmates recordings export rec-0123456789ab --to ./session
```

`recordings list` prints each recording with its machine, agent, when it opened and closed, its calls and its size. `recordings show` prints a line for each step with its tool, how it ended and its screens, or the whole trajectory with `--json`; it never prints what a program printed. `recordings export` writes `trajectory.json` with `images/`, `trees/`, `casts/` and `video/` into a new or empty folder, and exits 1 naming each file that differs from the recording or is missing, a recording the audit trail doesn't match, or one that is still open. A call the audit trail has no result for, such as one cut by osmatesd's exit, is printed as a note. [AI agents](agents.md#record-what-agents-do) has what a recording keeps.

## Serve MCP over HTTP

```sh
osmates remote set local on
osmates remote token create my-client --profile operator
osmates remote tokens --json
osmates remote connections
osmates remote token revoke my-client
osmates remote set local off
```

`remote set local on` serves OSMates' MCP tools at `http://127.0.0.1:7330/mcp` for clients on this Mac; each needs a token you make, as `Authorization: Bearer <token>`. `token create` prints the token once. `remote status` says whether it's on and how many tokens and sessions there are. [Remote](remote.md) has the rest.

## Pair your Macs

```sh
osmates remote set network on
osmates remote pair
osmates remote pair --to studio.local
osmates remote devices --json
osmates mcp --mac studio
osmates mcp install claude-code --mac studio
osmates remote unpair studio
osmates remote key allow
osmates remote key new
```

`remote set network on` lets your other Macs connect on port 7331 of your network or your own VPN. `remote pair`, on the Mac with the machines, waits 5 minutes for another Mac and asks you for the code it shows; `remote pair --to`, on the other Mac, connects, shows the code and asks you to confirm that the first Mac said it paired. Both need a terminal to ask in. `remote devices` lists the Macs that may connect to this one and those this one reaches, with their keys. `mcp --mac` serves a paired Mac's machines to an agent on standard input and output, as an agent session on that Mac. `remote status` also says whether This Network listens and this Mac's key, and `deviceKey` when the key needs you: after a build from source the keychain asks before OSMates uses it, and `remote key allow` shows its dialog on this Mac's screen, where Always Allow keeps the key and every pairing. `remote key new` makes a new key when the old one is gone or refused, after asking, unless you pass `--yes`; every paired Mac then pairs again. [Remote](remote.md#pair-your-macs) has the rest.

## Collect diagnostics

```sh
osmates diagnostics dev
osmates diagnostics --list
```

`diagnostics` saves the archive Help > Collect Diagnostics… saves, into the current folder or where `--output` says. [Report a problem](diagnostics.md) has its options and what it holds.
