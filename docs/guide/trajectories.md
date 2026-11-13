# Collect agent trajectories

Run one task on several throwaway copies of a machine and keep each attempt as a trajectory for training or evaluation. You need OSMates Pro.

## Before you start

- Keep a machine or [template](templates.md) set up for the task, such as an Ubuntu desktop.
- Have a program that runs your agent on the task. It can be a script that calls `osmates agent`, or any agent that uses OSMates through MCP.
- Allow that agent's program on the machine, as [Control what an agent can do](agent-access.md) describes. Each copy lets it do the same.

## Run a task

Run:

```sh
osmates trajectory run ubuntu --task "Make a folder named done on the desktop" --count 4 -- ./agent.sh
```

OSMates makes 4 throwaway clones of `ubuntu`. In each one, it starts your program on your Mac once the clone is ready. Your program finds the clone's name in `OSMATES_MACHINE` and the task in `OSMATES_TASK`.

When your program ends, the clone is deleted. It's also deleted when something fails or you press Control-C.

A line shows each clone as it starts, runs your agent and ends. The command exits 0 when every clone gave a trajectory, whether the task passed or not.

## Check whether the task passed

Without a check, the task passes when your program exits 0. To judge the result inside the machine, add a script:

```sh
osmates trajectory run ubuntu --task "Make a folder named done on the desktop" --count 4 --check check.sh -- ./agent.sh
```

The script runs in each clone after your program, as the machine's administrator. Exit 0 means the task passed. On Windows, write it for PowerShell.

## What a trajectory holds

The run writes a new folder, `trajectories-<date>-<time>`, with a folder for each clone. To name another, add `--to <folder>`.

| File | What it holds |
|---|---|
| `entry.json` | The task, whether it passed, and the size and SHA-256 of every file |
| `trajectory.json` | Each tool call and its result, in the ATIF format other tools read |
| `events.jsonl` | Every click, key and text your agent sent, timed on the video |
| `video/` | The screen while your agent had the machine |
| `images/` and `trees/` | The screen and the accessibility tree after each step |
| `agent/` | What your program printed |

Inputs are in the machine's screen pixels. Each one's time is its place in the video, so you can find the frames around it.

Trajectories hold what was on the machine's screen and the text your agent typed. They stay in the folder you chose. OSMates doesn't upload them.

## Pack trajectories for training

Run:

```sh
osmates trajectory export trajectories-2027-01-15-080000 --to dataset --outcome passed
```

The export copies each trajectory into `dataset` and checks every file on the way. It adds `manifest.json`, which lists each task and outcome, and `SHA256SUMS`. To check the copy later, run `shasum -a 256 -c SHA256SUMS` in that folder.

Leave out `--outcome` to keep failed attempts too. A trajectory whose files changed is left out, and the command exits 1.

## How many run at once

- Clones run at once as far as your Mac's memory allows, keeping 4 GiB for the Mac.
- Two macOS machines run at a time.
- To run fewer, add `--parallel 2`.
- Each agent has 30 minutes. Change it with `--timeout <seconds>`.

## Keep one of your own sessions

To record any agent session this way, set **Record Agent Sessions** to **Trajectory** in **Machine Settings… > Agents**. Then write the recording as a trajectory, with the task and how it went.

In Terminal:

```sh
osmates vm set ubuntu --record trajectory
osmates recordings list ubuntu
osmates trajectory capture <recording> --task "Make a folder named done on the desktop" --outcome passed
```

The [command reference](https://osmates.com/docs/cli/trajectory/run) lists every option. The file formats have [JSON schemas](api.md#validate-results-with-schemas).
