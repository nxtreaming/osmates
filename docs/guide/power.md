# Start, pause and stop machines

Start, stop and pause machines, and decide what they do when you quit, log out, sleep your Mac or restart it.

## Start a machine

Select the machine in the library and click **Start**. The machine opens in its own window.

In Terminal:

```sh
osmates vm start <machine>
```

Add `--no-window` to start without a window. Screenshots and input still work. Click the Dock icon to open the window.

## Shut down a machine

In the machine window, choose **Machine > Shut Down** (⇧⌘R). The guest decides whether to turn off. If it declines, the window stays open.

- **Restart** shuts down and starts again with the same window. Temporary machines have no **Restart**, because stopping deletes them.
- **Force Stop…** cuts the power after asking. Unsaved work in the guest is lost.

In Terminal:

```sh
osmates vm stop <machine>
osmates vm restart <machine>
```

`vm stop` asks the guest agent to close Windows and macOS apps first. **Shut Down** in the app doesn't. Add `--force` to cut the power.

On Windows, updates can delay shutdown. The status reads Installing Updates, then Did Not Shut Down after two minutes. See [Stop Windows](windows-use.md#stop-windows).

## Pause a machine

Choose **Machine > Pause**. The machine and its clock stop. It accepts no input, commands or files until you resume.

In Terminal:

```sh
osmates vm pause <machine>
osmates vm resume <machine>
```

The menu bar item also offers **Pause** and **Resume**. OSMates pauses a machine itself when disk space runs out. See [Manage disk space](storage.md#keep-room-on-your-mac).

## Suspend a machine

Choose **Machine > Suspend**. The machine saves its memory and devices, then turns off. To continue, click **Resume**, even after you restart your Mac.

You need free space equal to the machine's memory plus 1 GiB.

In Terminal:

```sh
osmates vm suspend <machine>
osmates vm start <machine>
```

To discard the saved memory and boot from disk, run `osmates vm stop <machine> --discard`.

A machine can't suspend in these cases:

- It's temporary.
- It's still starting.
- OSMates paused it, for example because the disk is nearly full.
- It's a Linux machine with a display or disc whose guest lacks the USB controller driver.
- It's a Linux machine with [3D acceleration](linux-use.md#use-3d-acceleration) on.

`vm suspend` explains why and leaves the machine running.

## Quit a machine

1. Release the keyboard if the guest has captured it.
2. Press ⌘Q in the machine window.
3. Choose **Suspend**, **Shut Down** or **Cancel**.

Shut Down can close guest apps without saving. Closing the window or quitting the OSMates app leaves machines running.

To stop being asked, set **When you quit a machine** in **Settings > General**. You're still asked before a shutdown that would lose unsaved work.

If a machine can't suspend, you're asked whether to shut it down instead.

### Logout and restart

Logging out or restarting your Mac doesn't ask. Machines that can suspend are suspended. The rest shut down. If you chose Shut Down, every machine shuts down.

Windows installing updates can cancel the logout once. Log out again after the machine turns off.

## Keep a machine running while you're away

When your Mac sleeps, running machines pause. They continue when it wakes, with their clocks reset and network access restored. Requests sent during sleep fail until wake.

To keep your Mac awake while a machine runs:

1. Choose **Machine > Machine Settings…** and open **Power**.
2. Turn on **Keep This Mac Awake While It Runs**.

This needs [OSMates Pro](editions.md#what-pro-adds).

In Terminal:

```sh
osmates vm set <machine> --keep-awake
```

The display can still turn off. Closing the lid, choosing Sleep or a low battery still sleeps your Mac. Clones and `osmates run` keep the setting. Machines that agents create don't.

## Start a machine when you log in

1. Open **Machine Settings… > Power**.
2. Turn on **Start at Login**.

This needs [OSMates Pro](editions.md#what-pro-adds).

In Terminal:

```sh
osmates vm set <machine> --start-at-login
```

The machine starts with a Dock icon and no window. A suspended machine resumes. A stopped machine boots from disk.

Machines start one at a time, in name order. A machine is skipped if it would leave less than 4 GiB of memory free, if it would be a third macOS machine, or after two failed starts. A notification says why.

If **Power** offers **Register**, the login item isn't registered. Click it.

Machines start only after someone logs in. With FileVault on, your Mac waits at the login screen after a restart. Without FileVault, you can bring everything back after a power failure:

- Turn on automatic login in **System Settings > Users & Groups**.
- Run `sudo pmset -a autorestart 1`.

## Restart a machine that stops responding

1. Open **Machine Settings… > Power**.
2. Turn on **Restart When Not Responding**.

This needs [OSMates Pro](editions.md#what-pro-adds).

In Terminal:

```sh
osmates vm set <machine> --watchdog
```

If the guest agent doesn't answer for 3 minutes, OSMates restarts the machine. Paused time and sleep don't count. A machine whose guest agent never answered isn't restarted.

After 3 restarts in an hour, the machine stays stopped and you get a notification with **Start**. `osmates vm events` lists each restart.

## Limits

- OSMates Free runs two machines at once. A third start offers **Wait to Start**, or in Terminal waits with `--queue`.
- Clones don't inherit **Start at Login** or **Restart When Not Responding**.
- Temporary machines can't use either setting.
- Agents can't change either setting.
- Both settings are off by default.
