# Use a machine's window

Type, point, go full screen and insert discs from a running machine's window. Open the window from the library first.

## Send keys and release the keyboard

1. Click inside the display. The guest now gets every key, including ⌘Q and ⌘W.
2. Press ⌃⌥ (Control-Option) to give the keyboard back to your Mac.

Drag the window edge to change the resolution, if the guest supports it.

The title bar shows the machine's name and state. Until you click, the subtitle says Click to type.

With VoiceOver on, ⌃⌥ stays with VoiceOver. Choose **I/O > Release Keyboard** instead.

A window opened by Terminal or an agent doesn't capture keys at first. The first click brings it forward. The next click captures the keyboard.

## Use the toolbar

The toolbar has the buttons you use most: **Start**, **Pause**, **Shut Down**, **Take Snapshot**, **Keys** and **Clipboard**. Windows, macOS, Debian 13 Desktop and Omarchy machines add **Sound**. So do Linux servers on [OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine). Windows and Linux machines on OSMates' own engine also have **Camera**, which turns green while the machine sees your Mac's camera. See [Use your Mac's camera in a machine](camera.md).

To add **Force Stop**, **Restart** or **Capture Keyboard**, choose **View > Customize Toolbar…**.

Everything else is in the **Machine** and **I/O** menus. **Machine > Machine Settings…** (⌥⌘,) opens [Change settings](settings.md#change-a-machines-settings).

## Use full screen

Choose **View > Enter Full Screen** (⌃⌘F). The toolbar stays visible. To hide it, turn off **View > Always Show Toolbar in Full Screen**.

While the keyboard is captured, the menu bar and Dock are hidden. Release the keyboard to reach them at the screen edge.

## Change displays

When you unplug a display or close the lid with one attached, the window moves to another display and shrinks to fit. The machine keeps its resolution. Resize the window to change it. A full-screen window takes the new screen's size.

## Resume a paused or stopped machine

A paused window says why the machine is paused. Click **Resume** or press Return once the cause is gone.

A stopped window says the machine is stopped, failed or suspended. Click **Start** or **Resume**, or press Return.

## Capture the pointer for games

Windows and Linux machines can take the pointer for games.

1. Choose **I/O > Capture Pointer** or press ⌃⌘P.
2. Move the mouse. The guest gets relative motion and your Mac's pointer disappears.
3. Keep the mouse still and press ⌃⌥ to release the pointer and the keyboard. Press ⌃⌘P to release only the pointer.

Switching to another app also releases the pointer.

## Choose what Command does in the guest

In a Windows or Linux machine, choose **I/O > Keyboard Shortcuts**. **Mac Style** is the default.

| You press | The guest gets |
|---|---|
| ⌘C | Ctrl+C |
| ⌘Tab | Alt+Tab |
| ⌘Space | Windows or Super key |
| ⌘Q in Windows | Alt+F4 |

With **PC Style**, Command becomes the Windows or Super key. A macOS guest always gets keys unchanged.

In Terminal:

```sh
osmates vm set win --shortcuts pc
```

Your Mac keeps ⌘Space, Mission Control and, in a window, ⌘Tab. To send them to the guest:

1. Choose **I/O > Keyboard Shortcuts > Allow System Shortcuts…**.
2. Follow the alert and allow OSMates in **System Settings > Privacy & Security > Device Control and Data Access**.

For keys your Mac keeps or your keyboard lacks, such as Print Screen and Insert, use **I/O > Send Keys** or **Keys** in the toolbar. ISO keys match their printed positions. JIS keys work in Windows and macOS machines.

## Type with another keyboard layout

`osmates vm type`, agents and sign-in type on the guest's layout. Dead keys and AltGr work. Text a layout can't type is pasted.

### Windows

The layout comes from the guest agent, so Ctrl+A selects all on a French keyboard too. If Windows can't report its layout and you installed with a non-US keyboard, nothing is typed.

If the sign-in keyboard can't type your password, change the keyboard in Windows. Then save the password again:

```sh
osmates vm password win
```

### macOS

The layout comes from your Mac's copy, so Dvorak and French work. For an input method your Mac lacks, text is pasted.

At the login window, sign in through the machine window if setup used a layout other than U.S. or ABC.

### Linux

Text types only on the US layout. With another layout, `vm type` names it and types nothing, and its default method pastes through the guest's clipboard. A server console has no clipboard tools, so it takes no text until the layout is US. To switch, run this in the guest:

```sh
localectl set-x11-keymap us
```

### In Terminal

`vm type` types at keyboard speed. Use `--method paste` to paste through the guest's clipboard. On macOS, `vm key` sends Command or Control with a letter to the matching key on that layout.

## Insert a disc

Every machine has a DVD drive.

1. In the machine window, choose **I/O > Disc > Insert Disc…**.
2. Select an ISO or CDR file.
3. To swap it, choose **Change Disc…**. To remove it, choose **Eject**.

You can also use the library's **Machine** menu, or drop a file on **Overview > Discs**. A running machine gets the disc at once. A stopped machine gets it at the next start.

Use the original file, not a symbolic link or Finder alias. If the guest holds the disc, **Eject** waits 10 seconds, then offers **Eject Anyway**.

In Terminal:

```sh
osmates vm disc insert win ~/Downloads/tools.iso
osmates vm disc eject win
```

Eject exits with status 75 if the guest holds the disc. Add `--force` to eject anyway. A symbolic link gives status 65, so pass the original file.

### Windows

Explorer shows an empty DVD drive until you insert a disc. A new disc appears within a second.

If a program locks the drive, Eject in Explorer does nothing. Use OSMates instead. A disc on an external volume keeps that volume busy until you eject it or shut the machine down.

### Linux

The disc appears as a read-only USB disk. Check its name, then mount it:

```sh
osmates vm exec dev -- lsblk -f
osmates vm exec dev -- mount -o ro /dev/sda /mnt
```

Unmount it in Linux before you click **Eject**. After a resume or a snapshot revert, mount it again.

A headless machine started without a disc must shut down before you insert one. Linux and macOS machines need the image on your Mac's own disk, not an external drive.

### macOS

The disc appears under `/Volumes`. Eject it in the guest's Finder, then click **Eject** in OSMates. Ejecting only in OSMates makes macOS report an improperly ejected disk.
