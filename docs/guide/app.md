# Find your way around

The library window lists your machines, and its menus, the menu bar item, and Settings hold everything else.

## Find a machine

Select a machine in the library's sidebar. To filter by name, system, state, or agent, type in **Search Machines**.

The sidebar groups machines under Machines, then Templates, Temporary, and Not in Library when they have any. Temporary machines are deleted when they stop. Not in Library holds running machines opened from a spec file.

Below the machines, Agents holds permissions, credentials, activity, and recordings, as in [Control what an agent can do](agent-access.md). Remote Macs lists [Macs you paired](remote.md).

To start a machine or open its window, double-click it. A running machine without a display opens in Terminal. If you close the library, choose **Window > Library**.

## Act on a machine

Select a machine, then open the **Machine** menu. Actions the machine's state doesn't allow are dimmed. Control-click a machine to see only the ones that apply now.

The toolbar has New Machine, Start or Shut Down, Show Window, and Machine Settings.

To delete a machine with its disk and snapshots, which you can't undo, choose **Machine > Delete Machine**.

## Read a machine's Overview

Select a machine, then click **Overview** in the toolbar. The Overview shows the machine's state and any problem, its addresses, an ssh command, and disk and memory use. See [Manage disk space](storage.md#see-what-machines-take).

To see the system, CPUs, memory, keyboards, and account the machine has, choose **View > Show Inspector**. A clone or an import also shows its source and what didn't come across.

## Use the menu bar

1. Choose **OSMates > Settings**, then click **General**.
2. Turn on **Show OSMates in the menu bar**.

The menu bar item lists running machines with their actions, and Start for stopped ones. Questions from agents wait at its top. With the item on, closing the library keeps OSMates open in the Dock.

## Change OSMates settings

Choose **OSMates > Settings**, then click a pane:

| Pane | Settings |
|---|---|
| General | Menu bar, quitting machines, [Time Machine](volumes.md#back-up-machines-with-time-machine), [downloaded images](volumes.md#keep-downloaded-images-on-another-drive), and the [background service](install.md#start-the-background-service) |
| Account | Your [edition](editions.md) and [account](account.md) |
| Agents | [Agent apps](agents.md) |
| Command Line | The [`osmates` command](install.md#add-the-command-line) and [ssh by name](ssh.md#reach-machines-by-name) |
| Remote | [Paired Macs](remote.md), connections, and tokens |
| Updates | [Automatic updates](update.md) |
| Privacy | [Crash reports and usage statistics](diagnostics.md) |

A machine's own settings are in [Change a machine's settings](settings.md).

## Manage notifications

OSMates notifies you when a creation finishes, space or memory runs low, or a machine stops responding or doesn't start. Agent questions, workspace diffs, and updates that need you also notify you.

Click a notification to open the machine. The same notification appears at most once every 30 minutes. To change how they look, choose **Apple menu > System Settings**, click **Notifications** in the sidebar, then click **OSMates**.

## If the library says OSMates Isn't Running

The background service has stopped answering, and machine actions stay dimmed. Click **Register**, **Try Again**, or **Open Login Items Settings**, whichever the library shows. See [Start the background service](install.md#start-the-background-service).
