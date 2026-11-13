# Create a machine

Create a machine from a template, an installation file or an image OSMates downloads. Windows needs an installation file. [Get one](requirements.md#get-an-installation-file) first.

## Create a machine in the app

1. Choose **File > New Machine…** (⌘N), or click **+** in the library toolbar.
2. Choose a system and click **Continue**.
3. Enter a name. Review the resources, display, account, network access and shared folders. Choose an installation file if the form asks for one.
4. Check the space the machine needs on the library's volume.
5. Click **Create**.

**Create** stays dimmed until you fix the errors shown under the fields.

The form offers these systems:

- **Templates:** machines you [made into templates](templates.md). They're listed first.
- **Linux:** Debian 13, Ubuntu 26.04 LTS, Fedora 44 Cloud, Debian 13 Desktop, Omarchy, Ubuntu Server 26.04 LTS (ISO), Fedora Server 44 (ISO), Fedora Workstation 44 (ISO), CentOS Stream 10 (ISO), openSUSE Leap 16.0 (ISO), **Linux from a Disk Image…** or **Linux from an ISO File…**.
- **macOS:** **macOS from Apple**, or **macOS from an IPSW File…**.
- **Windows:** **Windows 11 for Arm from an ISO File…**. The ISO must be Arm64.
- **FreeBSD:** FreeBSD 15.1.
- **From Another App…:** [move a machine](import-machine.md) from another app.

Windows and macOS machines take a password for the account. Linux and FreeBSD machines use the keys under **Public Keys**.

System-specific steps are in [Install Windows](windows.md), [Create a Linux machine](linux.md), [Install and use macOS](macos.md) and [Create a FreeBSD machine](freebsd.md). For Linux, that page covers language and region, an image URL and your own user-data.

In Terminal, `osmates vm images` lists the systems and defaults. With no options, `vm create` makes the default Linux machine:

```sh
osmates vm create dev
```

Pass the installation file with `--iso` for Windows or `linux-iso`, `--ipsw` for macOS or `--image` for a Linux disk image. The [command reference](https://osmates.com/docs/cli/vm/create) lists the other options.

## Draft a machine from a description

On a Mac with Apple Intelligence on, New Machine has a field above the systems. Describe the machine, and Apple Intelligence fills in the form.

1. Choose **File > New Machine…** (⌘N).
2. Under **Describe the Machine**, type what you need, such as "a Linux box with 3D for a game engine".
3. Click **Draft**. Click **Stop** to cancel it.
4. Check each setting. The form says what it changed to fit your Mac.
5. Choose a folder for each shared folder it suggests, or remove it.
6. Click **Create**.

The draft runs on your Mac and sends nothing. It never creates a machine by itself. A Windows draft still asks for the ISO and a password.

Without Apple Intelligence, or while its model downloads, the field isn't shown.

## Create from a file

Choose **File > Open…** (⌘O) and select an ISO, an IPSW or a disk image. New Machine opens with the file selected. Nothing is created until you click **Create**.

You can also:

- Drop the file onto the library.
- Drop an ISO or IPSW onto the Dock icon.
- Open an ISO or IPSW with Finder's **Open With**.

A Windows ISO is checked before it's copied. An x64 ISO is refused with a reason. An arm64 Linux ISO opens **Linux from an ISO File**, and one for x86_64 PCs is refused.

## Follow an installation

Select the new machine in the sidebar. The window shows the current step and its progress, and a **Stop Creating…** button.

Quitting OSMates doesn't stop the creation. When installation finishes, the installation window closes. Click **Start** to open the machine.

If the file is unusable, the creation waits. Click **Open Download Page** to get a new file, or **Choose the File and Resume…** to pick one.

## Resume an interrupted creation

A failed creation stays in the library, and so does one cut off by a restart. Select it to see where it stopped.

In Terminal:

```sh
osmates vm create dev --resume
```

If the command asks for the file again, add `--iso`, `--ipsw` or `--image` with its path. To give up, run `osmates vm delete dev`.

Control-C cancels a creation in Terminal. Downloaded files stay for next time.

## List, inspect and delete machines

In Terminal:

```sh
osmates vm list
osmates vm info dev
osmates vm delete dev
```

Commands accept a machine's name or its identifier. `--json` on `vm list` and `vm info` gives sizes in bytes.

Deleting a machine removes its disk and snapshots.

## Next steps

- [Use the library](app.md)
- [Move a machine from another app](import-machine.md)
- [Make machines from a template](templates.md)
