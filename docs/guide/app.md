# The app

The library is OSMates' one window for your machines and your agents. Each running machine also gets a window of its own, with its menus and toolbar, and each machine has a Settings window. A running machine's Dock icon shows its screen.

## Get started

The first time OSMates opens, the welcome sits on the library. It has four parts:

- First Machine: the Debian machine it offers, with its name, system, resources and download size. Create Debian Machine makes a Debian 13 machine with 4 CPUs, 4 GB of memory and a 32 GB disk, with an account named after you and the public keys in your `~/.ssh`. It's the default button while you have no machine. The sheet closes at once, the machine's row shows the download, and OSMates starts the machine once it's ready, while OSMates is open. If the Mac lacks room for it, the welcome says how much to free. Choose Another System… opens New Machine… at its first step.
- Agents: how agents use your machines. Connect an Agent… opens Settings > Agents ([AI agents](agents.md)).
- Updates: the switch for automatic update checks. A beta also connects this Mac to your tester account here ([Beta updates](install.md#beta-updates)).
- Privacy: the switches for crash reports and usage statistics, both off, and links to the privacy policy and the terms of service.

A fifth part, Background Service, shows only when OSMates' background service needs you, with what to do.

Not Now, or Done once you have machines, closes the welcome. New Machine… and Help > Collect Diagnostics… close it too. Help > Welcome to OSMates opens it again. Create Debian Machine is off, with the reason, while the background service doesn't run or when the Mac can't run virtual machines, as inside a virtual machine.

## Find your way around the library

The sidebar has a section for each kind of thing:

- Machines: your machines, and the ones being created, by name. Each row shows its system's symbol and its state, such as Running, Stopped or Downloading 34%.
- Temporary: machines that are deleted when they stop, such as an agent's throwaway clones. It shows only while there is one.
- Not in Library: machines started from a spec file. They aren't deleted when they stop; their window starts them again. It shows only while one runs.
- Agents: Permissions, with the number of questions waiting for you, Activity and Recordings ([Agents](#agents)).
- Remote Macs: the Macs you paired, once you pair one ([Remote](remote.md#use-a-paired-mac)).

Select a machine and the window shows its Overview or its Snapshots. Pick one with the switch in the toolbar, or View > Overview (⌘1) and View > Snapshots (⌘2). [Snapshots, clones and suspend](snapshots.md#use-the-snapshots-view) covers the second.

The toolbar has:

- New Machine (+);
- the machine's main action: Start, Resume, Shut Down, or Force Stop… while your Mac holds the machine at a write it couldn't make;
- Show Window, or Open in Terminal for a machine without a display;
- Take Control or Resume Agent while an agent holds the machine;
- Machine Settings;
- Inspector, which shows and hides the Info inspector (⌃⌘I);
- one search field, which follows what you selected: Search Machines filters the sidebar by name, system, state or the agent that uses a machine, and in Permissions, Activity and Recordings it filters what they list. Edit > Find (⌘F) goes to it.

The Machine menu has every action for the selected machine, and disables what doesn't apply right now: Start or Resume (⌘R), Pause, Suspend, Shut Down (⇧⌘R), Restart and Force Stop…; Show Window, Open in Terminal and Open in VS Code; Take Control or Resume Agent, End Agent Session and Undo Agent Session…; Take Snapshot…, Insert Disc… or Change Disc…, Eject and Compact Disk…; Machine Settings… (⌥⌘,), Show Agent Activity and Show Recordings; and Delete Machine… (⌘⌫). Hold Option on a stopped Windows machine and Start becomes Start with Basic Display (⌥⌘R). Control-click a machine for the actions that apply right now, or empty space in the sidebar for New Machine… and Open….

- Return, or a double-click, shows a running machine's window, opens a terminal on a running machine without a display, or starts a stopped one.
- ⌘⌫ deletes the selected machine, after asking, while the sidebar or the Overview has the focus. In the Snapshots view the Delete key deletes the selected snapshot instead, and ⌘⌫ does nothing there.
- Window > Library (⌘0) brings the library back after you close it.
- View > Show Sidebar (⌃⌘S) hides and shows the sidebar.

When something fails, the alert says what happened and what to do. Its buttons, such as Start Without Network, Wait to Start or Open Download Page, do it; OK just closes it. Start From Disk… and Delete Machine… ask again first. A failed machine's Overview keeps the same words and buttons.

While the background service doesn't answer, the library says "OSMates Isn't Running", with why, and Register, Try Again or Open Login Items Settings. Your machines' actions are off until it answers again.

Help > OSMates Help opens these docs, and Help > Known Issues opens the [known issues](known-issues.md). Help > Acknowledgments, which the Window menu lists too, lists every component OSMates links, carries or downloads, with its license and notices; its search matches each word you type, and ⌘F goes to it. Before 1.0, and on the beta channel, About OSMates says beta after the version.

Help > Collect Diagnostics… saves a zip of OSMates' logs, reports and versions. [Report a problem](diagnostics.md) has what it holds and what it never does.

The app no longer exports a disk. `osmates vm export` writes a shut-down machine's disk into a RAW or qcow2 file ([Linux machines](linux.md#export-a-disk)).

## Read a machine's Overview

The Overview says what the machine is doing now and how to reach it. Its sections show only when they have something to say:

- The machine's last screen, unless it has no display. A stopped machine keeps its last picture.
- Status: its state, and why it paused or failed, with the buttons that fix it. A suspended machine shows when it was saved and how much memory it saved, with Start From Disk…. A machine whose network access keeps its network off says Network Off Until Restart or Network Blocked. When OSMates couldn't read the machine's details, it says "Some details may be out of date", with Try Again.
- Agent, while an agent holds the machine or its session can be undone: who, since when and whether it's recorded, with Take Control or Resume Agent, End Agent Session, Undo Agent Session… and Show Agent Activity.
- Connect: the machine's addresses and host name, the SSH command with Copy, Open in Terminal, and Open in VS Code when VS Code is installed, which works once ssh by Name is on. While ssh by Name is off, a row "Reach it by name with ssh" has Turn On…, which opens Settings > Command Line ([Reach machines by name](network.md#reach-machines-by-name)). It also says whether the guest agent answers, and for a macOS machine whether OSMates Agent may read its controls.
- Usage, while it runs or is paused: how busy the guest keeps its CPUs, the CPU it takes on your Mac, and its memory against its budget ([See what machines take](#see-what-machines-take)).
- Storage: the disk's size and what it takes on your Mac, Total on This Mac and its snapshots' part. When the disk is in many pieces, it says so, with Compact Disk… for a shut-down machine, and the compaction's progress with Cancel.
- Discs: drive 1's disc, with Insert Disc… or Change Disc… and Eject. Drop an ISO or CDR file on it to put it in ([Insert a disc](#insert-a-disc)).

The Info inspector beside it has what rarely changes: the system and its build, CPUs, memory, disk and display, other disks, the language, region, keyboards and time zone (the guest's own while it runs), the Windows edition, the account, when it was created, what it was cloned or imported from and what stayed behind, and Machine Settings…. A temporary machine says it's deleted when it stops; one the library kept after its run says why, and starts, and takes discs, as any machine does.

## Use the menu bar

Turn on Show OSMates in the menu bar in Settings > General. Its menu lists, under Running, the machines that run and the ones on their way, by name, each with the symbol of its state: a play symbol while it runs, a pause symbol while it's paused, a clock while it starts or waits to start, and a power symbol while it shuts down. A machine that records from your Mac's microphone, or a macOS machine whose run can, shows a microphone instead. Control Center says OSMates for every machine; the menu says which one.

Each machine's submenu starts with its state, as the library words it; a paused machine's says what holds it. Then comes a line for each thing going on, such as the agent that uses it or the microphone. Then come the actions that apply right now:

- Show Window, and Open in Terminal when ssh reaches the machine.
- Take Control while an agent drives the machine, or Resume Agent once you took it, and End Agent Session.
- Pause, or Resume after you paused it or your Mac slept.
- Suspend, once the machine can be suspended.
- Cancel Start while a macOS machine waits for another to stop.
- Shut Down, unless your Mac holds the machine at a write it couldn't make: a full disk, or its TPM's state it couldn't save. Its window then has Force Stop….

Start lists the library's machines that can start, and resumes a suspended one. It doesn't bring OSMates forward. An agent's question comes first in the menu: it names the agent that asks, or says "2 questions are waiting…", counting your paired Macs' questions too, and opens the [Agent Question window](agents.md#allow-an-agent). Finish Updating OSMates… comes next when an update waits. Show Library (⌘0) opens the library. When an action fails, the library opens with the alert and the machine selected.

While the menu bar shows OSMates, closing the library keeps OSMates open with its Dock icon. Quitting OSMates stops no machine. To remove it, turn the setting off, or hold ⌘ and drag the symbol out of the menu bar. Control-F8 moves the keyboard to the menu bar's right side.

## Create a machine

New Machine… (⌘N) asks which system you want, in four groups:

- Linux: Debian, Ubuntu, Fedora, Debian 13 Desktop, and Linux from a Disk Image…, a file you choose or drop.
- macOS: from Apple, or from an IPSW file.
- Windows: Windows 11 for Arm, from Microsoft's ISO image.
- From Another App: a Windows 11 for Arm, Linux for Arm or macOS machine from another Mac app. [Windows machines](windows.md#move-windows-from-another-app), [Linux machines](linux.md#move-linux-from-another-app) and [macOS machines](macos.md#move-macos-from-another-app) have the steps. A Linux disk handed alone also offers Use as Disk Image…, which sets it up anew with cloud-init.

Continue opens the form: the name, the installation file where there is one, CPUs, memory and disk, the display and the account, and how much room the machine needs on the library's volume. A macOS or Windows machine also takes its language, region, keyboard and time zone, and Windows its edition ([macOS machines](macos.md#language-region-time-zone-and-keyboard), [Windows machines](windows.md#choose-the-edition-language-region-keyboards-and-time-zone)). The account takes a Password and Verify for macOS and Windows; a Linux machine signs in with the keys under Public Keys, where Add Key… adds one, and a key added twice is one row. The form says what's wrong under the field as you type, and Create stays off until it's right. Previous goes back, and Cancel closes it. While Create waits for the background service, the form waits too.

A Linux machine from a URL with its checksum, or with your own cloud-init user-data, is made from the command line: `osmates vm create --image <URL> --checksum` and `--user-data`. [Linux machines](linux.md#make-one-from-any-disk-image) has the details.

File > Open… (⌘O) takes an ISO or IPSW file, a disk image, or another app's machine, and opens the creator at that system's form with the file. So does dragging the file onto the library window, and an ISO or IPSW onto OSMates' Dock icon or Finder's Open With. An ISO without Windows, such as a Linux ISO, stays at the first step, which says why. A creation that waits for its file takes one dropped on it the same way. Nothing is made until you click Create.

Where no other app opens IPSW files, double-clicking one opens OSMates. IPSW files for iPhone and iPad are refused once they're copied.

The installation file or disk image can stay in Downloads. The app hands it to the background service, which reads it without asking for access to the folder.

OSMates reads a Windows ISO before it copies anything. One it can't install from, such as an ISO for x64 PCs, is refused right away, with the reason under the Installation File row. A file that passes and still can't install its system is refused once it's copied, and so is an IPSW that doesn't fit. The creation then waits for another file, with Open Download Page beside Choose the File and Resume….

The new machine's row shows its progress, and selecting it shows the step, how far it is, its settings and Stop Creating…. Quitting the app doesn't stop a creation, and a download carries on by itself after the service restarts. An installation's window closes when the installation ends. Start then opens the new machine in a window of its own.

## Use a machine's window

The window's title is the machine's name, and its subtitle says what's going on: a state other than plain running, the agent that uses it, or how to give your Mac its keyboard back. A window you haven't clicked in says Click to type.

The toolbar has Start, Pause or Resume, Shut Down, Take Snapshot, Keys, Clipboard for Windows, and Sound for Windows and macOS. Sound, and I/O > Sound, mute the machine and turn its microphone on or off ([Windows machines](windows.md#hear-and-record-sound), [macOS machines](macos.md#hear-and-record-sound)); on macOS from its next start. View > Customize Toolbar… adds Force Stop, Restart and Capture Keyboard.

The window has two menus of its own:

- Machine: Start, Pause or Resume (⌘R starts or resumes, and never pauses), Suspend, Shut Down (⇧⌘R), Restart and Force Stop…; Take Snapshot… and Show Snapshots; Machine Settings… (⌥⌘,); Show in Library, Show Agent Activity and Show Recordings; Take Control, Resume Agent, End Agent Session and Undo Agent Session….
- I/O: Capture Keyboard or Release Keyboard; Capture Pointer (⌃⌘P) on OSMates' own engine; Send Keys; Keyboard Shortcuts for Windows and Linux; Clipboard for Windows; Sound; Disc; and Network Access ([Limit what a machine reaches](network.md#limit-what-a-machine-reaches)).

Show in Library selects the machine in the library. The Dock icon's menu has Start, Pause or Resume, Suspend, Shut Down and Take Snapshot…. Help > OSMates Help opens these docs.

Click into the display and every key goes to the guest, ⌘Q and ⌘W too. The subtitle then says "Press ⌃⌥ to release the keyboard". ⌘V still pastes from your Mac into a Windows guest that takes your Mac's clipboard, and on OSMates' own engine ⌃⌘P still [captures the pointer](#capture-the-pointer-for-games). Control-Option, or I/O > Release Keyboard, gives the keyboard back to your Mac. VoiceOver keeps Control-Option for itself, so while it runs, the subtitle names I/O > Release Keyboard, and VoiceOver says how to release when the window first captures the keyboard.

In a Windows or Linux machine with Mac Style shortcuts, Control-click is a right click, as on your Mac. Control with a key, a scroll or another button is Ctrl.

On OSMates' own engine, a trackpad scrolls Windows and Linux smoothly, with the Mac's inertia, and pinch zooms as Ctrl and the wheel. A mouse wheel turns a notch at a time.

A window that the command line or an agent opened takes no keys until you click in it. The click that brings it forward does only that. The next click into the display captures the keyboard.

Drag the window to change the guest's resolution, on every machine whose guest takes it.

### Use full screen

View > Enter Full Screen (⌃⌘F) gives the machine your screen. The toolbar stays, with the machine's name and how to release the keyboard, while View > Always Show Toolbar in Full Screen is on, as it is at first; turn it off and the toolbar goes in full screen. While the keyboard is captured, the menu bar and the Dock are hidden; released, they show at the screen's edges. The guest keeps its size when you capture or release the keyboard.

### When a machine is paused or stopped

A paused machine's window shows a page in place of its display that says why: you paused it, your Mac is asleep, its disk is full or nearly full, or its TPM can't save its state. Resume is there when you can lift the pause, and Return presses it. Screenshots of a paused machine on Virtualization.framework show that page too.

Once the machine stops, the window says "“dev” Is Stopped", Failed with why, or "“dev” Is Suspended", with Start or Resume, which Return presses. A macOS machine that waits for another to stop shows why, with Cancel Start.

### When an agent drives

While an agent drives the machine, a bar below the title says so, with Recorded when its session is recorded, and Take Control. The agent's pointer shows in your accent color, with the agent's name. Once you take control, the bar has Resume Agent, End Agent Session and Undo Agent Session…; in a narrow window, the buttons that don't fit are in the Machine menu. [Take control from an agent](agents.md#take-control-from-an-agent) has more.

### Capture the pointer for games

Games read the mouse's motion, not where the pointer is. On a Windows or Linux machine of OSMates' own engine, choose I/O > Capture Pointer, or press ⌃⌘P. Your Mac's pointer hides and the guest gets a mouse that moves as yours does. The subtitle says "Keep the mouse still and press ⌃⌥ to release the pointer and keyboard"; press ⌃⌘P again to keep the keyboard. Switching to another app gives the pointer back too.

## Insert a disc

Each machine has a DVD drive. In the machine's window, choose I/O > Disc > Insert Disc…, pick an ISO or CDR file, and the disc goes in while the machine runs. Change Disc… swaps it, and Eject takes it out. In the library, the Overview's Discs section and the Machine menu have Insert Disc… or Change Disc… and Eject, and the Discs section takes an ISO dropped on it. A machine that's shut down gets the disc at its next start.

If the guest is using the disc, Eject asks the guest to let it go and waits 10 seconds. A guest that keeps it gets Eject Anyway, which takes the disc out whatever the guest says.

OSMates refuses a symbolic link or a Finder alias: choose the file it points to. On a Linux or macOS machine the disc has to be on your Mac's own disk. [Windows machines](windows.md#use-a-disc), [Linux machines](linux.md#use-a-disc) and [macOS machines](macos.md#use-a-disc) say what each guest shows.

## Choose what Command does in the guest

A Windows or Linux machine takes Mac Style shortcuts unless I/O > Keyboard Shortcuts says PC Style:

- ⌘C is Ctrl+C, and ⌘Tab is Alt+Tab;
- ⌘Space is the Windows or Super key;
- on Windows, ⌘Q is Alt+F4.

In PC Style, ⌘ is the Windows or Super key. A macOS machine gets your keys as they are.

In full screen with the keyboard captured, ⌘Tab goes to the guest. In a window, ⌘Space, Mission Control and ⌘Tab go to the guest once you allow it. Choose I/O > Keyboard Shortcuts > Allow System Shortcuts…, and allow OSMates in System Settings > Privacy & Security > Device Control and Data Access as the alert there explains. The help tag of Capture Keyboard says which shortcuts stay with your Mac.

I/O > Send Keys, or Keys in the toolbar, sends what your Mac keeps for itself, and keys a Mac keyboard lacks, such as Print Screen and Insert. ISO keys land where they're printed. JIS keys work in Windows and macOS machines.

## Shut down, pause or suspend a machine

- Shut Down asks the guest, which may decline. Once the guest has shut down, the window stays with Start.
- Unlike `osmates vm stop`, Shut Down never has the guest agent close Windows or macOS apps.
- On Windows, Shut Down wakes the display before it presses the power button. It says Installing Updates while Windows does. It says Did Not Shut Down when the guest still runs 2 minutes later.
- Force Stop… asks first, and warns while Windows works on its shutdown. The library offers it for a machine that runs, is paused or shuts down.
- Pause holds the machine, with its clock standing still, until you resume it.
- Suspend, in the Machine menu, the library or the Dock menu, saves the machine's memory to its bundle and turns it off.
- Restart, in the Machine menu of the library and of the machine's window, shuts a library machine down and starts it again, with its window and network access. A temporary machine has no Restart, since it's deleted when it stops.
- The [menu bar](#use-the-menu-bar) has Pause, Resume, Suspend and Shut Down for each running machine too.

Resume brings a suspended machine back where it was, even after your Mac restarts.

## When the Mac sleeps

Running machines pause when your Mac goes to sleep and continue when it wakes, with their clock set again and their network as it was. While the Mac sleeps, programs in the guest and requests already sent to it wait; a new request is refused until the Mac wakes. Resume or Shut Down in the machine's window, or Resume in the [menu bar](#use-the-menu-bar), ends the pause at once.

To keep your Mac from going to sleep on its own while a machine runs, as for a server or a CI runner, turn on Keep This Mac Awake While It Runs in the machine's Power pane, or run `osmates vm set dev --keep-awake`. Closing the lid, choosing Sleep from the Apple menu or a low battery still puts the Mac to sleep, and the display still turns off. Clones of the machine and `osmates run` keep the setting. Machines that agents make or clone don't.

## Start a machine when you log in

To have a machine start each time you log in to your Mac, as for a server or a CI runner, turn on Start at Login in its Power pane, or run `osmates vm set runner --start-at-login`.

- It starts without a window, with its Dock icon. A machine that was suspended when you logged out continues where it was; one that was shut down starts up.
- After your Mac restarts, it starts once someone logs in. With FileVault on, macOS can't log in by itself, so after a power loss the Mac waits at its login screen until someone does. A Mac without FileVault that logs in automatically (System Settings > Users & Groups) and starts up after a power failure (`sudo pmset -a autorestart 1`) brings its machines back by itself.
- It happens once per login: an update, or registering the background service again later in the same login, doesn't start a machine you shut down.
- Machines start one at a time, by name. A second one that would leave your Mac less than 4 GiB of memory doesn't start, nor a third macOS machine, nor one that fails to start twice; OSMates [notifies you](#notifications), with Start where it helps.
- Clones don't keep the setting. Temporary machines, and machines a program made that stop when it exits, can't have it. Agents can't change it.

If the background service runs but its login item isn't registered, the Power pane says so and offers Register, and says why if Register fails.

## Quit a machine

Quitting a machine turns it off, so OSMates asks first: Suspend, Shut Down or Cancel. Quit with ⌘Q in the machine's window once you've released the keyboard, or from its Dock icon. Shut Down can close the guest's apps without saving. Closing the window doesn't quit, and the machine keeps running.

To skip the question, select Do not ask again, or pick Suspend or Shut Down for When you quit a machine in Settings > General. Do not ask again keeps your choice only once the machine has actually suspended or shut down. OSMates still asks before a shutdown that would cut the machine's power and lose what it hasn't saved. Under Ask or Suspend, a machine that can't be suspended right now asks whether to shut down instead, and says why.

Logging out or restarting your Mac never asks. It suspends each machine that can be suspended and shuts down the rest, or shuts them all down when the setting says Shut Down. A save that takes longer than 45 seconds, or Windows installing updates, can cancel the logout once. Log out again when the machine is off.

[Suspend a machine](snapshots.md#suspend-a-machine) says which machines can't be suspended.

## Change a machine's settings

Machine Settings… (⌥⌘,), in the Machine menu of the library and of the machine's window, or the toolbar's Machine Settings, opens a window named after the machine, such as "dev Settings", at the pane you used last. Changes apply in the order you make them. While OSMates' background service doesn't answer, the panes keep their last values, dimmed, and say so.

- Hardware: CPUs and memory, typed or stepped, while the machine is shut down; a running one offers Shut Down there. For a Linux machine, whether it runs x86_64 programs with Rosetta ([Linux machines](linux.md#run-x86_64-programs-with-rosetta)).
- Storage: the disk's size, while the machine is shut down. Grow Disk… asks first ([Grow a disk](#grow-a-disk)).
- Display: its size, from the sizes that fit your screen, This Mac's Screen and the size it has, and Retina on Windows, unless the machine is suspended. A running guest that hasn't shown the size yet, or couldn't, says why.
- Sound: a Windows or macOS machine's mute and microphone, any time, on macOS from its next start.
- Power: Keep This Mac Awake While It Runs ([When the Mac sleeps](#when-the-mac-sleeps)) and Start at Login ([Start a machine when you log in](#start-a-machine-when-you-log-in)), any time.
- Network: Connection, which is Shared with the Mac, a Shared Network or a Host-Only Network by name, with New Network…, while the machine is shut down ([Put machines on a shared or host-only network](network.md#put-machines-on-a-shared-or-host-only-network)); Network Access, any time ([Limit what a machine reaches](network.md#limit-what-a-machine-reaches)); Identity, with its MAC address and addresses; and Port Forwards, which the command line adds.
- Sharing: shared folders, each with Read Only, and a Windows machine's clipboard, any time ([Files, the clipboard and shared folders](files.md)).
- Snapshots: Before Reverting, While Running (Never, Every Hour or Every Day), Include Memory, and how many of each to Keep ([Take snapshots by themselves](snapshots.md#take-snapshots-by-themselves)).
- Agents: Record Agent Sessions, with Show Recordings ([AI agents](agents.md#record-what-agents-do)); Programs in This Machine May Ask for Snapshots, Reverts and Restarts ([From inside the machine](snapshots.md#from-inside-the-machine)); and Allow an Agent… and Show Permissions for This Machine, which opens Permissions in the library for this machine.

A Windows machine's processor name and a display size of your own are set from the command line: `osmates vm set win --processor-name "<name>"`, while it's shut down, and `osmates vm resize win 2560x1440`.

## Change OSMates' settings

OSMates > Settings… (⌘,) has six panes:

- General: the [menu bar](#use-the-menu-bar), what quitting a machine does ([Quit a machine](#quit-a-machine)), [Time Machine backups](#back-up-machines-with-time-machine), a line when macOS turned OSMates' notifications off, and the background service: its status and version, Details with its process and running networks, and Register or Unregister…, which asks first ([Install OSMates](install.md#open-it-the-first-time)).
- Agents: the agent apps on your Mac and how they connect to OSMates ([Register OSMates with your agent](agents.md#register-osmates-with-your-agent)).
- Command Line: the `osmates` command in Terminal and your PATH ([Add the command line](install.md#add-the-command-line)), and ssh by Name ([Reach machines by name](network.md#reach-machines-by-name)).
- Remote: MCP over HTTP on this Mac, your paired Macs and tokens ([Remote](remote.md)).
- Updates: automatic checks and downloads, beta versions and Check Now, and on a beta its connection to osmates.com ([Update OSMates](install.md#update-osmates)).
- Privacy: the crash reports and usage statistics you turn on, and Show Reports… ([Send crash reports and usage statistics](diagnostics.md#send-crash-reports-and-usage-statistics)).

## Agents

The library's Agents section has three parts ([AI agents](agents.md)):

- Permissions: the questions waiting for you, and what each agent's program may do on each machine, with Allow an Agent….
- Activity: the audit trail, newest first, as it grows, with filters and search.
- Recordings: agents' recorded sessions, step by step, with their screens, video and programs' output, and Export….

When an agent asks for something, its question opens in an Agent Question window of its own, so the library stays usable while you check what the agent did. Settings > Agents connects your agent apps to OSMates.

The library's Machine menu has Show Agent Activity and Show Recordings for the selected machine, and so does a machine's window.

## Notifications

OSMates tells you about what happens while you're not looking:

- A machine you created is ready, when its creation took 2 minutes or more. Windows and macOS installations always do, a Linux machine when its download was slow, an import when its disk's conversion was. Start starts it.
- A creation you started stopped after 2 minutes or more, with Resume or Open Download Page when they help.
- A machine isn't responding: its guest agent hasn't answered for about 2 minutes and its screen hasn't changed. Click to see its window. Machines an agent created don't notify; the agent reads their events.
- The volume that holds your machines has less than 14 GiB free, with a sound, and machines that paused for room.
- A machine set to start when you log in didn't start, and why, until it runs.
- A running machine uses too much of your Mac's memory, an agent's machine too. Shut it down and start it again to give the memory back. The notification goes once it's back within its budget or stops.
- An agent asks for permission, a workspace's diff was taken as a machine stopped, or an update needs you.

A notification's action acts on the machine it's about, even when another machine has taken its name since. Don't Allow on an agent's question answers it without opening OSMates; when OSMates couldn't send that answer, the Agent Question window opens with the question and why. A click on a notice that an update failed to bring a machine back opens the library.

Each one shows at most once every 30 minutes. A creation's notification doesn't show while you're using OSMates, nor a machine's that isn't responding while its window is in front: you can see them already. Room, memory, diffs and machines that didn't start at login always show.

When OSMates isn't open, the background service may open it hidden to post a notification, at most once every 10 minutes. Its icon shows in the Dock, without a window.

OSMates has no notification settings of its own. Turn them off, or change their style, sounds and previews, in System Settings > Notifications > OSMates; Settings > General says when they're off. A Focus holds them back unless you allow OSMates in it.

## Grow a disk

Grow a stopped machine's disk with Grow Disk… in the Storage pane, which asks first, or with `osmates vm set`:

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

Space Windows frees goes back to your Mac. NTFS trims as it deletes, and Optimize Drives retrims each week. `vm info` and the Overview show what the disk takes. Your Mac gets the space back once no snapshot or clone holds those blocks. A disk on an ExFAT or FAT volume can't give space back.

## See what machines take

A machine's Overview shows, under Storage, its disk's size and what the disk takes on your Mac, and Total on This Mac: its whole bundle, with its snapshots, saved memory and firmware. The Snapshots row gives their part of it. These figures add up as Finder and `du` count them, so blocks a snapshot or a clone shares with the disk count in both. Deleting a snapshot frees what the Snapshots view says, not its whole figure.

While a machine runs or is paused, its Overview also shows, under Usage, its memory as Activity Monitor counts it, against the machine's budget. A Windows machine runs in OSMates' own process, so its Memory in Use holds the guest's memory and what OSMates needs beside it, up to 768 MB more than the guest's memory. A Linux or macOS machine's guest memory sits in a process of Virtualization.framework, which Activity Monitor lists under the machine's name, and OSMates' Process for it gets 512 MB. `osmates vm info` shows the same line. A machine that stays over its budget for about a minute [notifies you](#notifications). The power a machine draws is in `osmates vm info --json`, not in the app.

## Back up machines with Time Machine

Machines stay out of Time Machine until you turn Back up machines with Time Machine on in Settings > General > Backups. Their disks are large and change while machines run. Turning it on includes every machine, even one you left out with `tmutil addexclusion`; folders you exclude in Time Machine's settings stay excluded. Backups made before keep their copies. `osmates backups include` and `osmates backups exclude` do the same, and `osmates status` shows the setting.

Snapshots stay on this Mac, so they don't replace a backup. Time Machine's local snapshots of the volume can still hold blocks a running machine rewrote, as purgeable space, until macOS removes them.
