# Install Windows

Install Windows 11 for Arm from Microsoft's ISO. You need your own Windows license.

## Install Windows

1. Choose **File > New Machine…**, select **Windows 11 for Arm from an ISO File…** and click **Continue**.
2. Click **Download from Microsoft** and get the multi-edition ISO for Arm64.
3. Drop the ISO on **Installation File**, or choose it there.
4. Enter a name, then a **Password** and **Verify** for the Windows account.
5. Click **Create**, then start the machine.

Setup runs without any key presses. It installs the [Windows guest agent](windows-guest-agent.md), creates a local account and signs in to it.

In Terminal:

```sh
printf '%s\n' "$PASSWORD" | osmates vm create win --image windows --iso Win11_Arm64.iso --password-stdin
osmates vm start win
```

The account uses your Mac's user name. Add `--user` to pick another. To move an existing Windows machine instead, see [Move a machine from another app](import-machine.md#move-windows-from-another-app).

## Replace an ISO that won't install

The app checks the ISO before it copies it. A rejected file creates no machine. The reason appears under **Installation File**, and `vm create` exits with code 65.

A usable ISO meets all of these:

- It is for Arm64 and Windows 11 build 26100 or later.
- It has one `install.wim` or `install.esd`, not a split image.
- It isn't an x64 image, including Microsoft's x64 Enterprise evaluation.
- It isn't Windows Server. Microsoft publishes Windows Server for x64 only.

Sometimes an ISO passes the check but Setup can't start. Creation then waits for another file:

1. Choose **Choose the File and Resume…**.
2. Select an ISO with the same edition and language.

In Terminal:

```sh
osmates vm create win --resume --iso Win11_Arm64.iso
```

## Choose edition, language and region

Set these under **Windows** in the creation form. The defaults come from your Mac.

| Setting | Default |
|---|---|
| Edition | Pro. Home and Home Single Language are also in Microsoft's ISO. |
| Language | A display language the ISO includes. |
| Region | Your Mac's region. If Windows doesn't support it, the form names the substitute. |
| Keyboards | Up to eight of your Mac's layouts. The last one you used for Latin letters comes first. |
| Time zone | Your Mac's zone, or UTC if Windows has no match. |

Home needs a product key at creation. In Terminal, add `--product-key-stdin` and put the key on the line after the password. The key is kept only until creation finishes.

Pro for Workstations, Pro Education, Education and Enterprise install as Pro. At first sign-in, Windows switches the edition with a published setup key. That key doesn't activate Windows.

Example with the other choices:

```sh
printf '%s\n' "$PASSWORD" | osmates vm create win --image windows --iso Win11_Arm64.iso --password-stdin \
    --edition education --region en-DE --keyboard 0000040C --time-zone Europe/Berlin
```

Run `osmates vm info win` to see what you chose and the edition Windows reports. Options are in the [`vm create` reference](https://osmates.com/docs/cli/vm/create).

## Activate Windows

Each Windows machine, including every clone, needs its own license. Windows 11 Pro keys work on Arm and x64. Microsoft explains your options in its [guidance for Macs](https://support.microsoft.com/en-us/windows/options-for-using-windows-11-with-mac-computers-with-apple-m1-m2-and-m3-chips-cd15fd62-9b34-4b78-b0bc-121baa3c568c).

Enter your key in **Settings > System > Activation**. Home machines can take it at creation. OSMates never activates Windows for you.

A digital license is tied to the hardware Windows sees. Microsoft doesn't say which changes count. If Windows deactivates, run the activation troubleshooter and choose **I changed hardware on this device recently**. See [Reactivate Windows after a hardware change](https://support.microsoft.com/en-us/windows/reactivating-windows-after-a-hardware-change-2c0e962a-f04c-145b-6ead-fb3fc72b6665).

| What you do | What Windows sees |
|---|---|
| Restart, stop, start, move on the same volume | The same hardware |
| Revert a snapshot | The same hardware, with a new VM Generation ID |
| Move to another volume | A new VM Generation ID |
| Change CPUs or memory | A new processor and memory configuration |
| Clone | A new PC. It needs its own license |
| Import from another app | The same system UUID, with new serial numbers, TPM, MAC address and firmware |

Activation after a revert or move, on another Mac, with volume keys or at KMS renewal hasn't been tested.
