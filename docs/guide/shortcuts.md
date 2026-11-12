# Control machines with Shortcuts and Siri

Start, shut down, suspend and snapshot your machines from the Shortcuts app, Spotlight and Siri. The background service must be on, as for the library.

## Add a machine action to a shortcut

1. Open the Shortcuts app and create a shortcut.
2. In the action list, search for **OSMates**.
3. Drag **Start Machine** into the shortcut.
4. Click **Machine** and choose a machine.

The other actions are **Shut Down Machine**, **Force Stop Machine**, **Suspend Machine**, **Take Snapshot** and **Find Machines**. Start, shut down, force stop and suspend pass the machine on to the next action. A shortcut can start a machine, then take a snapshot of it.

The actions run in the background. A machine's own window opens when it starts.

## Start a machine without its window

**Start Machine** opens the machine's window. To start it in the background, expand the action and turn off **Open Window**.

To wait until the machine can run commands, set **Wait Until** to **Its Guest Agent Answers**.

## Run an action from Spotlight or Siri

The actions are in Spotlight and Siri once OSMates is installed. Say or type the phrase with your machine's name:

- "Start dev in OSMates"
- "Shut down dev in OSMates"
- "Suspend dev in OSMates"
- "Take a snapshot of dev in OSMates"

Siri and Spotlight learn your machines' names on this Mac. Temporary machines aren't offered.

## Shut down or force stop from a shortcut

**Shut Down Machine** turns off a guest still running 30 seconds after it was asked, and unsaved work in it is lost. Windows that installs updates gets up to 2 hours. The action waits up to 3 minutes, then says the machine is still shutting down.

**Force Stop Machine** always asks first, with the same warning as the library. A shortcut that runs while nobody answers can't force a machine off.

## Take a snapshot from a shortcut

Add **Take Snapshot**. Without a name, the snapshot is named by the date and time. It saves the machine's memory while the machine runs, is paused or is suspended. Turn off **Include Memory** to save the disks only.

## See what shortcuts did

Activity shows each action as "You, through Shortcuts".

In Terminal:

```sh
osmates audit show --session shortcuts
```

## If it doesn't work

- **"OSMates' background service isn't on."** The dialog offers to open OSMates. Turn the service on in the library, then run the shortcut again. See [Start the background service](install.md#start-the-background-service).
- **An action says why it can't run.** The words are the library's. Some offer a next step, such as **Wait to Start** or **Start Without Network**.

## Limits

- Only machines of this Mac's library are offered, not templates or a paired Mac's machines.
- An error leaves out what the guest wrote, because Siri can read it aloud.
- Renaming a machine keeps it in your shortcuts. Deleting it breaks them.
