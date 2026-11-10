# Take control from an agent

Stop an agent, hand control back, or end its session. Only one agent session drives a machine at a time.

## Take control

Choose **Take Control**. You can also click or scroll the display, or type while the agent has the keyboard.

The agent's typing stops and its pressed keys release. Your first click doesn't reach the machine.

To give control back, choose **Resume Agent**. To finish the session, choose **End Agent Session**.

These actions are in:

- The **Machine** menu.
- **Overview** in the library, which also shows the agent, when it started and whether it's recorded.
- The machine window.
- The library toolbar, where you'll find **Take Control** or **Resume Agent**.
- The machine's sidebar menu and the [menu bar](app.md#use-the-menu-bar) submenu, which also have **End Agent Session**.

In Terminal:

```sh
osmates vm control dev --pause
osmates vm control dev --resume
```

While an agent drives, its pointer shows in the machine window with its name. Its screenshots don't include the pointer.

The agent's first change takes a snapshot. The snapshot is marked Agent, and the newest 5 are kept. See [Schedule automatic snapshots](snapshots.md#schedule-automatic-snapshots).

If the microphone of a macOS machine or a Linux desktop blocks agent control, turn it off and restart. See [Hear and record sound](settings.md#hear-and-record-sound).

## Undo an agent's changes

Undoing restores the disks from the snapshot taken when the session began. The current state is saved first as a snapshot.

A running machine is turned off without a shutdown, then starts again. Unfinished writes to shared folders can be lost.

Shared folders, copies on your Mac and data sent over the network stay as they are.

1. Choose **Undo Agent Session…** from **Overview** or the **Machine** menu.
2. Confirm.

In Terminal:

```sh
osmates vm undo-session dev
```

If another session's snapshot becomes the latest while you confirm, nothing changes. The app asks about that snapshot. In Terminal, run the command again.
