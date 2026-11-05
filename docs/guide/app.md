# The app

The library lists your machines and creates new ones. Each running machine also gets a window of its own, with its menus and toolbar.

## Get started

The first time OSMates opens, a welcome sits on the library. It says what runs your machines, offers a first machine, shows how agents connect and what OSMates sends, with the switches for update checks, crash reports and usage statistics. A beta also connects this Mac to your tester account for its updates ([Beta updates](install.md#beta-updates)).

- Create Debian Machine makes a Debian 13 machine with 4 CPUs, 4 GB of memory and a 32 GB disk, with an account named after you and the public keys in your `~/.ssh`. It's the default button while you have no machine. The sheet closes at once, the machine's row shows the download, and OSMates starts the machine once it's ready, while OSMates is open. If the Mac lacks room for it, the welcome says how much to free.
- Choose Another System… opens New Machine… at its first step.
- Not Now, or Done once you have machines, closes the welcome. New Machine… and Help > Collect Diagnostics… close it too.

Help > Welcome to OSMates opens it again. Create Debian Machine is off, with the reason, while the background service doesn't run or when the Mac can't run virtual machines, as inside a virtual machine.

## Find your way around the library

Each machine shows its system, its state and the newest picture of its screen. A stopped machine keeps its last picture.

- Search the sidebar by name, system or state.
- Start (⌘R), Shut Down (⇧⌘R) and Show Window act on the selected machine. They're in the Machine menu, the toolbar and the machine's context menu. For a headless machine the toolbar has Open in Terminal instead of Show Window.
- Delete… (⌘⌫) is in the Machine menu and the context menu.
- Export Disk…, in the Machine menu and the context menu of a shut-down machine, writes its disk into a RAW or qcow2 file you choose; a machine whose import brought other disks lets you pick one. Its progress and Cancel show in the machine's detail, and the machine can start meanwhile. [Linux machines](linux.md#export-a-disk) says how to bring it back.
- Return, or a double-click, starts a stopped machine. On a running one it brings the window forward, or opens a terminal if the machine is headless.

The sidebar marks a machine Headless when it has no display, Temporary when it's deleted as it stops, and Not in Library when it was started from a spec file. Every library machine has an SSH section with its address and the command that reaches it:

- Copy copies the command.
- Open in Terminal runs `osmates ssh <name>` in your default terminal.
- Open in VS Code, when VS Code is installed, opens the account's home over Remote-SSH. It first offers to add OSMates' Include to your ssh configuration, when it's missing.
- Set Up…, while ssh by Name is off, adds that Include ([Reach machines by name](network.md#reach-machines-by-name)).

While a Windows machine runs, its detail shows how busy the guest keeps its CPUs. It also shows the CPU and power the machine takes on your Mac.

A machine that's shutting down keeps Show Window and gets Force Stop…, which warns you while Windows installs updates.

When something fails, the alert says what happened and what to do. Its buttons, such as Start Without Network, Wait to Start or Open Download Page, do it; OK just closes it. Start From Disk… and Delete… ask again first. A failed machine's detail keeps the same words and buttons.

Help > OSMates Help opens these docs, and Help > Acknowledgments, which the Window menu lists too, lists every component OSMates links, carries or downloads, with its license and notices.

Help > Known Issues opens the [known issues](known-issues.md). Before 1.0, and on the beta channel, About OSMates says beta after the version, and the sidebar ends with the version and a Known Issues link.

Help > Collect Diagnostics… saves a zip of OSMates' logs, reports and versions to attach to an issue. [Report a problem](diagnostics.md) has what it holds and what it never does.

## Use the menu bar

Turn on Show OSMates in the menu bar in Settings > General. Its menu lists the machines that run and the ones on their way, by name, each with a symbol for its state: a filled circle while it runs, a pause symbol while it's paused, a clock while it starts or waits to start, and a power symbol while it shuts down. A machine that records from your Mac's microphone, or a macOS machine whose run can, shows a microphone instead. Control Center says OSMates for every machine; the menu says which one.

Each machine's submenu starts with its state, as the library words it, and why your Mac holds it, if it does. Then come the actions that apply right now:

- Show Window, or Open in Terminal for a headless machine.
- Take Control while an agent drives the machine, or Resume Agent once you took it.
- Pause, or Resume after you paused it or your Mac slept.
- Suspend, once the machine can be suspended.
- Cancel Start while a macOS machine waits for another to stop.
- Shut Down, unless your Mac holds the machine at a write it couldn't make: a full disk, or its TPM's state it couldn't save. Its window then has Force Stop….

Start lists the library's machines that can start, and resumes a suspended one. It doesn't bring OSMates forward. An agent's question or Finish Updating OSMates… comes first in the menu and opens the library to answer it. Show Library opens the library. When an action fails, the library opens with the alert.

While the menu bar shows OSMates, closing the library keeps OSMates open with its Dock icon. Quitting OSMates stops no machine. To remove it, turn the setting off, or hold ⌘ and drag the symbol out of the menu bar. Control-F8 moves the keyboard to the menu bar's right side.

## Create a machine

New Machine… (⌘N) asks which system you want:

- Debian, Ubuntu or Fedora;
- Linux from a disk image: a file you choose or drop, or an https URL with its checksum;
- macOS from Apple, or from an IPSW file;
- Windows 11 for Arm, from Microsoft's ISO image;
- From Another App…, which imports a Windows 11 for Arm, Linux for Arm or macOS machine from another Mac app. File > Import Machine… opens the same form, whose sections follow the system it reads. [Windows machines](windows.md#move-windows-from-another-app), [Linux machines](linux.md#move-linux-from-another-app) and [macOS machines](macos.md#move-macos-from-another-app) have the steps. A Linux disk handed alone also offers Use as Disk Image…, which sets it up anew with cloud-init.

The form takes the name, CPUs, memory, disk, display and account. A macOS or Windows machine also takes its language, region, keyboard and time zone, and Windows its edition ([macOS machines](macos.md#language-region-time-zone-and-keyboard), [Windows machines](windows.md#choose-the-edition-language-region-keyboards-and-time-zone)). It says what's wrong as you type. It also shows how much room the machine needs on the library's volume.

You can also drag an ISO or IPSW file onto the library window or OSMates' Dock icon, or open it with OSMates from Finder's Open With. The creator opens at that system's form with the file. An ISO without Windows, such as a Linux ISO, stays at the first step, which says why. A creation that waits for its file takes one dropped on it the same way. Nothing is made until you click Create.

A machine folder or disk file from another app, dropped on the library window or the creator's first step, opens the import's form. Finder's Open With and the Dock don't take one.

Where no other app opens IPSW files, double-clicking one opens OSMates. IPSW files for iPhone and iPad are refused once they're copied.

Every Linux choice has a User Data row, for your own cloud-init user-data. For a URL, the form offers the vendor's checksum file when it finds one beside the image, with Use. [Linux machines](linux.md#make-one-from-any-disk-image) has the details.

The installation file or disk image can stay in Downloads. The app hands it to the background service, which reads it without asking for access to the folder.

OSMates reads a Windows ISO before it copies anything. One it can't install from, such as an ISO for x64 PCs, is refused right away, with the reason under the Installation File row. A file that passes and still can't install its system is refused once it's copied, and so is an IPSW that doesn't fit. The creation then waits for another file, with Open Download Page beside Choose the File and Resume….

The new machine's row shows its progress. Quitting the app doesn't stop a creation, and a download carries on by itself after the service restarts. An installation's window closes when the installation ends. Start then opens the new machine in a window of its own.

## Use a machine's window

The window has the machine's menus and a toolbar: Start, Pause or Resume, Shut Down, Take Snapshot, Keys, Clipboard for Windows, and Sound for Windows and macOS. Sound, and Machine > Sound, mute the machine and turn its microphone on or off ([Windows machines](windows.md#hear-and-record-sound), [macOS machines](macos.md#hear-and-record-sound)); on macOS from its next start. View > Customize Toolbar… adds Force Stop and Keyboard.

Click into the display and every key goes to the guest, ⌘Q and ⌘W too. ⌘V still pastes from your Mac into a Windows guest that takes your Mac's clipboard, and on OSMates' own engine ⌃⌘P still [captures the pointer](#capture-the-pointer-for-games). Control-Option, or Machine > Release Keyboard, gives the keyboard back to your Mac.

In a Windows or Linux machine with Mac Style shortcuts, Control-click is a right click, as on your Mac. Control with a key, a scroll or another button is Ctrl.

On OSMates' own engine, a trackpad scrolls Windows and Linux smoothly, with the Mac's inertia, and pinch zooms as Ctrl and the wheel. A mouse wheel turns a notch at a time.

A window that the command line or an agent opened takes no keys until you click in it. The click that brings it forward does only that. The next click into the display captures the keyboard.

Drag the window to change the guest's resolution, on every machine whose guest takes it. Full screen hides the menu bar and the Dock while the keyboard is captured.

### Capture the pointer for games

Games read the mouse's motion, not where the pointer is. On a Windows or Linux machine of OSMates' own engine, choose Machine > Capture Pointer, or press ⌃⌘P. Your Mac's pointer hides and the guest gets a mouse that moves as yours does. Keep the mouse still and press Control-Option to get the pointer and the keyboard back, or press ⌃⌘P again to keep the keyboard. Switching to another app gives the pointer back too.

## Insert a disc

Each machine has a DVD drive. Choose Machine > Insert Disc… in the machine's window, pick an ISO or CDR file, and the disc goes in while the machine runs. Change Disc… swaps it, and Eject takes it out. In the library, the Disc row of a machine's details has Insert…, Change… and Eject, and takes an ISO dropped on it. A machine that's shut down gets the disc at its next start.

If the guest is using the disc, Eject asks the guest to let it go and waits 10 seconds. A guest that keeps it gets Eject Anyway, which takes the disc out whatever the guest says.

OSMates refuses a symbolic link or a Finder alias: choose the file it points to. On a Linux or macOS machine the disc has to be on your Mac's own disk. [Windows machines](windows.md#use-a-disc), [Linux machines](linux.md#use-a-disc) and [macOS machines](macos.md#use-a-disc) say what each guest shows.

## Choose what Command does in the guest

A Windows or Linux machine takes Mac Style shortcuts unless Machine > Keyboard Shortcuts says PC Style:

- ⌘C is Ctrl+C, and ⌘Tab is Alt+Tab;
- ⌘Space is the Windows or Super key;
- on Windows, ⌘Q is Alt+F4.

In PC Style, ⌘ is the Windows or Super key. A macOS machine gets your keys as they are.

In full screen with the keyboard captured, ⌘Tab goes to the guest. In a window, ⌘Space, Mission Control and ⌘Tab go to the guest once you allow it. Choose Machine > Keyboard Shortcuts > Allow System Shortcuts…, and allow OSMates in System Settings > Privacy & Security > Device Control and Data Access as the alert there explains.

Keys sends what your Mac keeps for itself, and keys a Mac keyboard lacks, such as Print Screen and Insert. ISO keys land where they're printed. JIS keys work in Windows and macOS machines.

## Shut down, pause or suspend a machine

- Shut Down asks the guest, which may decline. Once the guest has shut down, the window stays with Start.
- Unlike `osmates vm stop`, Shut Down never has the guest agent close Windows or macOS apps.
- On Windows, Shut Down wakes the display before it presses the power button. It says Installing Updates while Windows does. It says Did Not Shut Down when the guest still runs 2 minutes later.
- Force Stop asks first, and warns while Windows works on its shutdown.
- Pause holds the machine, with its clock standing still, until you resume it.
- Machine > Suspend, or Suspend in the Dock menu, saves the machine's memory to its bundle and turns it off.
- Machine > Restart, or Restart in the library, shuts the machine down and starts it again, with its window and network access.
- The [menu bar](#use-the-menu-bar) has Pause, Resume, Suspend and Shut Down for each running machine too.

Start, or Resume in the library, brings a suspended machine back where it was, even after your Mac restarts.

## When the Mac sleeps

Running machines pause when your Mac goes to sleep and continue when it wakes, with their clock set again and their network as it was. While the Mac sleeps, programs in the guest and requests already sent to it wait; a new request is refused until the Mac wakes. Resume or Shut Down in the machine's window, or Resume in the [menu bar](#use-the-menu-bar), ends the pause at once.

To keep your Mac from going to sleep on its own while a machine runs, as for a server or a CI runner, turn on Prevent automatic sleeping while this machine runs in the machine's Power pane, or run `osmates vm set dev --keep-awake`. Closing the lid, choosing Sleep from the Apple menu or a low battery still puts the Mac to sleep, and the display still turns off. Clones of the machine and `osmates run` keep the setting. Machines that agents make or clone don't.

## Start a machine when you log in

To have a machine start each time you log in to your Mac, as for a server or a CI runner, turn on Start this machine when you log in in its Power pane, or run `osmates vm set runner --start-at-login`. The library's details show Start at Login, On or Off, which opens the Power pane.

- It starts without a window, with its Dock icon. A machine that was suspended when you logged out continues where it was; one that was shut down starts up.
- After your Mac restarts, it starts once someone logs in. With FileVault on, macOS can't log in by itself, so after a power loss the Mac waits at its login screen until someone does. A Mac without FileVault that logs in automatically (System Settings > Users & Groups) and starts up after a power failure (`sudo pmset -a autorestart 1`) brings its machines back by itself.
- It happens once per login: an update, or registering the background service again later in the same login, doesn't start a machine you shut down.
- Machines start one at a time, by name. A second one that would leave your Mac less than 4 GiB of memory doesn't start, nor a third macOS machine, nor one that fails to start twice; OSMates [notifies you](#notifications), with Start where it helps.
- Clones don't keep the setting. Temporary machines, and machines a program made that stop when it exits, can't have it. Agents can't change it.

If the background service runs but its login item isn't registered, the Power pane says so and offers Register, and says why if Register fails.

## Quit a machine

Quitting a machine turns it off, so OSMates asks first: Suspend, Shut Down or Cancel. Quit with ⌘Q in the machine's window once you've released the keyboard, or from its Dock icon. Shut Down can close the guest's apps without saving. Closing the window doesn't quit, and the machine keeps running.

To skip the question, select Do not ask again, or pick Suspend or Shut Down for When you quit a machine in Settings > General. OSMates still asks before a shutdown that would cut the machine's power and lose what it hasn't saved. Under Ask or Suspend, a machine that can't be suspended right now asks whether to shut down instead, and says why.

Logging out or restarting your Mac never asks. It suspends each machine that can be suspended and shuts down the rest, or shuts them all down when the setting says Shut Down. A save that takes longer than 45 seconds, or Windows installing updates, can cancel the logout once. Log out again when the machine is off.

[Suspend a machine](snapshots.md#suspend-a-machine) says which machines can't be suspended.

## Change a machine's settings

Each machine has a Snapshots window and a Machine Settings… window, in the Machine menu of the app and of the machine's window. [Snapshots, clones and suspend](snapshots.md) covers the first.

Machine Settings… has these panes:

- Hardware: processors, memory, a Windows machine's processor name, and whether a Linux machine runs x86_64 programs with Rosetta ([Linux machines](linux.md#run-x86_64-programs-with-rosetta)), while the machine is shut down;
- Storage: the disk's size, while the machine is shut down;
- Display: its size, and Retina on Windows, unless the machine is suspended;
- Sound: a Windows or macOS machine's mute and microphone, and where it plays, any time, on macOS from its next start;
- Power: whether the machine keeps the Mac awake while it runs ([When the Mac sleeps](#when-the-mac-sleeps)), and whether it starts when you log in ([Start a machine when you log in](#start-a-machine-when-you-log-in)), any time;
- Network: NAT, a shared or a host-only network, while the machine is shut down, its MAC address, addresses and forwarded ports, and its network access, any time ([Limit what a machine reaches](network.md#limit-what-a-machine-reaches));
- Sharing: shared folders, and a Windows machine's clipboard, any time;
- Snapshots: automatic snapshots before a revert, hourly or daily ones, with memory or without, and how many of each to keep;
- Agents: the agents that may use the machine, with Edit… and Revoke, what the agent that made it may do, Allow an Agent…, whether programs in the machine may snapshot, revert and restart it ([From inside the machine](snapshots.md#from-inside-the-machine)), and whether agents' sessions on it are recorded, with a video of the display or without, any time; Show Recordings opens them ([AI agents](agents.md#record-what-agents-do)).

The app's own Settings has three tabs:

- General: the background service, the [menu bar](#use-the-menu-bar), what quitting a machine does, [Time Machine backups](#back-up-machines-with-time-machine), ssh by name and the `osmates` command in Terminal ([Add the command line](install.md#add-the-command-line));
- Updates: automatic checks and downloads, beta versions and Check Now, and on a beta its connection to osmates.com ([Update OSMates](install.md#update-osmates));
- Privacy: the crash reports and usage statistics you turn on ([Send crash reports and usage statistics](diagnostics.md#send-crash-reports-and-usage-statistics)).

## Agents

Window > Agents has four sections ([AI agents](agents.md)):

- Apps: connect OSMates to Claude Code, Codex, Cursor and the other clients it knows, and see which tools each has.
- Permissions: what each agent's program may do on each machine, the questions waiting for you, and Allow an Agent….
- Activity: the audit trail, newest first, as it grows, with filters, search and Verify Trail….
- Recordings: agents' recorded sessions, step by step, with their screens, programs' output and trees, and Export….

The library's Machine menu has Show Agent Activity, Show Recordings and Agent Permissions… for the selected machine, and a machine's window has the first two in its own Machine menu.

## Notifications

OSMates tells you about what happens while you're not looking:

- A machine you created is ready, when its creation took 2 minutes or more. Windows and macOS installations always do, a Linux machine when its download was slow, an import when its disk's conversion was. Start starts it.
- A creation you started stopped after 2 minutes or more, with Resume or Open Download Page when they help.
- A machine is not responding: its guest agent hasn't answered for about 2 minutes and its screen hasn't changed. Click to see its window. Machines an agent created don't notify; the agent reads their events.
- The volume that holds your machines has less than 14 GiB free, with a sound, and machines that paused for room.
- A machine set to start when you log in didn't start, and why, until it runs.
- A running machine takes more of your Mac's memory than its budget, an agent's machine too. Shut it down and start it again to give the memory back. The notification goes once it's back within its budget or stops.
- An agent asks for permission, a workspace's diff was taken as a machine stopped, or an update needs you.

Each one shows at most once every 30 minutes. A creation's notification doesn't show while you're using OSMates, nor a machine's that isn't responding while its window is in front: you can see them already. Room, memory, diffs and machines that didn't start at login always show.

When OSMates isn't open, the background service may open it hidden to post a notification, at most once every 10 minutes. Its icon shows in the Dock, without a window.

OSMates has no notification settings of its own. Turn them off, or change their style, sounds and previews, in System Settings > Notifications > OSMates. A Focus holds them back unless you allow OSMates in it.

## Grow a disk

Grow a stopped machine's disk in the Storage pane, or with `osmates vm set`:

```sh
osmates vm set win --disk 96G
```

A disk never shrinks. At its next start, the guest grows its system volume to fill the disk:

- Linux with `growpart` and its file system's tool;
- Windows by making its recovery partition again at the disk's end and extending C:;
- macOS with `diskutil`, once `osmatesd` has moved its recovery container to the end.

Until then, `osmates vm info` shows the growth and why it waits, and so does the Storage pane, with Try Again at Next Start when the guest couldn't grow it. `osmates vm events` says when the volume grew. A snapshot keeps the size it was taken with.

## Keep room on your Mac

When the volume that holds a Windows machine's disk fills, the machine pauses. `osmates vm list` and `vm info` show it `paused`, and why. Requests to the guest are refused until there's room again. Then it carries on by itself, with the programs it was running. `vm resume` can't lift that pause, and `vm stop` turns the machine off at once.

OSMates notifies you once the volume has less than about 14 GiB free while a machine runs, so you can make room before anything pauses ([Notifications](#notifications)). Linux and macOS machines pause earlier, with about 4 GiB still free. They show why in the same places and refuse requests to the guest too. They carry on once the volume has had about 6 GiB free for a few seconds. Finder counts purgeable space too, so it can show more. `vm stop` and Shut Down let such a guest shut down cleanly on the room it kept.

`vm start`, `vm clone`, `snapshot create` and `osmates run` refuse while the library's volume has less than 6 GiB free. They say how much to free, and on which volume. A copy or a download that fills the volume says so, and Resume goes on once there's room.

Space Windows frees goes back to your Mac. NTFS trims as it deletes, and Optimize Drives retrims each week. `vm info` and the library show what the disk takes. Your Mac gets the space back once no snapshot or clone holds those blocks. A disk on an ExFAT or FAT volume can't give space back.

## See what machines take

A machine's details show its disk's size, what the disk takes on your Mac, and Total on This Mac: its whole bundle, with its snapshots, saved memory and firmware. The Snapshots row gives their part of it. These figures add up as Finder and `du` count them, so blocks a snapshot or a clone shares with the disk count in both. Deleting a snapshot frees what the Snapshots window says, not its whole figure.

While a machine runs or is paused, its details also show Memory, as Activity Monitor counts it, against the machine's budget. A Windows machine runs in OSMates' own process, so its figure holds the guest's memory and what OSMates needs beside it, up to 768 MB more than the guest's memory. A Linux or macOS machine's guest memory sits in a process of Virtualization.framework, which Activity Monitor lists under the machine's name, and OSMates' own process for it gets 512 MB. `osmates vm info` shows the same line. A machine that stays over its budget for about a minute [notifies you](#notifications).

## Back up machines with Time Machine

Machines stay out of Time Machine until you turn Back up machines with Time Machine on in Settings > General > Backups. Their disks are large and change while machines run. Turning it on includes every machine, even one you left out with `tmutil addexclusion`; folders you exclude in Time Machine's settings stay excluded. Backups made before keep their copies. `osmates backups include` and `osmates backups exclude` do the same, and `osmates status` shows the setting.

Snapshots stay on this Mac, so they don't replace a backup. Time Machine's local snapshots of the volume can still hold blocks a running machine rewrote, as purgeable space, until macOS removes them.
