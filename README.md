# OSMates

A native macOS app that runs macOS, Linux and Windows virtual machines on Apple silicon and lets AI agents
operate them over MCP. OSMates uses public Apple APIs only.

Status: early development. See [`docs/architecture.md`](docs/architecture.md) for how the code is
organised and [`docs/adr`](docs/adr) for the decisions behind it.

## Requirements

- macOS 27 on an Apple silicon Mac
- Xcode 27.1 or later (Swift 6.4)
- [rustup](https://rustup.rs), for the guest agent; the build installs the Rust toolchain that
  `osmates-agent/rust-toolchain.toml` pins
- autoconf, automake and libtool (`brew install autoconf automake libtool`), to build libtpms

Signing uses the development team in `Configs/Shared.xcconfig`.

## Building and testing

```sh
make build          # builds and signs .build/xcode/Build/Products/Debug/OSMates.app
make test           # unit tests of the shared modules, the guest agent and the release's appcast check
make build-tests    # builds the unit tests as Xcode does, through the OSMates scheme's test plan
make integration    # end-to-end tests with real VMs (builds the app, an agent variant, the state probe and the Linux test guest)
make windows-base   # installs the Windows suite's base from OSMATES_WINDOWS_ISO, or names the one that matches
make uitest         # the app's UI tests, with Automation Mode on; OSMATES_WINDOWS_ISO and OSMATES_MACOS_IPSW add installs
make contract       # real MCP clients against a machine; they call models (CLIENTS=claude,codex,gemini,cursor)
make agent          # builds only the guest agents, into .build/agent
make libtpms        # builds libtpms and OpenSSL's libcrypto for the TPM; build, build-tests and test do it first
make format         # formats the Swift sources with swift-format and the Rust sources with cargo fmt
make lint           # checks formatting, and the guest agent with clippy
make check          # lint and unit tests
make release VERSION=0.2.0   # a notarized release of this commit, with its appcast; CONTRIBUTING lists what it needs
make publish VERSION=0.2.0   # uploads that release to downloads.osmates.com
```

`make integration` registers the `osmatesd` LaunchAgent for the duration of the run and unregisters it
afterwards. The first run downloads Alpine Linux into `.cache/` to build the test guest. `make uitest` does the
same for the UI tests, which use your library with machines of their own. One such run goes at a time for your user
account; a second one says which checkout holds it and waits.

In Xcode, Product > Test on the `OSMates` scheme runs the Swift unit tests through `UnitTests.xctestplan`, and so do
the test tools of Xcode's MCP server. Run `make libtpms` once first, and again after `scripts/build-libtpms.sh`
changes.

## Installing a release

A release is a notarized disk image, `OSMates-<version>.dmg`, from `https://downloads.osmates.com`. Open it, drag
OSMates to Applications and open it from there: macOS asks once whether to open an app downloaded from the Internet.
Opened on the disk image, OSMates does not register its background service and says to move it first
([ADR-0083](docs/adr/0083-notarized-releases-and-sparkle-updates.md)).

A release updates itself with [Sparkle](https://sparkle-project.org) while the app is open, so updates are found only
then: OSMates > Check for Updates…, or Settings > Updates, which has Sparkle's automatic check and automatic download,
and Include beta versions for the beta channel. Sparkle asks at the second launch whether to check automatically.
Only a release checks for updates: no other build, such as `make build`'s, carries Sparkle's key.

## Using the app

The app is a library of your machines: each with its system, state and the newest picture of its screen, which a
stopped machine keeps. Search the sidebar by name, system or state. Start (⌘R), Shut Down (⇧⌘R), Show Window and
Delete… (⌘⌫) act on the selected machine, from the Machine menu, the toolbar or its context menu; Return or a
double-click starts a stopped machine and brings a running one's window forward, or opens a terminal on a running
headless one. A machine without a display is marked Headless, and its detail, like every library machine's, has an
SSH section: the address, the command with Copy, Open in Terminal, which runs `osmates ssh <name>` in your default
terminal, and Open in VS Code, which opens the account's home over Remote-SSH and first offers to add the Include
below when it is missing ([ADR-0056](docs/adr/0056-ssh.md)). While a machine on OSMates' own engine runs and is not
paused, a Windows machine for one, its detail shows how busy the guest kept its CPUs and the CPU and power it takes on
the Mac ([ADR-0076](docs/adr/0076-processors-caches-and-activity.md)). A machine that shuts down keeps Show
Window and has Force Stop…, which warns while Windows installs updates. A machine's window belongs to its own process,
and comes back from the Dock when it was closed. New Machine… (⌘N) chooses a system: Debian, Ubuntu or
Fedora, macOS from Apple or from an IPSW file, or Windows 11 for Arm from Microsoft's ISO image. Its form takes the
name, CPUs, memory, disk, display and account, says what is wrong as you type, and shows the space the machine needs
on the library's volume. The installation file can stay in Downloads: the app hands it to the background service,
which copies it without asking for access to the folder. The new machine's row shows its progress; quitting the app
stops nothing, and a download goes on by itself after the background service restarts. An installation's window
closes when the installation ends; Start in the library opens the new machine in a window of its own
([ADR-0063](docs/adr/0063-a-creations-worker-ends-with-its-creation.md)). Settings shows the background service
([ADR-0047](docs/adr/0047-library-window-and-machine-creator.md)) and what quitting a machine does.

Each machine has a Snapshots window and a Machine Settings… window, from the Machine menu of the app and of the
machine's own window. Snapshots lists them newest first, with the screen when each was taken, what it holds, why it was
taken and what deleting it frees: Take Snapshot…, Revert…, Rename, Keep, Quick Look (Space) and Delete…. A revert saves
the machine first, and a snapshot with memory brings back the processors, memory and display it was taken with. A Linux
machine with a display has its memory saved only while its guest drives the USB controller of the display's keyboard
and pointer, as the library's images do; otherwise the snapshot says why and saves nothing, and one OSMates takes
itself keeps the disks only. After an
agent's session, Undo Session… there takes back everything since its snapshot in one step, and the machine as it was is
kept too. OSMates keeps 5 snapshots taken before reverts and the last 3 of agents' sessions; the Snapshots pane of the
settings changes the 5 and adds hourly or daily ones. The settings change processors, memory and the network while the
machine is shut down, and the display, the clipboard and a Windows machine's shared folders at any time
([ADR-0079](docs/adr/0079-snapshots-and-machine-settings.md)).

A machine's window has the machine's menus and a toolbar: Start, Pause or Resume, Shut Down, Take Snapshot, Keys and,
for Windows, Clipboard. Click into the display and every key goes to the guest, ⌘Q and ⌘W too; ⌘V still pastes the
Mac's clipboard into a Windows guest. Control-Option, or Machine > Release Keyboard, gives the keyboard back to the
Mac. A window that the CLI or an agent opened takes no keys, ⌘W and ⌘R included, until you click in it: the click that
brings it forward only does that, and a click into the display captures
([ADR-0074](docs/adr/0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md)).
A Windows or Linux machine takes Mac Style keyboard shortcuts unless Machine > Keyboard Shortcuts says PC Style:
⌘C is Ctrl+C, ⌘Tab Alt+Tab, ⌘Space the Windows or Super key and, on Windows, ⌘Q Alt+F4; in PC Style ⌘ is the Windows
key. Captured full screen takes ⌘Tab; ⌘Space, Mission Control and ⌘Tab in a window go to the guest once Machine >
Keyboard Shortcuts > Allow System Shortcuts… has OSMates trusted for Accessibility, which the alert there explains.
Keys sends what stays with the Mac and keys a Mac keyboard lacks, such as Print Screen and Insert. ISO keys land where
they are printed; JIS keys need the engine or a macOS guest
([ADR-0054](docs/adr/0054-keyboard-shortcuts-and-layouts.md)). Dragging the window changes the guest's resolution on
every machine whose guest takes it; full screen hides the menu bar and the Dock while the keyboard is captured. Shut
Down asks the guest, which may decline, and leaves the window with Start once it has shut down; unlike `vm stop`, it
never has the agent close the apps of Windows or macOS. It wakes Windows' display before it presses the power button,
says Installing Updates while Windows does, and Did Not Shut Down when the guest still runs 2 minutes later. Force Stop
asks first, and warns while Windows works on its shutdown. Pause holds the machine, its clock standing still
([ADR-0048](docs/adr/0048-the-machine-window.md), [ADR-0060](docs/adr/0060-stops-wait-for-windows-servicing.md)).
Machine > Suspend, and Suspend in the Dock menu, save the machine's memory to its bundle and turn it off. Quitting a
machine, with ⌘Q in its window once the keyboard is released or from its Dock icon, asks whether to suspend or shut it
down, unless Settings > General says which; logging out or restarting the Mac suspends it without asking, or shuts it
down when Settings says Shut Down. Start, or Resume in the library, brings it back where it was, also after the Mac
restarts. A temporary machine has nothing to suspend to, so a quit can only shut it down
([ADR-0064](docs/adr/0064-hypervisor-memory-and-suspend.md),
[ADR-0091](docs/adr/0091-quitting-a-machine-asks-first.md)). The same holds for a Linux machine with a display whose
guest has no driver for the USB controller of its keyboard and pointer, and `vm suspend` says why
([ADR-0079](docs/adr/0079-snapshots-and-machine-settings.md)).

## Using a build by hand

To use a build by hand:

```sh
APP=.build/xcode/Build/Products/Debug/OSMates.app
"$APP/Contents/MacOS/OSMates" --register-daemon    # or open the app and choose Register
OSMATES="$APP/Contents/Helpers/osmates"
"$OSMATES" --version                                     # the build's version; needs no osmatesd
"$OSMATES" status
"$OSMATES" vm images                                     # what machines can be made from, with defaults
"$OSMATES" vm create dev --memory 4G --disk 32G --ssh-key ~/.ssh/id_ed25519.pub
"$OSMATES" vm start dev --wait agent                     # or a spec file: vm start <spec.json>
"$OSMATES" vm info dev                                   # state, system, agent, addresses, screen, snapshots, disk, activity
"$OSMATES" vm list                                       # machines, and creations with their progress
"$OSMATES" vm events dev --follow                        # the agent, the login screen, prompts, state changes
"$OSMATES" vm logs dev --source console                  # or worker, or events
"$OSMATES" vm screenshot <machine> --output screen.png
"$OSMATES" vm text <machine>                             # the text on the screen, with boxes
"$OSMATES" vm elements win                               # a window's controls, with refs and boxes
"$OSMATES" vm act win kqzxw41 set-value "hello"          # or invoke, toggle, expand, select, focus
"$OSMATES" vm wait <machine> --until stable              # or --since <frame>, for the next change
"$OSMATES" vm type <machine> "hello\n"                   # --method paste goes through the guest's clipboard
"$OSMATES" vm key <machine> ctrl+c
"$OSMATES" vm click <machine> 250 150 --button right --holding shift
"$OSMATES" vm drag <machine> 100 100 300 200
"$OSMATES" vm scroll <machine> 250 150 --dy 3
"$OSMATES" ssh dev                                       # a shell over ssh, with the machine's own key
"$OSMATES" ssh dev -- uname -a                           # arguments for ssh after --
"$OSMATES" ssh-config install                            # then ssh dev, scp, rsync and editors reach it by name
"$OSMATES" ssh-config uninstall                          # removes exactly what install added
"$OSMATES" vm exec dev -- uname -a                       # through the guest agent, as root
"$OSMATES" vm exec dev --user "$USER" -- sh -c 'echo $HOME'
tar c src | "$OSMATES" vm exec -i dev -- tar x -C /srv   # input and output stream, however large
"$OSMATES" vm exec --detach dev -- make -C /srv          # a job: follow it with osmates job
"$OSMATES" job list                                      # and job status, output, cancel
"$OSMATES" vm copy notes.txt dev:/tmp/                   # files and folders; back: vm copy dev:/tmp/notes.txt .
"$OSMATES" vm clone dev scratch --ephemeral              # a copy with its own identity, deleted when it stops
"$OSMATES" run dev --copy-in src:/srv/src -- make -C /srv/src test   # one command in a throwaway clone
"$OSMATES" vm clone dev sbx --preset agent-sandbox       # ephemeral, no shares, clipboard off, for an agent
"$OSMATES" vm start sbx --wait agent
"$OSMATES" workspace push sbx ~/Projects/app             # a copy of the repository, at /home/<user>/app
"$OSMATES" workspace diff sbx                            # the guest's changes as a patch, and a report beside it
"$OSMATES" snapshot create dev --name clean --memory   # the machine keeps running
"$OSMATES" snapshot list dev                            # ids, why each was taken, what deleting it frees
"$OSMATES" snapshot revert dev clean                    # saves the machine first, unless its policy says not to
"$OSMATES" snapshot edit dev clean --name fresh --keep  # a kept snapshot is never deleted automatically
"$OSMATES" snapshot auto dev --every daily --memory     # automatic snapshots; without options, the policy
"$OSMATES" vm pause dev                                  # holds the guest; vm resume lets it run on
"$OSMATES" vm suspend dev                                # saves its memory and turns it off; vm start resumes it
"$OSMATES" vm stop dev                                   # vm stop --discard throws a suspended machine's memory away
"$OSMATES" vm delete dev                                 # also stops and deletes a creation
"$OSMATES" vm compact dev                                # rewrites a stopped machine's disk image in fewer pieces
"$OSMATES" vm create dev --resume                        # goes on with an interrupted creation
"$OSMATES" vm create web --image https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2 \
    --checksum https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2.sha256 \
    --user-data setup.yaml                               # any arm64 cloud image, with your cloud-init user-data
"$OSMATES" vm create box --image ~/Downloads/alpine.qcow2  # qcow2, RAW, RAW in xz or ASIF, read where it is
echo "$PASSWORD" | "$OSMATES" vm create mac --image macos --password-stdin   # installs the newest macOS
"$OSMATES" vm start mac
echo "$PASSWORD" | "$OSMATES" vm create win --image windows --iso Win11_Arm64.iso --password-stdin
"$OSMATES" vm start win
"$OSMATES" vm sign-in win                                # types the password from the Keychain
"$OSMATES" vm set win --clipboard to-guest               # or off, to-mac, both; at once while it runs
"$OSMATES" vm set win --share code=$HOME/Projects/code    # Z:\code in the guest; --read-only, --unshare code
"$OSMATES" vm set win --shortcuts pc                      # ⌘ is the Windows key in the window; mac is the default
"$OSMATES" vm set dev --cpus 4 --memory 8G --network shared:lab   # while it is shut down, within this Mac's limits
"$OSMATES" vm set dev --forward 8080:80 --forward 15353:53/udp   # localhost:8080 on the Mac reaches port 80 of the guest's localhost
"$OSMATES" vm set win --disk 96G                         # only grows, while stopped; the guest fills it at its next start
"$OSMATES" vm clipboard read win                         # the guest's clipboard; --image, --files <folder>
echo hello | "$OSMATES" vm clipboard write win           # or --text, --image, --files <paths>
```

`vm create` records the creation before it downloads or copies anything. Control-C stops it, turns an installation off
and deletes what it made once the installation's process has quit, but keeps what it downloaded for next time; a
creation that fails, or that a restart of the Mac cut, waits in `vm list` for `vm create <name> --resume`, with
`--iso`, `--ipsw` or `--image <path>` again when osmatesd needs the file again, or for `vm delete`. Stopping an installing machine, with
`vm stop` or from its window, fails the creation the same way: only the installer's own end makes it a machine
([ADR-0072](docs/adr/0072-guest-side-faults.md)). The CLI opens the file `--iso` or `--ipsw` names and hands it to
`osmatesd` ([ADR-0047](docs/adr/0047-library-window-and-machine-creator.md)).

`vm create --image` also takes the path of an arm64 Linux disk image or its https URL, which needs `--checksum`: a
digest, or the URL of the vendor's checksum file, which OSMates offers when it finds one beside the image. qcow2, RAW,
RAW or tar in xz and ASIF are told by their content and unpack in a process of their own; an image that a new
machine's firmware cannot start, such as an x86_64 one, is refused with the reason. The machine's disk is at least the
image's size. `--user-data` adds your cloud-init user-data to any Linux machine: cloud-init applies it at the first
boot together with OSMates' account and agent, and where both set a value, yours wins; a clone does not run it again.
An image without cloud-init still boots; once it has run three minutes without the agent, or a `vm start --wait agent`
ended without it, `vm info` gives the command that installs the guest agent from the machine's seed ([ADR-0090](docs/adr/0090-linux-machines-from-any-arm64-disk-image.md)).

`vm create --image macos` downloads Apple's newest restore image for this Mac, or installs the one `--ipsw` names
([ADR-0017](docs/adr/0017-macos-machines.md)). For macOS 27 or later it needs `--password-stdin`: the machine then
boots once to create your account, which logs in by itself, and to install the guest agent, and `vm create` returns
it stopped, ready for `vm exec` and `vm copy`. Remote Login stays off unless `--remote-login` asks for it
([ADR-0080](docs/adr/0080-a-new-macos-machine-installs-its-guest-agent-in-its-creation.md)). An older IPSW runs Setup
Assistant at the first start; install `OSMates Agent.pkg` from `/Volumes/My Shared Files` in it once
([ADR-0019](docs/adr/0019-macos-guest-agent.md)). Its display is 2880x1800 at 200%, a window of 1440x900 points
that a Retina screen shows pixel for pixel; dragging the window asks macOS for a display made for the window's
screen, and `vm resize mac 1600x1000` keeps the display's density ([ADR-0048](docs/adr/0048-the-machine-window.md)).

`vm create --image windows` installs Windows 11 Pro from the ISO image of Windows 11 for Arm that you download from
Microsoft, with a local account of your name and that password, in about 20 minutes
([ADR-0024](docs/adr/0024-windows-machines.md)). Setup boots from a disc of the image's boot files without a key
press, and the ISO stays as it is ([ADR-0051](docs/adr/0051-firmware-trust-setup-and-tpm-state.md)). Its first start
logs the account in. Setup installs OSMates' guest agent, which is unsigned: with Smart App Control on, Windows blocks
it unless Microsoft's cloud predicts it safe, and [`docs/windows-guest-agent.md`](docs/windows-guest-agent.md) says what
to do, in a domain or with Intune too. The machine has Secure Boot with the keys and revocations of a PC sold in 2026,
which Windows keeps current itself, a TPM 2.0 whose state is checked at each start and never left half written
([ADR-0051](docs/adr/0051-firmware-trust-setup-and-tpm-state.md)), a NAT network
([ADR-0042](docs/adr/0042-virtio-net.md)) and a power button
([ADR-0027](docs/adr/0027-power-button.md)). `vm stop` has the guest agent shut Windows down, and presses the power
button when the agent cannot ([ADR-0049](docs/adr/0049-shut-down-through-the-guest-agent.md)). A Windows whose agent
took the shutdown, or that shows that it installs updates, is not turned off while it makes progress, for up to 2
hours: `vm info` says how far it is, and `vm stop --force` turns the machine off at once, at the risk of a Windows that
does not start again. Without its agent, Windows gets 30 seconds after the press unless it shows that it installs
updates. A Windows that restarts 5 times in a row, each within 3 minutes and before its agent answered or with a
stop code on its screen, is turned off, and `vm info` names the stop code. Windows machines made now fail over to Windows RE after two failed starts, as a PC does.
Windows RE waits there, or rolls back an update that a cut left half done; Windows then boots, after a restart or at
the next start ([ADR-0060](docs/adr/0060-stops-wait-for-windows-servicing.md)). With BitLocker on, Windows RE may ask
for the drive's recovery key; `manage-bde -protectors -get C:` shows it while Windows still starts, and a key saved to
a Microsoft account is at aka.ms/myrecoverykey. On a Mac with a
battery, Windows sees a battery and an AC adapter that follow the Mac's
([ADR-0050](docs/adr/0050-hypervisor-battery.md)). Windows sees the machine's identifier, which `vm info` shows, as
its SMBIOS UUID; a clone gets its own ([ADR-0039](docs/adr/0039-hypervisor-smbios.md)). Setup installs the guest
agent as a service, which answers over a USB serial port and runs commands as LocalSystem
([ADR-0028](docs/adr/0028-windows-guest-agent.md)): `vm exec win -- cmd.exe /c ver`,
`vm copy notes.txt win:C:\Users\Public\`. Its snapshots hold the disk, and with `--memory` the memory too, which
needs room for the machine's memory and 1 GiB more; a revert to one resumes Windows where it was, and Windows sees a
new VM Generation ID after every revert and in a clone ([ADR-0064](docs/adr/0064-hypervisor-memory-and-suspend.md)). Its
clock keeps local time, as on a PC, in the zone Windows is set to, UTC at first: the machine keeps it across a stop, a
revert and a clone, and the Mac's own zone does not reach it
([ADR-0065](docs/adr/0065-windows-clock-keeps-local-time.md)). Its display is a virtio GPU, and its network a virtio-net
device, with virtio-win's drivers, which the app carries ([ADR-0030](docs/adr/0030-virtio-gpu.md),
[ADR-0042](docs/adr/0042-virtio-net.md)). The display is 2880x1800 at 200%, a window of 1440x900 points; dragging the
window, or `vm resize win 1920x1200 --scale 1`, changes Windows' mode; Windows takes a new scale on the user's desktop
and draws at it from the next sign-in ([ADR-0044](docs/adr/0044-display-follows-the-window.md)). Its
clipboard meets the Mac's pasteboard: text, images and files go to the guest on Edit > Paste (⌘V) in its window, and
to the Mac when they change in the guest while its window is in front. `--clipboard` on `vm create`, `vm clone` and
`vm set` chooses the way: both by default for a Windows machine `vm create` makes, and a clone keeps its source's.
Machines that agents make or clone do not share the clipboard with the Mac ([ADR-0045](docs/adr/0045-clipboard.md)).
`vm set --share name=folder` gives the machine a folder of the Mac, at once while it runs: Windows shows it under a
drive labelled `osmates`, `Z:` unless that letter is taken, through virtio-win's `viofs` and WinFsp, which the first
logon installs. `--read-only` keeps the guest from changing it, and `vm info` lists the shares. Until virtio-win
releases its fix ([issue 1659](https://github.com/virtio-win/kvm-guest-drivers-windows/issues/1659)), a program's read
of a share in Windows can fail with "Error performing inpage operation", more often with several reads at once and
while the Mac is busy. The Mac's file is not affected, and reading again works. `vm copy` of a file and
`vm clipboard read --files` read again by themselves; `vm copy` of a folder can still fail, and copying it again works.
From the code alone a read could rarely return wrong data without an error, which no test has shown
([ADR-0062](docs/adr/0062-share-reads-that-viofs-fails.md)). A clone keeps its source's shares; `osmates run` and
`vm_run` get none, and no agent tool adds one. Files dragged from Finder onto the machine's window drop where they land
in Windows: a file in a share as its path there, others copied in first. The window passes the pointer to Windows, and
files dragged in Windows off the window go on as a drag on the Mac: a file in a share as the Mac's own, others copied
once dropped ([ADR-0043](docs/adr/0043-shared-folders.md)). The library's Linux and macOS machines, which run on
Virtualization.framework, take shares too: the guest agent mounts them at `/mnt/osmates` and `/Volumes/osmates`, and a
Linux machine made since has its account own the Mac user's files there. The Mac's changes to a writable share reach
the guest's file watchers, inotify and FileSystemWatcher among them, unless the share was given with `--no-events`, and
`vm remount-shares` mounts the shares again for content a guest still shows stale
([ADR-0082](docs/adr/0082-workspaces-and-shares-on-virtualization.md)).

A workspace is a folder of the Mac copied into a machine, whose changes come back as a patch. `workspace push` copies a
git work tree's tracked files and the untracked ones no rule ignores, its submodules and a `.git` of its objects, refs,
index and hooks with a configuration OSMates writes, without the Mac's credentials or settings; any other folder goes
in whole. A folder that a machine can write through a share is refused. `workspace diff` writes a patch that `git
apply` takes on the folder as it was pushed, and a report that lists the changed files that can run something on the
Mac once applied, such as git hooks, `.mcp.json`, `CLAUDE.md`, CI workflows and build scripts, with links, executables
and names that are one file on the Mac. OSMates applies nothing. The stop of an ephemeral machine with a workspace
takes its diff first; one whose diff cannot be taken stays until `workspace diff` or `vm delete`.
`osmates run --workspace` does the same around one command, and agents have `vm_workspace_push` and
`vm_workspace_diff` ([ADR-0082](docs/adr/0082-workspaces-and-shares-on-virtualization.md)).

When the volume that holds a Windows machine's disk fills, the machine pauses: `vm list` and `vm info` show it
`paused` and why, new requests to the guest are refused until there is room again, and it goes on by itself with
the programs it was running ([ADR-0046](docs/adr/0046-hypervisor-disk-io.md)). `vm resume` cannot lift that pause, only
the one of `vm pause` or the window ([ADR-0048](docs/adr/0048-the-machine-window.md)). `vm stop` turns a Windows
machine paused for a full volume off at once, and resumes one paused with `vm pause` before it shuts it down
([ADR-0049](docs/adr/0049-shut-down-through-the-guest-agent.md)). A machine whose TPM cannot save its state pauses the
same way until it can, and one whose TPM state was changed outside OSMates does not start: `vm info` names the file and
the two ways out ([ADR-0051](docs/adr/0051-firmware-trust-setup-and-tpm-state.md)). A snapshot, a clone or
`osmates run` of a running machine holds it while APFS gives the copy of its disk data of its own, which takes longer
the more pieces the image is in and the busier the Mac: a few seconds, up to about 20 for a Windows disk used for
months. The engine's guest does not see the hold, since its clock stands still; the window says Taking Snapshot. A copy
of a stopped machine takes that time when it, or its source, next starts, before the guest runs. Deletes return at
once, and APFS frees the blocks in the background. `vm info` says when a disk is in many pieces; `vm compact` and
Compact Disk… in the library rewrite a stopped machine's disk in fewer, and need room for its data while they work.
With less than 20 GiB left after the copy, the disk may stay in many pieces, and both say so before they start
([ADR-0053](docs/adr/0053-disk-image-copies-take-the-clone-work.md)). What is left of a stall, Windows rides out by
resetting its disk controller, with stornvme event 129 for each reset
([ADR-0052](docs/adr/0052-nvme-resets-without-waiting-for-the-host.md)). Space Windows frees leaves the disk image:
NTFS trims as it deletes and Optimize Drives retrims each week, and `vm info` and the library show what the disk takes
on the Mac. The Mac's volume gets it back once no snapshot or clone holds those blocks; a disk on an ExFAT or FAT
volume cannot give space back ([ADR-0075](docs/adr/0075-disks-give-freed-blocks-back.md)). A stopped machine's disk
grows with `vm set --disk`, `vm_grow_disk` or the Storage pane of its settings, and never shrinks. At its next start the
guest grows its system volume to fill it: Linux with `growpart` and its file system's tool, Windows by making its
recovery partition again at the disk's end and extending C:, macOS with `diskutil` once `osmatesd` has moved its
recovery container to the end. Until it has, `vm info` shows the growth and why it waits; `vm events` says when the
volume grew. A snapshot keeps the size it was taken with
([ADR-0088](docs/adr/0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md)).

A machine's network starts within limits: making a network and starting an interface each get 8 seconds, and
Virtualization.framework's start 15. When macOS's network sharing service does not answer, as on macOS 27.0 unless the
firewall's stealth mode is on, the machine stops instead of waiting, or, on Virtualization.framework's NAT, starts and
warns that the guest has no address; `vm info`, the events, the library and the window say which step failed, what the
firewall reports and how the Mac reaches the internet. Turning the firewall on in System Settings > Network > Firewall,
then Enable stealth mode in its Options, and restarting the Mac avoids it. `vm start <machine> --no-network`,
`vm_start` with `network: false`, or Start Without Network in the library or on the window's alert starts the machine
once without its network device. Once the guest agent answers, OSMates checks that the guest has an address, reaches
the Mac's name servers on its way to the internet, resolves names through its own and keeps the clock OSMates set:
`vm start --wait agent` and `vm info` print Network and Clock lines, `osmates run` and `vm_run` add a line starting
"Warning:" and run the command anyway, and the window says No Internet Connection
([ADR-0078](docs/adr/0078-network-start-and-readiness.md)). Known issues: with a full-tunnel VPN on the Mac, machines
on NAT may get an address while nothing past the Mac answers, since by public reports macOS's NAT does not translate
into the VPN's tunnel without root, and the window and `vm info` say so (roadmap NW-04, NW-08); a network sharing
service that stopped answering needs the Mac restarted.

Linux and macOS machines from the library pause before their volume fills, with about 4 GiB still free, and show
`paused` with the reason in the same places. They go on by themselves once the volume has had about 6 GiB free for a
few seconds. Finder counts purgeable space too, so it can show more. `vm stop` and the window's Shut Down let such a
machine's guest shut down cleanly on the room it kept. `vm start`, `vm clone`, `snapshot create` and `osmates run`
refuse while the library's volume has less than 6 GiB free, and say how much to free. A Linux guest whose kernel
panics and does not come back leaves its machine `failed`, with the panic in `vm info`
([ADR-0073](docs/adr/0073-machines-keep-room-consoles-and-kernel-faults.md)).

`osmates ssh <machine>` reaches a running library machine with ssh and a key of the machine's own, which OSMates makes
and adds for the account ssh logs in as; the guest's host key is pinned at the first connection, read through the
guest agent, and a different one is refused until `osmates ssh <machine> --renew-host-key`. `~/.ssh/known_hosts` is
not touched. `osmates ssh-config install` puts a marked `Include` at the top of `~/.ssh/config`, after a backup in
`~/.ssh/config.osmates-backup`, or gives the line to add yourself when the file is read-only, as a configuration
manager's can be; then `ssh <name>` and `ssh <name>.osmates` work, but for a name your ssh configuration,
localhost or this Mac already uses, which is `<name>.osmates` only. Agent and X11 forwarding are off, and another
account needs its name each time: `ssh other@dev`, or `osmates ssh dev --user other`. Linux machines from the library
always take it; macOS needs Remote Login (`vm create --remote-login` from macOS 27, System Settings > General >
Sharing before) and, before macOS 27, the guest agent installed from `/Volumes/My Shared Files`; Windows needs OpenSSH
Server, which OSMates does not install: `osmates vm exec win -- powershell -NoProfile -Command "Add-WindowsCapability
-Online -Name OpenSSH.Server~~~~0.0.1.0; Set-Service sshd -StartupType Automatic; Start-Service sshd;
Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any"`, whose last command lets the server's firewall rule
cover OSMates' network, which Windows counts as public. There the key opens administrators' accounts only. ssh
connects from the app that runs it, which macOS may ask about Local Network once ([ADR-0056](docs/adr/0056-ssh.md)).
When it cannot connect directly, as without an address, behind the guest's firewall, a VPN or a denied Local Network,
ssh goes through the guest agent instead and says so.

`vm set --forward 8080:80` makes `localhost:8080` on the Mac, on 127.0.0.1 and ::1, reach port 80 of the guest's own
localhost, while the machine runs and at its next starts. Each connection goes through the guest agent, so a server
that listens only on the guest's loopback is reached, and no guest firewall rule or address is needed. `--forward
15353:53/udp` forwards UDP, `--forward 9000:[::1]:9000` names a guest address, and `--unforward 8080` removes one;
`vm info` lists them. Only the Mac reaches these ports, never the LAN, and ports below 1024 are refused: macOS lets
only root bind them on loopback. A Mac program that binds the same port later loses its localhost clients to the
forward until it goes. Clones and `osmates run` get none, and agents add one only with the person's answer each time
([ADR-0084](docs/adr/0084-port-forwards-through-the-guest-agent.md)).

`vm create` makes a Linux machine from a vendor cloud image (Debian 13, Ubuntu 26.04 or Fedora 44), configured by
cloud-init: an account named after you, with sudo and the SSH keys you pass. The first machine from an image
downloads it. Machines live in `~/Library/Application Support/OSMates/Machines`, and images in
`~/Library/Caches/OSMates/Images`. The guest agent, which `vm exec` and `vm copy` use, needs no network or SSH
key: it answers the host over vsock ([ADR-0016](docs/adr/0016-guest-agent.md)), or a serial port in Windows.
`vm start --wait agent` returns
once it answers, with the guest's addresses, and `vm info` shows them later. An agent of any other build of OSMates,
in any of the three systems, is replaced with the app's before it serves; `vm events` shows the update
([ADR-0040](docs/adr/0040-guest-agent-updates-itself.md)).

`vm exec` exits with the program's status, 128 plus the signal that ended it, 124 when it ran out of time, and 125
when `vm exec` itself failed, with the reason on standard error, as `timeout` does; `osmates run` does the same.
Control-C interrupts the program, or cancels a start still under way and exits 130. A program keeps running through
a guest agent that is slow or silent for a while: `vm exec` and jobs say so and wait, for up to 10 minutes without an
answer or a disk write, then leave the program running and name its PID
([ADR-0071](docs/adr/0071-guest-programs-outlive-a-silent-agent.md)). `vm start --no-window` starts a machine with
its window closed; screenshots and input still work, and its Dock icon opens the window.

Agents use the same operations over MCP. Register `osmates mcp` with an agent:

```sh
"$OSMATES" mcp clients                              # the agents osmates knows, and where each is registered
"$OSMATES" mcp install claude-code                  # shows the change first; --profile read-only narrows the tools
"$OSMATES" mcp uninstall claude-code
```

It knows Claude Code, Claude Desktop, Codex, Gemini CLI, Antigravity, Grok Build, Cursor, VS Code, Devin, Cline,
Zed, OpenCode and Xcode. Claude Code can also take the plugin in `plugins/osmates`, which adds a skill:
`claude plugin marketplace add osmates/osmates`, then `claude plugin install osmates@osmates`.

An agent can do nothing with a machine until you allow it. The first time it needs something, OSMates asks you on
the Mac, in a sheet that names the agent's program by its signature; copies between the Mac and a machine, installation
files and deleting a machine it did not make ask each time, unless you allowed copies in that folder. One agent session
drives a machine at a time. A session's first change takes a snapshot of the machine's disks, and Undo Agent Session
goes back to it ([ADR-0077](docs/adr/0077-agent-permissions-approvals-and-leases.md)).

While an agent drives a machine, its window shows the agent's pointer with the agent's name, and the pointer reaches the
target of each click before the click lands; the agent's screenshots never show it. Click or scroll on its display, even
with another app in front, type while it has the keyboard, or choose Take Control, and the agent stops at once: what it
was typing stops, the keys it held go up, and that first click reaches nothing in the guest. Resume Agent gives the
machine back. The library shows which agent uses each machine, with the same commands
([ADR-0085](docs/adr/0085-the-agents-pointer-and-taking-control.md)):

```sh
"$OSMATES" agents list                              # agents' programs, what each may do, questions waiting
"$OSMATES" agents allow ~/.local/bin/claude --vm dev --scope observe,input --for 24h
"$OSMATES" agents revoke claude-code --vm dev
"$OSMATES" vm control dev --pause                   # or --resume, --end; without one, who drives dev
"$OSMATES" vm undo-session dev                      # asks first; --yes does not
```

The 39 tools cover machines, snapshots, programs, files, workspaces and the clipboard in the guest, the screen,
forwards of the Mac's ports, the lease and jobs ([ADR-0036](docs/adr/0036-mcp-surface.md)). In a Windows or macOS guest,
`screen_elements` lists the controls of its windows with refs and boxes, and `element_action` acts on a ref
([ADR-0058](docs/adr/0058-windows-accessibility-tree.md), [ADR-0081](docs/adr/0081-macos-accessibility-tree.md)). In
macOS a person allows OSMates Agent once in the guest's Accessibility settings, at macOS's request; clones of the
machine keep it, and an agent leaves that request to the person. A long operation answers within 30 seconds or returns a
job ([ADR-0031](docs/adr/0031-jobs.md)). A call types for at most 30 seconds, 27 when it also moves the pointer, which a
guest slow to take keys can stretch to 39.5 seconds on the engine
([ADR-0066](docs/adr/0066-keys-at-a-measured-pace.md)). `input_actions` takes the computer-use actions of Anthropic,
OpenAI and Gemini as they are, and results say whether their effect was verified
([ADR-0035](docs/adr/0035-frames-events-and-input.md)). Keys and buttons a session holds go up when its `osmates mcp`
ends, also when it is killed
([ADR-0074](docs/adr/0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md)).

A spec is a `VirtualMachineSpec` in JSON; `display` (`{"width": 1024, "height": 768, "scale": 1}`) gives the machine a screen,
a keyboard and a pointer. Coordinates are guest pixels from the top-left corner, as in screenshots.

## Layout

| Path | Contents |
|---|---|
| `OSMates/` | the app: the library, the creator, Settings, and each machine's Snapshots and Settings windows |
| `OSMatesUITests/` | the app's UI tests |
| `OSMatesWorker/` | the worker app; one instance runs one VM |
| `OSMatesDaemon/` | `osmatesd`, the per-user LaunchAgent |
| `OSMatesCLI/` | `osmates`, the command-line tool |
| `OSMatesSBOMTool/` | `osmates-sbom`, the build tool that writes the app's SPDX document and a release's |
| `Packages/OSMatesKit/` | shared modules (domain, use cases, adapters) and their tests |
| `osmates-agent/` | the guest agent, in Rust |
| `plugins/osmates/` | the Claude Code plugin: the MCP server and a skill |
| `ThirdParty/` | one folder per component from another project: its license and notices, and `component.json` with its facts |
| `Configs/` | build settings shared by every target, and a release's export options |
| `scripts/` | building the test guest, the guest agent and a release |
| `docs/` | roadmap, architecture, decisions, spike reports, the Windows guest agent's guide; `releases/` for a release's notes, once one has them |
| `.github/workflows/` | CI: lint, unit tests, unsigned build, test build for Xcode; nightly client contract tests; the release on a `v*` tag |

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

OSMates is released under the [MIT License](LICENSE), in source and in its official builds.

Help > Acknowledgments in the app lists every component OSMates links, carries or downloads, with its license, where
OSMates uses it and its notices, from the SPDX 2.3 document the build writes into the app. Each release puts its SBOM,
`OSMates-<version>.spdx.json`, beside its disk image on `downloads.osmates.com`, and its notes link it
([ADR-0087](docs/adr/0087-open-source-notices-and-sbom.md)). The components' licenses and facts are in
[`ThirdParty`](ThirdParty).

The app carries, unchanged, virtio-win's drivers for Windows guests (BSD 3-Clause) and the installer of WinFsp - Windows
File System Proxy, Copyright (C) Bill Zissimopoulos, <https://github.com/winfsp/winfsp> (GPLv3 with its exception for
free and open source software). Each release that carries it puts WinFsp's source, `winfsp-2.1-source.tar.gz`, an
archive of the tag `v2.1`, beside the disk image. The app updates itself with Sparkle,
<https://github.com/sparkle-project/Sparkle> (MIT, with the licenses its `LICENSE` lists for the code it carries, such
as bsdiff's BSD license). The worker links libtpms and OpenSSL's libcrypto, the guest agents Rust's standard library
and their crates, and a Windows machine's Secure Boot keys and dbx are Microsoft's, from `microsoft/secureboot_objects`.
