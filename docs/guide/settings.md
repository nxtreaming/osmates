# Change settings

Change a machine's hardware, display and sound, set how OSMates notifies you, and adjust the app's own settings.

## Change a machine's settings

1. Select the machine and choose **Machine > Machine Settings…** (⌥⌘,).
2. Open the pane for your task.

| To do this | Open | Notes |
|---|---|---|
| Change CPUs or memory | **Hardware** | Machine must be stopped |
| Update a Windows machine's firmware | **Hardware** | Machine must be stopped. See [Update the firmware](windows-use.md#update-the-firmware) |
| Run a hypervisor inside the machine | **Hardware** | Machine must be stopped. See [Run a hypervisor inside a machine](nested-virtualization.md) |
| Grow the disk | **Storage** | See [Manage disk space](storage.md#grow-a-disk) |
| Change the display size | **Display** | See [Change the display](#change-the-display) |
| Mute or use the microphone | **Sound** | See [Hear and record sound](#hear-and-record-sound) |
| Keep your Mac awake, start at login, restart when not responding | **Power** | See [Start, pause and stop machines](power.md) |
| Change the connection, limit what the machine reaches | **Network** | See [Check and change a network](network.md) and [Limit what a machine reaches](egress.md) |
| Share folders or the clipboard | **Sharing** | See [Copy files and share folders](files.md) |
| Give the machine your Mac's camera | **Devices** | See [Use your Mac's camera in a machine](camera.md) |
| Give the machine a security key for passkeys | **Devices** | Machine must be stopped. See [Use a security key in a machine](security-key.md) |
| Attach a USB device | **USB** | Machine must be running. See [Use USB devices](usb.md) |
| Take snapshots on a schedule | **Snapshots** | See [Save and restore a machine](snapshots.md#schedule-automatic-snapshots) |
| Record agent sessions, grant an agent access or a credential | **Agents** | See [Review what an agent did](agent-history.md) and [Keep tokens out of your machines](credentials.md) |

Defaults depend on the system. See [Requirements](requirements.md#what-each-machine-gets). Values must fit your Mac. Windows machines and Linux machines on [OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine) also have **Processor Name**. See [Check the virtual hardware](windows-use.md#virtual-hardware). Linux machines on Virtualization.framework also have [Rosetta](linux-use.md#run-x86_64-programs-with-rosetta) and [Secure Boot](linux-use.md#use-secure-boot).

In Terminal:

```sh
osmates vm set <machine> --cpus 4 --memory 8G
osmates vm set <machine> --disk 64G
```

Stop the machine before you change CPUs, memory, the connection, disk size or processor name. Sound, the camera, sharing, power, recording and network access can change while it runs.

## Change the display

Resize the machine window to get a display that fits it. Windows and macOS machines start at 2880 × 1800 pixels at 200%, in a 1440 × 900 point window.

To choose a size, open **Machine Settings… > Display**. Pick a size that fits your screen. Suspended machines can't change the display.

To set a size the **Size** menu doesn't list:

1. Open **Machine Settings… > Display**.
2. Choose **Custom…** under **Size**.
3. Enter a **Width** and **Height** in the machine's pixels.
4. Click **Change**.

Linux and Windows widths go in steps of 8. Windows and Linux machines also have **Retina**. For Linux, see [Draw sharp on a Retina screen](linux-use.md#draw-sharp-on-a-retina-screen).

A Windows window in full screen on a 5K display gets 5120 × 2880 pixels at 200%. Windows sizes go up to 16,777,216 pixels. A 6K display gets 5456 × 3072, scaled to fit.

In Terminal:

```sh
osmates vm resize <machine> 1920x1200 --scale 1
```

Without `--scale`, the display keeps its density. Windows draws at the new scale after your next sign-in.

## Hear and record sound

Windows, macOS, Debian 13 Desktop and Omarchy machines play sound through your Mac's default output. So do Linux servers on [OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine). Other Linux machines have no sound. The microphone is off on every new machine and clone. With it off, the guest records silence.

1. Open **Machine Settings… > Sound**, or use **Sound** in the toolbar or **I/O** menu.
2. Turn on **Microphone**, or choose mute.

When you first turn the microphone on, macOS asks for access. To change your answer, open **System Settings > Privacy & Security > Microphone**.

In Terminal:

```sh
osmates vm set <machine> --no-mute
osmates vm set <machine> --microphone
```

`osmates vm info <machine>` shows the saved settings and the playback and recording of this run.

### Windows

Changes apply while the machine runs. Windows records silence while the access question is open, after you refuse access and while an agent drives the machine.

### macOS and Linux

A running machine keeps the settings it started with. Shut it down and start it again to apply a change. Turning the microphone off doesn't stop recording until then.

An agent can't drive a machine whose current run hears your microphone. Turn the microphone off and restart.

For a suspended machine, discard its saved memory first:

```sh
osmates vm stop <machine> --discard
osmates vm start <machine>
```

A run that starts during an agent session records silence, even after the session ends.

Machines that agents create or clone start muted.

## Manage notifications

OSMates sends a notification when:

- A machine creation that took two minutes or more finishes or stops.
- The machine volume has less than 14 GiB free, or machines pause for space.
- A guest agent hasn't answered for about two minutes and the screen hasn't changed.
- A machine set to start at login fails to start.
- A machine restarts too often, or doesn't start after a restart.
- A running machine goes over its memory budget.
- Your Mac stays low on memory for 30 seconds while machines run. It names them, largest first.
- An agent asks for permission, a workspace diff is ready or an update needs attention.

Click a notification to open the machine. The same notification appears at most once every 30 minutes.

To change the style, sound or previews, open **System Settings > Notifications > OSMates**. OSMates has no notification settings of its own. **Settings > General** tells you when macOS has turned them off. Focus also blocks them unless you allow OSMates.

## Change OSMates' settings

Choose **OSMates > Settings…** (⌘,).

- **General**: menu bar, quitting machines, [Time Machine backups](storage.md#back-up-machines-with-time-machine), [downloaded images](volumes.md#keep-downloaded-images-on-another-drive) and the background service. See [Start the background service](install.md#start-the-background-service).
- **Agents**: [connect agent apps](agents.md#register-osmates-with-your-agent).
- **Command Line**: [add `osmates` to Terminal](install.md#add-the-command-line) or turn on [ssh by name](ssh.md#reach-machines-by-name).
- **Remote**: HTTP connections, paired computers and tokens. See [Remote](remote.md).
- **Account**: your [edition](editions.md), what Pro adds, and [your account and its Macs](account.md).
- **Updates**: automatic checks, beta versions and **Check Now**. See [Update OSMates](install.md#update-osmates).
- **Privacy**: crash reports and usage statistics. See [Send reports](diagnostics.md#send-crash-reports-and-usage-statistics).
