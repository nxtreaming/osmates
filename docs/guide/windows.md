# Windows machines

Install Windows 11 without touching the keyboard. Give OSMates the Windows 11 Arm64 ISO from Microsoft, and Windows 11 Pro installs itself and signs you in.

## Install Windows

Download the Windows 11 Arm64 ISO from Microsoft: it's the "multi-edition ISO for Arm64". Then create the machine with New Machine… in the app, or:

```sh
echo "$PASSWORD" | osmates vm create win --image windows --iso Win11_Arm64.iso --password-stdin
osmates vm start win
```

- Windows 11 Pro gets a local account with your user name and that password. `--user` picks another name.
- Setup boots from a disc of the ISO's boot files, so nobody has to press a key. The ISO itself stays as it is.
- Setup installs OSMates' guest agent, which [isn't signed](windows-guest-agent.md).
- The first start signs the account in.

You need your own license: OSMates installs Windows without activating it.

A file that isn't Microsoft's ISO for Arm64 is refused once it's copied: one macOS finds no volume in, one without Setup's boot files, or an ISO for x64 PCs, whose Setup the firmware can't start. The creation keeps its name, settings and password, and waits for another file. Open Download Page goes to Microsoft's page; Choose the File and Resume…, or `osmates vm create win --resume --iso <file>`, takes the right one. The command exits 65.

## Know what the machine has

- Secure Boot, with the keys and revocations of a PC sold in 2026. Windows keeps them current itself.
- A TPM 2.0. OSMates checks its state at each start, and never leaves it half written.
- A NAT network on a virtio-net device, and a display on a virtio GPU, with virtio-win's drivers. The app carries them.
- A power button.
- On a Mac with a battery, battery and charging that mirror your Mac.
- The machine's identifier as its SMBIOS UUID, which `osmates vm info` shows. A clone gets its own.
- A processor named OSMates Virtual CPU, with the same name, maker and ID on any Mac and after any update. Windows shows a speed of its own, which can differ on another Mac or macOS. Rename it while the machine is shut down, in Machine Settings or with `osmates vm set win --processor-name "..."`. A clone keeps it.
- A clock that keeps local time, as on a PC, in the zone Windows is set to. It's UTC at first, and the time zone of your Mac never reaches it. The clock carries over a stop, a revert and a clone.
- Speakers and a microphone, OSMates Audio, on Windows' own USB audio driver. See [Hear and record sound](#hear-and-record-sound).

## Hear and record sound

Windows plays through your Mac's output, and follows it when you pick another one. Mute a machine from the Sound button in its window, Machine > Sound, the Sound pane of Machine Settings, or the command line:

```sh
osmates vm set win --mute
osmates vm set win --no-mute
```

The machine's microphone is off on every new machine and clone, and Windows records silence. Turn it on and macOS asks once whether OSMates may use your microphone:

```sh
osmates vm set win --microphone
```

Windows then hears your Mac's microphone while it records, and silence while macOS asks, after a no, or while an agent drives the machine. You can change macOS's answer in System Settings > Privacy & Security > Microphone. Machines that agents make or clone, and throwaway runs, start muted. `osmates vm info win` shows what plays, where and how late.

## Change the display

The display starts at 2880x1800 at 200%, a window of 1440x900 points. Drag the window, or set a size:

```sh
osmates vm resize win 1920x1200 --scale 1
```

Windows takes a new scale on your desktop, and draws at it from the next sign-in.

## Sign in

`osmates vm sign-in` types the account's password from your Keychain at the login or lock screen. It types nothing when the account is signed in already.

```sh
osmates vm sign-in win
```

## Run programs and copy files

The guest agent runs as a Windows service and answers over a USB serial port. Programs run as LocalSystem, unless `--desktop` runs them as the user at the screen:

```sh
osmates vm exec win -- cmd.exe /c ver
osmates vm copy notes.txt 'win:C:\Users\Public\'
```

`--desktop` opens a program on the user's desktop, and `--arch x64` runs a program's x64 code. [Files, the clipboard and shared folders](files.md) covers shares, drag and drop and the clipboard.

## Stop Windows

`osmates vm stop` has the guest agent shut Windows down. When the guest agent can't, it presses the power button.

- A Windows whose guest agent took the shutdown, or that shows it's installing updates, isn't turned off while it makes progress. That lasts up to 2 hours, and `vm info` says how far it is.
- Without its guest agent, Windows gets 30 seconds after the press, unless it shows it's installing updates.
- `vm stop --force` turns the machine off at once. While Windows installs updates, that can leave it unable to start.

## Get Windows back when it won't start

A Windows that restarts 5 times in a row, each within 3 minutes, is turned off. That counts restarts before its guest agent answered, or with a stop code on screen. `vm info` gives the stop code's number and `vm events` its name.

After two failed starts, Windows goes to Windows RE, as a PC does. Windows RE waits there, or rolls back an update that a cut left half done. Then Windows boots, after a restart or at the next start.

With BitLocker on, Windows RE may ask for the drive's recovery key. While Windows still starts, `manage-bde -protectors -get C:` shows it. A key saved to a Microsoft account is at aka.ms/myrecoverykey.

A machine whose TPM can't save its state pauses until it can, and refuses requests to the guest meanwhile. One whose TPM state was changed outside OSMates doesn't start. `vm info` names the file and the two ways out.

## Take snapshots

Windows snapshots hold the disk, and with `--memory` the memory too. [Snapshots, clones and suspend](snapshots.md) has the details.
