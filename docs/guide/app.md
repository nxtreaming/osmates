# Use the library

The library is OSMates' main window. It lists your machines and starts, stops and inspects them.

## Find your way around the library

Select a machine in the sidebar. Click **Overview** or **Snapshots** in the toolbar to switch views. The shortcuts are ⌘1 and ⌘2.

The sidebar has these groups:

- **Machines:** your saved machines and creations in progress, with a state such as **Running**, **Stopped** or **Downloading 34%**.
- **Templates:** machines that never start, used to make new ones. See [Make machines from a template](templates.md).
- **Temporary:** machines that are deleted when they stop, such as an agent's temporary clone.
- **Not in Library:** running machines you opened from a spec file. They stay when stopped.
- **Agents:** **Permissions**, **Credentials**, **Activity** and **Recordings**. See [Control what an agent can do](agent-access.md), [Keep tokens out of your machines](credentials.md) and [Review what an agent did](agent-history.md).
- **Remote Macs:** Macs you paired. See [Connect clients and other Macs](remote.md#use-a-paired-mac).

**Templates**, **Temporary** and **Not in Library** appear only when they have something to show.

To start a machine or open its window, double-click it or press Return. A running machine without a display opens in Terminal.

The toolbar has **New Machine**, the main action for the selected machine (**Start**, **Resume** or **Shut Down**), **Show Window** and **Machine Settings**. Type in **Search Machines** to filter by name, system, state or agent. Press ⌘F to jump to it.

To show or hide the **Info** inspector, press ⌃⌘I.

If you close the library, choose **Window > Library** (⌘0) to bring it back.

## Find a machine action

Select a machine and open the **Machine** menu. Control-click a machine for the actions that apply to it right now.

The menu groups the actions:

- Power: **Start**, **Pause**, **Suspend**, **Shut Down**, **Restart** and **Force Stop…**. See [Start, pause and stop machines](power.md).
- Open: **Show Window**, **Open in Terminal** and **Open in VS Code**.
- Data: **Take Snapshot…**, **Update macOS…**, **Insert Disc…**, **Compact Disk…**, **Export Disk…** and **Make Template**. **Update macOS…** is for a running macOS machine.
- Management: **Machine Settings…** (⌥⌘,) and **Delete Machine…** (⌘⌫).

Dimmed actions aren't available in the machine's current state. Hold Option with a stopped Windows machine selected to show **Start with Basic Display**.

## Read a machine's Overview

Select a machine and press ⌘1 to see these sections:

- **Status:** why the machine is in its state, with actions for problems.
- **Connect:** the machine's addresses and host name, a command you can copy to ssh in, and **Open in Terminal**.
- **Storage:** disk size, space used and the share held by snapshots. A fragmented disk offers **Compact Disk…**. A compaction, a move and an export show their progress here with **Cancel**.
- **Usage:** guest CPU, Mac CPU, power and memory while the machine runs. See [Manage disk space](storage.md#see-what-machines-take).
- **Agent:** who controls the machine and whether the session is recorded. See [Take control from an agent](agent-control.md).

The **Info** inspector lists the machine's system, build, CPUs, memory, disk and display. It also shows language, region, keyboards, time zone, account and creation date. For a clone or an import, it shows the source and what didn't come across.

## Fix a problem in the library

An alert says what failed and offers the next step, such as **Start Without Network** or **Wait to Start**. A failed machine's Overview keeps the same explanation and actions.

If the library says **OSMates Isn't Running**, the background service has stopped answering. Click **Register**, **Try Again** or **Open Login Items Settings**, whichever the library offers. Machine actions stay dimmed until the service answers. For setup, see [Start the background service](install.md#start-the-background-service).

## Use the menu bar

1. Open **Settings > General**.
2. Turn on **Show OSMates in the menu bar**.
3. Click its symbol.

The menu lists running machines, each with a submenu of actions: **Show Window**, **Take Control**, **Pause**, **Suspend** and **Shut Down**. **Start** lists machines that are ready to start.

Questions from agents wait at the top of the menu and open the [Agent Question window](agent-access.md#allow-an-agent). **Show Library** (⌘0) opens the library.

With the menu bar item on, closing the library keeps OSMates open with its Dock icon. Quitting OSMates keeps machines running.

## Get help from the Help menu

- **OSMates Help** opens this guide.
- **Known Issues** opens [Fix a known problem](known-issues.md).
- **Collect Diagnostics…** saves logs and versions in a zip. See [Report a problem](diagnostics.md).
- **Welcome to OSMates** reopens the welcome window.
- **Acknowledgments** lists the components OSMates includes or downloads, with their licenses.
