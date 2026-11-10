# Use Windows

Sign in, run programs, stop Windows and fix a machine that won't start or draw its desktop.

## Sign in

The machine signs in to its account at the first start. For the lock screen later, run:

```sh
osmates vm sign-in win
```

The command types the password saved for the machine once the password box is ready. After a slow start that can take up to a minute. It types nothing when the account is already signed in.

If the keyboard Windows uses at sign-in can't type your password, change the keyboard in Windows. Then save the password again:

```sh
osmates vm password win
```

Typing follows the guest's layout. See [Type with another keyboard layout](window.md#type-with-another-keyboard-layout).

## Run programs

Programs run as the system account by default:

```sh
osmates vm exec win -- cmd.exe /c ver
```

Add `--desktop` to run as the signed-in user, on their desktop. Add `--arch x64` to run a program's x64 code. To copy files and share folders, see [Copy files and share folders](files.md).

## Stop Windows

```sh
osmates vm stop win
```

The guest agent shuts Windows down. Without it, Windows gets the virtual power button and 30 seconds to finish.

Windows may install updates while it shuts down. OSMates waits up to two hours and shows progress in `osmates vm info win`.

`osmates vm stop win --force` turns the machine off at once. Forcing it off during an update can leave Windows unable to start.

## Get Windows back when it won't start

After two failed starts, Windows opens its recovery environment. It can wait for you or roll back an interrupted update.

OSMates stops a machine that restarts five times in a row, each within three minutes. `osmates vm info win` shows the stop code number and `osmates vm events win` shows its name.

Recovery may ask for your BitLocker recovery key. While Windows still runs, get it with:

```powershell
manage-bde -protectors -get C:
```

A copy may also be on [your Microsoft account](https://aka.ms/myrecoverykey).

The machine pauses when its TPM can't save state. It won't start if the TPM state changed outside OSMates. `osmates vm info win` names the file and the two ways to recover.

## Get new drivers

Windows uses virtio-win 0.1.302 drivers for the display, network and shared folders. Setup installs them. `osmates vm info win` shows the installed version.

After an OSMates update with newer drivers, the next start from disk does this:

1. Saves a snapshot named `Before Windows drivers <set>, <date and time>`.
2. Installs the drivers once the guest agent answers. The window says **Installing Windows Drivers**.

The display and network drop out briefly, and shared folders stop. It takes about a minute. To undo it, revert to the snapshot.

If the snapshot fails, Windows starts without the update and retries at the next start. Resuming saved memory installs nothing.

To install again at the next start from disk:

```sh
osmates vm start win --install-drivers
```

After you revert to an older snapshot, the newer drivers stay out until you use `--install-drivers`. Drivers you or Windows Update install don't get a snapshot.

## Start with the basic display

If the display driver stops, Windows falls back to a 1024 × 768 firmware display. The window says **Basic Display**. Input and `vm exec` still work.

If a driver update caused it, revert to the snapshot taken before the update. To start once without the virtual GPU, hold Option and choose **Machine > Start with Basic Display**. In Terminal:

```sh
osmates vm start win --basic-display
```

That start can't resize, suspend or install drivers. The next normal start restores the GPU.

## Use 3D graphics

Windows draws in software with WARP. It doesn't use your Mac's GPU.

| You run | You get |
|---|---|
| Direct3D 9, 11 and 12 programs | Software rendering. Direct3D 11 and 12 reach feature level 12_1. |
| Edge and WebView2 | WebGL in software |
| WebGPU | No adapter |
| OpenGL programs, x64 or Arm64 | OpenGL 1.1, or 4.6 with Microsoft's compatibility pack |

For OpenGL 4.6, install **OpenCL, OpenGL and Vulkan Compatibility Pack** from the Microsoft Store inside Windows. It runs OpenGL on Direct3D 12.

These results were checked with Windows 11 build 26300, Edge 156 and pack 1.2608.3.0. For a program that needs a newer OpenGL, see [known issues](known-issues.md#windows-program-needs-a-newer-opengl).

macOS machines get Metal. Linux machines can use your Mac's GPU, see [Use 3D acceleration](linux-use.md#use-3d-acceleration).

## Virtual hardware

`osmates vm info win` shows the hardware and its state.

- Windows runs on OSMates' own engine. Linux and macOS use Apple's Virtualization framework.
- Secure Boot starts with current keys. Windows updates them itself.
- TPM 2.0 state is saved with the machine.
- The processor is named OSMates Virtual CPU on every Mac. Reported speed varies by Mac.
- A clone gets a new machine identifier.

To rename the processor:

1. Shut the machine down.
2. Open **Machine Settings… > Hardware**.
3. Enter a name in **Processor Name**.

In Terminal:

```sh
osmates vm set win --processor-name "My CPU"
```

Windows shows the new name from the next start. Clones keep the name. For snapshots, see [Save and restore a machine](snapshots.md).

## Update the firmware

A machine keeps its firmware until you update it.

1. Shut the machine down.
2. Open **Machine Settings… > Hardware**.
3. Click **Update Firmware…**, then **Update**.

A `Before firmware <version>` snapshot is saved first. Windows starts twice without a window to suspend and resume BitLocker. Until then the drive's key is unprotected.

In Terminal:

```sh
osmates vm update-firmware win
```

If the guest agent doesn't answer, nothing changes. Suspend BitLocker in Windows, shut it down, and add `--without-agent`. Otherwise Windows asks for its recovery key at the next start.
