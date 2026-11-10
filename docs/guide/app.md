# Use the OSMates app

Create and manage machines in the library, then open a machine's window to use its desktop.

## Get started

Open OSMates to see the library. On first launch, follow [Open it the first time](install.md#open-it-the-first-time) to choose your first machine and connect for updates.

## Create a machine

1. Choose File > New Machine… (⌘N), or click + in the library toolbar.
2. Choose a system and click Continue.
3. Enter a name and review the resources, display and account. Choose an installation file if requested.
4. Check the space required on the library's volume, then click Create.

New Machine groups the choices by system:

- Templates: your templates, listed first. See [Make machines from a template](templates.md).
- Linux: Debian 13 (trixie), Ubuntu 26.04 LTS, Fedora 44 Cloud, Debian 13 Desktop or Linux from a Disk Image…. Choose or drop a disk image for the last option.
- macOS: macOS from Apple or macOS from an IPSW File….
- Windows: choose Windows 11 for Arm from an ISO File… and provide the Arm64 ISO from Microsoft.
- From Another App…: import a [Windows](windows.md#move-windows-from-another-app), [Linux](linux.md#move-linux-from-another-app) or [macOS](macos.md#move-macos-from-another-app) machine. Windows and Linux machines must be for Arm.

Follow the system guide for details: [Windows](windows.md), [Linux](linux.md) or [macOS](macos.md). A Linux disk imported alone also offers Use as Disk Image…, which sets it up again with cloud-init.

For Windows and macOS, choose language, region, keyboard and time zone. Windows also takes an edition. See [Windows setup](windows.md#choose-the-edition-language-region-keyboards-and-time-zone) and [macOS setup](macos.md#choose-language-region-time-zone-and-keyboard).

Windows and macOS account fields include Password and Verify. Linux uses the keys under Public Keys. Choose Add Key… for another key; adding the same key twice leaves one row.

Errors appear below fields as you type. Create stays unavailable until they're fixed. Previous returns to the system choice; Cancel closes the form. The form stays open while the background service accepts the request.

Linux from a Disk Image also takes an HTTPS URL, as [Use a Linux disk image](linux.md#make-one-from-any-disk-image) shows. To start a Linux machine with your own cloud-init user-data, see [Add your own user-data](linux.md#add-your-own-user-data).

### Create a machine from a file

Choose File > Open… (⌘O) and select an ISO, IPSW, disk image or another app's machine. OSMates opens New Machine with the file selected. You can also:

- drop the file onto the library;
- drop an ISO or IPSW onto the Dock icon;
- use Finder's Open With for an ISO or IPSW.

A creation waiting for its file accepts a dropped file too. Nothing is created until you click Create.

An ISO without Windows, such as a Linux ISO, stays at the system choice with an explanation. If no other app opens IPSW files, double-clicking one opens OSMates. Files for iPhone and iPad are refused after copying.

Keep installation files in Downloads if you like. OSMates passes them to the background service without asking for access to that folder.

Windows ISOs are checked before copying. An incompatible file, such as an x64 ISO, gets a reason below Installation File. Other installation errors, including an incompatible IPSW, can appear after copying. The creation then waits for a replacement, with Open Download Page and Choose the File and Resume….

### Follow an installation

Select the new machine's row to see the current step, progress, settings and Stop Creating…. The row also shows progress.

Quitting OSMates doesn't stop creation. Downloads resume after the background service restarts. The installation window closes when installation finishes. Choose Start to open the new machine's window.

## Find your way around the library

Select a machine in the sidebar. Switch between Overview and Snapshots in the toolbar, or use View > Overview (⌘1) and View > Snapshots (⌘2). See [Use the Snapshots view](snapshots.md#use-the-snapshots-view).

The sidebar groups items under:

- Machines: saved machines and creations in progress, with a system symbol and state such as Running, Stopped or Downloading 34%.
- Templates: machines that never start or change, which new machines are made from. This appears only while needed. See [Make machines from a template](templates.md).
- Temporary: machines deleted when they stop, including temporary agent clones. This appears only while needed.
- Not in Library: running machines opened from a spec file. They aren't deleted when stopped and can restart from their windows.
- Agents: Permissions, Activity and Recordings. Permissions shows the number of questions waiting. See [Review agent access and activity](#review-agent-access-and-activity).
- Remote Macs: paired computers, once you have paired one. See [Remote](remote.md#use-a-paired-mac).

Double-click a machine or press Return to start it or open its window. A running machine without a display opens in Terminal instead.

Use the toolbar for New Machine, the current Start, Resume or Shut Down action, Show Window or Open in Terminal, and Machine Settings. When an agent controls a machine, Take Control or Resume Agent appears. Force Stop… replaces the main action if a failed write prevents the machine from continuing.

Inspector (⌃⌘I) shows or hides the Info inspector. Search Machines filters by name, system, state or agent. In Permissions, Activity and Recordings, the same field searches that view. Press ⌘F to focus it.

### Find a machine action

The Machine menu lists actions for the selected machine. Unavailable actions are dimmed. Control-click a machine for the actions that apply now, or empty sidebar space for New Machine… and Open….

The menu includes:

- Start or Resume (⌘R), Pause, Suspend, Shut Down (⇧⌘R), Restart and Force Stop…;
- Show Window, Open in Terminal and Open in VS Code;
- Take Control or Resume Agent, End Agent Session and Undo Agent Session…;
- Take Snapshot…, [Update macOS…](macos.md#update-macos-inside-a-machine) for a running macOS machine, Insert Disc… or Change Disc…, Eject, Compact Disk… and [Export Disk…](files.md#export-a-disk);
- Make Template or Turn Back into Machine, and New Machine from Template…;
- Machine Settings… (⌥⌘,), Show Agent Activity and Show Recordings;
- Delete Machine… (⌘⌫).

Press Option with a stopped Windows machine selected to reveal Start with Basic Display (⌥⌘R).

⌘⌫ asks to delete the selected machine when the sidebar or Overview has focus. In Snapshots, Delete deletes the selected snapshot and ⌘⌫ does nothing.

Window > Library (⌘0) brings the library back. View > Show Sidebar (⌃⌘S) hides or shows the sidebar.

### Resolve a problem in the library

Alerts explain what failed and offer actions such as Start Without Network, Wait to Start or Open Download Page. OK closes the alert. Start From Disk… and Delete Machine… ask for confirmation. A failed machine's Overview keeps the explanation and actions.

If the background service stops answering, the library says OSMates Isn't Running. It shows the reason and Register, Try Again or Open Login Items Settings. Machine actions stay unavailable until the service answers.

Help > OSMates Help opens this guide. Help > Known Issues opens [known issues](known-issues.md). Help > Collect Diagnostics… saves logs, reports and versions in a zip; see [Report a problem](diagnostics.md).

Help > Acknowledgments lists components OSMates includes or downloads, their licenses and notices. It also appears in the Window menu. Its search matches every word you type; ⌘F focuses it. About OSMates labels versions before 1.0 and beta-channel releases as beta.

To export a stopped machine's disk as RAW or qcow2, see [Export a disk](files.md#export-a-disk).

## Read a machine's Overview

Select a machine and choose View > Overview (⌘1). Sections appear only when relevant:

- The last screen stays visible after the machine stops. Machines without a display have no preview.
- Status explains the current state and offers actions for problems. A suspended machine shows the save time, saved memory size and Start From Disk…. Network restrictions show Network Off Until Restart or Network Blocked. Failed reads show Some details may be out of date, with Try Again.
- Agent shows who controls the machine, since when and whether the session is recorded. It offers Take Control or Resume Agent, End Agent Session, Undo Agent Session… and Show Agent Activity. It stays while a session can be undone.
- Connect shows addresses, host name, a copyable SSH command and Open in Terminal. Open in VS Code appears if that editor is installed and needs [ssh by Name](network.md#reach-machines-by-name). Turn On… beside Reach it by name with ssh opens that setting. Connect also reports the guest agent's connection and, on macOS, whether OSMates Agent may read controls.
- Usage shows Guest CPU, Mac CPU, Power and memory against the budget while running or paused. See [See what machines take](#see-what-machines-take).
- Storage shows disk size, space used, Total on This Mac and the snapshots' share. Fragmented disks offer Compact Disk… while stopped. A compaction, a move to another volume and an export each show their progress there with Cancel.
- Discs shows drive 1, with Insert Disc… or Change Disc… and Eject. Drop an ISO or CDR here to insert it.

The Info inspector shows the system and build, CPUs, memory, disk, display and additional disks. It also lists language, region, keyboards, time zone, Windows edition, account and creation date. While running, regional settings come from the guest.

For a clone or import, the inspector shows its source and what wasn't carried over. It also offers Machine Settings…. Temporary machines say they'll be deleted when stopped. If OSMates kept one after a failed run, it explains why. That machine can start and use discs like other machines.

## Use a machine's window

Open a running machine from the library. It has its own window, menus, toolbar and Dock icon. The Dock icon shows its screen.

The title is the machine's name. The subtitle shows its state, the agent using it or how to release the keyboard. Before you click inside, it says Click to type.

1. Click inside the display to send keys to the guest. This includes ⌘Q and ⌘W.
2. Press Control-Option (⌃⌥) to return the keyboard to your Mac, or choose I/O > Release Keyboard.
3. Drag the window's edge to change resolution, if the guest supports it.

The subtitle says Press ⌃⌥ to release the keyboard while captured. With VoiceOver running, Control-Option stays with VoiceOver. The subtitle names I/O > Release Keyboard instead, and VoiceOver announces the release method on first capture.

A window opened by Terminal or an agent doesn't capture keys until clicked. The first click brings it forward; the next click in the display captures the keyboard.

⌘V still pastes into the machine if clipboard sharing from your Mac is on. On OSMates' own engine, ⌃⌘P still [captures the pointer](#capture-the-pointer-for-games).

With Mac Style shortcuts in Windows or Linux, Control-click is a right click. Control with another key, scrolling or another mouse button stays Ctrl. On OSMates' own engine, trackpad scrolling keeps the inertia from your Mac and pinch sends Ctrl plus the wheel. A mouse wheel scrolls by notches.

### Use the toolbar and menus

The toolbar has Start, Pause or Resume, Shut Down, Take Snapshot, Keys and Clipboard. Windows, macOS, Debian 13 Desktop and Omarchy have Sound. Sound in the toolbar or I/O menu controls mute and microphone; macOS and Linux changes apply at the next start. See [Windows sound](windows.md#hear-and-record-sound), [macOS sound](macos.md#hear-and-record-sound) and [Linux sound](linux.md#hear-and-record-sound).

Choose View > Customize Toolbar… to add Force Stop, Restart or Capture Keyboard.

The window's Machine menu has Start, Pause or Resume, Suspend, Shut Down, Restart and Force Stop…. ⌘R starts or resumes, never pauses; ⇧⌘R shuts down. It also has:

- Take Snapshot… and Show Snapshots;
- Machine Settings… (⌥⌘,), Show in Library, Show Agent Activity and Show Recordings;
- Take Control, Resume Agent, End Agent Session and Undo Agent Session….

I/O has Capture Keyboard or Release Keyboard, Capture Pointer on OSMates' own engine, Send Keys, Keyboard Shortcuts for Windows and Linux, Clipboard, Sound, Disc and [Network Access](network.md#limit-what-a-machine-reaches).

Show in Library selects the machine there. The Dock menu offers Start, Pause or Resume, Suspend, Shut Down and Take Snapshot…. Help > OSMates Help opens this guide.

### Use full screen

Choose View > Enter Full Screen (⌃⌘F). View > Always Show Toolbar in Full Screen starts on, keeping the machine's name and keyboard release instructions visible. Turn it off to hide the toolbar in full screen.

While the keyboard is captured, the menu bar and Dock are hidden. Release it to reach them at the screen edges. Capturing or releasing doesn't change the guest's resolution.

### Resume a paused or stopped machine

A paused window replaces the display with an explanation: a manual pause, sleep, a full or nearly full disk, or TPM state that couldn't be saved. Choose Resume, or press Return, when the cause permits it. Screenshots of paused Virtualization framework machines show this page too.

A stopped window says the machine Is Stopped, Failed with a reason or Is Suspended. Start or Resume is the default button; Return presses it. A macOS machine waiting for another to stop explains why and offers Cancel Start.

### Take control from an agent

The bar below the title names the agent using the machine and shows Recorded when recording is on. Buttons that don't fit remain in the Machine menu. See [Take control from an agent](agents.md#take-control-from-an-agent) to pause its input, resume it or undo its changes.

### Capture the pointer for games

1. In a Windows or Linux machine using OSMates' own engine, choose I/O > Capture Pointer or press ⌃⌘P.
2. Move the mouse to send relative motion to the guest. The pointer on your Mac disappears.
3. Keep the mouse still and press ⌃⌥ to release both pointer and keyboard. Press ⌃⌘P instead to keep the keyboard captured.

The subtitle shows these instructions. Switching to another app releases the pointer too.

## Choose what Command does in the guest

Choose I/O > Keyboard Shortcuts in a Windows or Linux machine. Mac Style is the default:

| Shortcut | Guest receives |
|---|---|
| ⌘C | Ctrl+C |
| ⌘Tab | Alt+Tab |
| ⌘Space | Windows or Super key |
| ⌘Q in Windows | Alt+F4 |

In PC Style, Command becomes the Windows or Super key. A macOS guest receives keys unchanged.

In full screen, captured ⌘Tab goes to the guest. To send ⌘Space, Mission Control and ⌘Tab while in a window:

1. Choose I/O > Keyboard Shortcuts > Allow System Shortcuts….
2. Follow the alert to allow OSMates in System Settings > Privacy & Security > Device Control and Data Access.

Capture Keyboard's help text lists shortcuts still reserved by your Mac.

Use I/O > Send Keys or Keys in the toolbar for reserved keys or keys missing from your keyboard, such as Print Screen and Insert. ISO keys match their printed positions. JIS keys work in Windows and macOS machines.

## Insert a disc

1. In the machine's window, choose I/O > Disc > Insert Disc….
2. Select an ISO or CDR file.
3. Use Change Disc… to replace it or Eject to remove it.

Every machine has a DVD drive. You can also use the library's Machine menu or Overview > Discs, which accepts dropped files. Running machines receive the disc immediately; stopped machines receive it at their next start.

Eject waits up to 10 seconds for a guest using the disc. If it won't release it, Eject Anyway removes it regardless.

Choose the original file, not a symbolic link or Finder alias. Linux and macOS machines need the disc file on the local disk. See the disc instructions for [Windows](windows.md#use-a-disc), [Linux](linux.md#use-a-disc) and [macOS](macos.md#use-a-disc).

## Shut down, pause or suspend a machine

Choose an action in the Machine menu:

- Shut Down asks the guest to turn off. It may decline. The window stays open with Start after shutdown.
- Pause stops execution and the clock until you resume. The machine accepts no input, commands or files while paused. From Terminal, use `osmates vm pause dev` and `osmates vm resume dev`.
- Suspend saves your work for later. See [Suspend a machine](snapshots.md#suspend-a-machine) for space requirements and limits.
- Restart shuts down a library machine and starts it again with the same window and network access. Temporary machines have no Restart because stopping deletes them.
- Force Stop… cuts power after asking. It is available for running, paused or shutting-down machines.

Shut Down doesn't ask the guest agent to close Windows or macOS apps, unlike `osmates vm stop`. On Windows, it wakes the display before pressing the virtual power button. The status says Installing Updates during updates or Did Not Shut Down after two minutes. Force Stop… warns while Windows is shutting down.

Suspend is also in the library and Dock menus. The [menu bar](#use-the-menu-bar) offers Pause, Resume, Suspend and Shut Down too.

## Quit a machine

1. Release the keyboard if the guest has captured it.
2. Press ⌘Q in the machine's window, or quit from its Dock icon.
3. Choose Suspend, Shut Down or Cancel.

Shut Down can close guest apps without saving. Closing a window keeps the machine running. Quitting the OSMates library app also keeps machines running.

Select Do not ask again to remember a choice after it succeeds. You can also choose Ask, Suspend or Shut Down under When you quit a machine in Settings > General. OSMates still asks before a shutdown that would cut power and lose unsaved work.

With Ask or Suspend selected, a machine that can't suspend asks whether to shut down instead and explains why. See [Suspend a machine](snapshots.md#suspend-a-machine).

Logging out or restarting your Mac doesn't ask. It suspends machines that can suspend and shuts down the rest, or shuts down every machine if you chose Shut Down. A save taking longer than 45 seconds, or Windows installing updates, can cancel logout once. Log out again after the machine turns off.

## Keep a machine running while you're away

Running machines pause when your Mac sleeps and continue when it wakes. OSMates resets their clocks and restores network access. Programs and requests already sent wait; new requests fail until wake. Resume or Shut Down in the window, or Resume in the menu bar, can end the pause immediately.

To prevent automatic sleep while a machine runs:

1. Open Machine Settings… > Power.
2. Turn on Keep This Mac Awake While It Runs.

It needs [OSMates Pro](editions.md#what-pro-adds).

From Terminal:

```sh
osmates vm set dev --keep-awake
```

The display can still turn off. Closing the lid, choosing Sleep or a low battery still puts your Mac to sleep. Clones and `osmates run` keep this setting. Machines created or cloned by agents don't.

## Start a machine when you log in

1. Open Machine Settings… > Power.
2. Turn on Start at Login.

It needs [OSMates Pro](editions.md#what-pro-adds).

From Terminal:

```sh
osmates vm set runner --start-at-login
```

The machine starts with a Dock icon and no window. Suspended machines resume; stopped machines start from disk.

This happens once per login. An update or registering the service again won't restart a machine you shut down during the same login. If the service is running but its login item isn't registered, Power offers Register and reports any failure.

Machines start one at a time in name order. OSMates skips a machine that would leave less than 4 GiB of memory, a third macOS machine or one that fails twice. A [notification](#manage-notifications) explains why, with Start when useful.

Clones don't inherit this setting. Temporary machines and machines set to stop when their creating program exits can't use it. Agents can't change it.

### Restart after a power failure

Machines start only after someone logs in. With FileVault on, your Mac waits for a person to sign in after a restart.

Without FileVault, automatic login in System Settings > Users & Groups and `sudo pmset -a autorestart 1` can bring the Mac and its machines back after power returns.

## Restart a machine that stops responding

1. Open Machine Settings… > Power.
2. Turn on Restart When Not Responding.

It needs [OSMates Pro](editions.md#what-pro-adds).

From Terminal:

```sh
osmates vm set server --watchdog
```

When the machine's guest agent doesn't answer for 3 minutes while the machine runs and your Mac is awake, OSMates shuts the machine down as `osmates vm stop` does, turns it off if it doesn't shut down in time, and starts it again. Windows installing updates as it shuts down gets the time [Stop Windows](windows.md#stop-windows) describes. Time the machine is paused or your Mac sleeps doesn't count. A machine whose guest agent never answered since it started isn't restarted.

OSMates restarts a machine at most 3 times in an hour, also when OSMates restarts in between. The fourth time, it shuts the machine down, leaves it stopped and sends a [notification](#manage-notifications) with Start. `osmates vm events` lists each restart, and [Activity](agents.md#see-what-agents-did) shows it from OSMates.

If OSMates can't restart the machine yet, for example during an update, `osmates vm events` says why, the unresponsive-machine notification can appear, and OSMates tries again 3 minutes later.

The setting is off by default. Clones don't inherit it, temporary machines can't use it, and agents can't change it.

## Change a machine's settings

Select a machine and choose Machine > Machine Settings… (⌥⌘,), or Machine Settings in the library toolbar. The window, such as dev Settings, opens at the last pane you used. Changes apply in order. If the background service stops answering, old values stay visible but dimmed, with an explanation.

Choose the pane for your task:

- Hardware: set CPUs and memory while stopped, by typing or using the controls. Running machines offer Shut Down. Windows also has [Processor Name](windows.md#check-the-virtual-hardware) and Linux [Rosetta](linux.md#run-x86_64-programs-with-rosetta).
- Storage: [grow the disk](#grow-a-disk) while stopped.
- Display: choose a size that fits your screen, This Mac's Screen or the current size. Windows and Linux also have Retina. Suspended machines can't change display settings. A running guest reports if it hasn't applied a size or can't apply it.
- Sound: change mute and microphone for Windows, macOS, Debian 13 Desktop and Omarchy. macOS and Linux apply changes at the next start.
- Power: set [Keep This Mac Awake While It Runs](#keep-a-machine-running-while-youre-away), [Start at Login](#start-a-machine-when-you-log-in) or [Restart When Not Responding](#restart-a-machine-that-stops-responding) at any time.
- Network: change [Connection](network.md#put-machines-on-a-shared-or-host-only-network) while stopped and [Network Access](network.md#limit-what-a-machine-reaches) at any time. Identity lists MAC and IP addresses. Port Forwards lists forwards added from Terminal.
- Sharing: change [shared folders and the clipboard](files.md) at any time.
- Snapshots: set Before Reverting, While Running, Include Memory and Keep. See [Schedule automatic snapshots](snapshots.md#schedule-automatic-snapshots).
- Agents: set Record Agent Sessions and use Show Recordings. Allow [programs inside the machine to save and restore it](snapshots.md#let-programs-in-a-machine-save-and-restore-it). Allow an Agent… grants access. Show Permissions for This Machine opens its permissions in the library. See [Record agent sessions](agents.md#record-what-agents-do).

To set a size the Size menu doesn't list:

1. Open Machine Settings… > Display.
2. Choose Custom… under Size.
3. Enter a Width and Height in the machine's pixels.
4. Click Change.

Linux and Windows widths go in steps of 8.

From Terminal:

```sh
osmates vm resize win 2560x1440
```

## Change OSMates' settings

Choose OSMates > Settings… (⌘,). Its six panes cover:

- General: the menu bar, quitting machines, [Time Machine backups](#back-up-machines-with-time-machine) and background service. It also reports if macOS has turned notifications off. See [Start the background service](install.md#start-the-background-service) for Status, Version, Details, Register and Unregister….
- Agents: [connect agent apps](agents.md#register-osmates-with-your-agent).
- Command Line: [add `osmates` to Terminal and PATH](install.md#add-the-command-line), or turn on [ssh by Name](network.md#reach-machines-by-name).
- Remote: HTTP connections, paired computers and tokens. See [Remote](remote.md).
- Updates: automatic checks and downloads, beta versions, Check Now and the private beta connection. See [Update OSMates](install.md#update-osmates).
- Privacy: crash reports, usage statistics and Show Reports…. See [Send reports](diagnostics.md#send-crash-reports-and-usage-statistics).

## Use the menu bar

1. Open Settings > General.
2. Turn on Show OSMates in the menu bar.
3. Click its symbol to reach machines and waiting questions.

Running lists machines running, starting, waiting or shutting down. Symbols show play, pause, clock or power states. A microphone replaces the state symbol when a machine records from the microphone on your Mac, or a macOS machine's current run permits it. Control Center says OSMates; this menu identifies the machine.

Each machine's submenu starts with its state and reasons for a pause. It also lists activity such as an agent or microphone. Available actions follow:

- Show Window and Open in Terminal when SSH is available;
- Take Control or Resume Agent, and End Agent Session;
- Pause or Resume after a manual pause or sleep;
- Suspend when supported;
- Cancel Start for a macOS machine waiting for another to stop;
- Shut Down, unless an unsaved disk write or TPM state prevents it. Use Force Stop… in its window then.

Start lists machines ready to start and resumes suspended machines without bringing OSMates forward. Waiting agent questions appear first, including those from paired computers, and open the [Agent Question window](agents.md#allow-an-agent). Finish Updating OSMates… follows if an update needs attention.

Show Library (⌘0) opens the library. A failed action opens it with the machine selected and the error visible.

With the menu bar item on, closing the library leaves OSMates open with its Dock icon. Quitting OSMates keeps machines running. To remove the item, turn the setting off or Command-drag it out of the menu bar. Control-F8 moves keyboard focus to the right side of the menu bar.

## Review agent access and activity

Choose a view under Agents in the library:

- Permissions lists waiting questions and what each agent may do on each machine. Allow an Agent… grants access. The inspector sets an agent's [Access Limit](agents.md#limit-every-session-of-an-agent).
- Activity shows the audit trail, newest first, with filters and search. Verify Trail… checks that no record was changed or removed.
- Recordings shows recorded sessions step by step. Use Export… to save one.

Questions open in a separate Agent Question window so you can still review the library. Settings > Agents connects agent apps. Show Agent Activity and Show Recordings in either Machine menu open those views for the selected machine. See [Let your agent drive](agents.md).

## Manage notifications

OSMates notifies you when:

- a creation taking at least two minutes is ready, with Start;
- a creation stops after at least two minutes, with Resume or Open Download Page where useful;
- a guest agent hasn't answered for about two minutes and the screen hasn't changed;
- the machine volume has less than 14 GiB free, with a sound, or machines pause for space;
- a machine set to start at login fails to start;
- a machine set to restart when not responding stopped answering a fourth time in an hour, or didn't start again;
- a running machine exceeds its memory budget, including machines made by agents;
- an agent asks for permission, a workspace diff is collected at stop or an update needs attention.

Windows and macOS installations always take long enough for the creation notification. Linux downloads and imports notify if they take that long. Unresponsive machines made by agents don't notify; agents read events instead. Unresponsive machines set to restart when not responding notify only when OSMates can't restart them or leaves them stopped.

Click an unresponsive-machine notification to open its window. For excess memory use, shut down and restart the machine to release memory. The notification disappears once the machine returns to budget or stops. Failed-login-start notifications remain until the machine runs, and stopped-responding notifications until it starts.

Notification actions target the original machine even if another later takes its name. Don't Allow answers an agent question without opening OSMates. If the answer can't be sent, the question opens with an explanation. A notice about a machine that failed to return after an update opens the library.

Each notification appears at most once every 30 minutes. Creation notices are suppressed while you're using OSMates. Unresponsive-machine notices are suppressed while its window is frontmost. Space, memory, diff, failed-login-start and stopped-responding notices appear regardless.

The background service can open OSMates hidden to post a notification, at most once every 10 minutes. Its Dock icon appears without a window.

Change style, sounds, previews or permission in System Settings > Notifications > OSMates. OSMates has no separate notification settings; General reports when they're off. Focus also suppresses notifications unless you permit OSMates.

## Grow a disk

1. Shut down the machine.
2. Open Machine Settings… > Storage.
3. Choose Grow Disk…, enter the size and confirm.
4. Start the machine to grow its system volume.

From Terminal:

```sh
osmates vm set win --disk 96G
```

Disks can grow but can't shrink. At the next start:

- Linux uses `growpart` and its file system's tool.
- Windows recreates the recovery partition at the disk's end and extends C:.
- macOS uses `diskutil` after `osmatesd` moves the recovery container to the end.

Storage and `osmates vm info` show pending growth and why it waits. After a failure, Storage offers Try Again at Next Start. `osmates vm events` reports completed growth. Snapshots retain their original disk size.

## Keep room on your Mac

Free space when OSMates warns that the machine volume has less than about 14 GiB available. Finder includes purgeable space, so its figure can be higher. To make room on your startup disk, [move machines to another drive](volumes.md#move-a-machine). The warning watches your startup disk only.

Windows machines pause when their disk volume fills. `vm list` and `vm info` show `paused` and the reason. Guest requests fail until space returns, then the machine continues automatically with its programs intact. `vm resume` can't override this pause. `vm stop` turns the machine off immediately.

Linux and macOS machines pause earlier, with about 4 GiB free. They report the reason and refuse guest requests too. They continue once about 6 GiB has been free for a few seconds. Their reserved space lets `vm stop` and Shut Down shut the guest down cleanly.

Starts, clones, snapshots and `osmates run` are refused below 6 GiB free on the machine's volume. Errors identify the volume and how much to free. If a copy or download fills it, Resume continues after you make room.

Windows returns deleted space through NTFS trim and the weekly Optimize Drives retrim. Your Mac reclaims it once no snapshot or clone uses those blocks. ExFAT and FAT volumes can't reclaim it this way. The Overview and `vm info` show current disk usage.

## See what machines take

Open the Overview's Storage section. Disk size is the guest's capacity. Total on This Mac counts the whole bundle, including snapshots, saved memory and firmware. Snapshots shows their share.

These figures count shared blocks in both files, like Finder and `du`. Deleting a snapshot frees the amount shown in the Snapshots view, not its full file size.

Usage shows memory against the machine's budget while running or paused, using the same accounting as Activity Monitor:

- Windows Memory in Use includes guest memory and up to 768 MB for OSMates.
- Linux and macOS guest memory appears in a Virtualization framework process named after the machine. OSMates' Process has a separate 512 MB budget.

`osmates vm info` shows the same figures. A machine over budget for about a minute sends a [notification](#manage-notifications).

For a Windows machine, Usage also shows the power its process draws when your Mac reports it. `osmates vm info --json` gives it as `activity.watts`.

## Back up machines with Time Machine

1. Open Settings > General > Backups.
2. Turn on Back up machines with Time Machine.

Machines are excluded by default because disks are large and change while running. Turning this on includes all machines, even those excluded with `tmutil addexclusion`. Folders excluded in Time Machine settings stay excluded. Existing backups keep their copies.

`osmates backups include` and `osmates backups exclude` change the same setting. `osmates status` reports it.

Snapshots stay on this Mac and don't replace a backup. Time Machine's local volume snapshots can also retain rewritten disk blocks as purgeable space until macOS removes them.
