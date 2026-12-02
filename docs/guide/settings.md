# Change a machine's settings

Each machine has its own hardware, display, sound, and device settings, apart from the app's settings.

## Find a setting

Select the machine, choose **Machine > Machine Settings**, then click a pane.

| To change | Pane | Guide |
|---|---|---|
| CPUs, memory, Rosetta, Secure Boot, or nested virtualization | Hardware | [Run a hypervisor inside a machine](nested-virtualization.md) |
| A Windows machine's firmware | Hardware | [Update the firmware](windows-use.md#update-the-firmware) |
| Disk size | Storage | [Grow a disk](storage.md#grow-a-disk) |
| Display size, 3D, or HDR | Display | [Change the display](#change-the-display) |
| Speakers and microphone | Sound | [Hear and record sound](#hear-and-record-sound) |
| Sleep, login, and restarts | Power | [Start, pause, and stop machines](power.md) |
| Connection and network access | Network | [Check and change a machine's network](network.md), [Limit what a machine reaches](egress.md) |
| Shared folders and clipboard | Sharing | [Copy files and share folders](files.md) |
| Camera and security key | Devices | [Use your Mac's camera](camera.md), [Use a security key](security-key.md) |
| USB devices | USB | [Use USB devices](usb.md) |
| Snapshot schedule | Snapshots | [Save and restore a machine](snapshots.md#schedule-automatic-snapshots) |
| Agent recording, access, and credentials | Agents | [Review what an agent did](agent-history.md), [Keep tokens out of your machines](credentials.md) |

Only machines that have sound show the Sound pane, and only those with a camera or security key show Devices. [What each system supports](engines.md) lists which ones do. App settings are in [Find your way around](app.md#change-osmates-settings).

## Change CPUs and memory

Shut the machine down before you change CPUs, memory, the connection, disk size, or processor name. Sound, sharing, power, the camera, and network access change while it runs.

1. Select the machine, choose **Machine > Machine Settings**, then click **Hardware**.
2. Set **CPUs** and **Memory**, within what your Mac has.

```sh
osmates vm set dev --cpus 4 --memory 8G
```

The defaults depend on the system, as [Requirements](requirements.md#what-each-machine-gets) lists.

## Change the display

Windows and macOS machines start at 2880 x 1800 pixels at 200%. Resizing the machine's window changes the size to fit.

1. Select the machine, choose **Machine > Machine Settings**, then click **Display**.
2. Choose a size under **Size**. For another size, choose **Custom**, enter a **Width** and **Height** in pixels, then click **Change**.

Linux and Windows widths go in steps of 8. Windows and Linux machines also have a Retina switch, and Windows takes a new scale at your next sign-in. A suspended machine can't change its display.

```sh
osmates vm resize dev 1920x1200 --scale 1
```

Windows goes up to 16,777,216 pixels in all, so a 6K display gets 5456 x 3072, scaled to fit. For Linux, see [Displays and 3D in Linux](linux-graphics.md).

## Hear and record sound

Machines with sound play it through your Mac's default output. The microphone is off on every new machine and clone, and the guest records silence until you turn it on.

1. Select the machine, choose **Machine > Machine Settings**, then click **Sound**. The machine's toolbar has **Sound** too.
2. Turn on **Microphone**, or mute the machine.
3. If you see a request for microphone access, click **Allow**.

```sh
osmates vm set dev --no-mute --microphone
```

Machines on the OSMates engine apply a change while they run. On Apple Virtualization, shut the machine down and start it again to apply a change. For a suspended machine, first run `osmates vm stop dev --discard`. Until then, turning the microphone off doesn't stop the recording.

The guest records silence while that request is open, after you refuse it, and while an agent drives the machine. Machines that agents create or clone start muted. On Apple Virtualization, an agent [can't drive](agent-control.md#if-an-agent-cant-take-control) a machine that hears your microphone.

`osmates vm info dev` shows the sound settings and what this run plays and records.
