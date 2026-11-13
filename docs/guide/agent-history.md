# Review what an agent did

See every action an agent took, check that the record is intact, and replay recorded sessions.

## See what agents did

1. Select **Activity** in the library.
2. Narrow the list with **Range**, **Machine**, **From**, **Problems Only** or search.
3. Select a record to see its details.

In the details, **Show This Session** lists the related calls. **Show in Recording** opens that step's recording.

Records are newest first: when, machine, who, action and result. To see one machine's records, choose **Show Agent Activity** from its **Overview** or **Machine** menu.

In the toolbar, **Machine** lists your machines and the machines in the loaded records. To find a deleted machine, choose **Other Machine…** from **Machine**, select it and click **Show**.

## What the audit trail keeps

The audit trail records agent calls, changes you make in the app or on the command line, and machine creation, starts, stops and deletion. Each record has the agent, tool, machine and result.

It leaves out passwords, typed or pasted text, clipboard contents and command arguments. A command records its program and the number of arguments. A file copy records its size and SHA-256.

Records stay after you delete a machine. Find them by name or identifier.

In Terminal:

```sh
osmates audit show dev --since 2026-10-28
osmates audit show --newest-first --limit 50
osmates audit machines
```

`audit show` prints oldest first. `--newest-first` can't be combined with a machine or session. `--json` prints the stored records.

The trail keeps 90 days. Past 1 GiB, files older than 14 days are removed.

Agents can't read or change the trail. A program running as your account could rewrite it, which is what verifying is for.

If the trail can't be written, for example when the disk is full, agent calls stop. Your own actions continue.

To remove locked audit files, see [Uninstall OSMates](install.md#uninstall-osmates).

### Verify the audit trail

1. Select **Activity** in the library.
2. Click **Verify Trail…** in the toolbar.

The result names the file and line of each changed, rewritten or deleted record.

In Terminal:

```sh
osmates audit verify
osmates audit verify --against /Volumes/Backup/OSMates-Audit
```

Exit 0 means it found no problem. Exit 1 means a check failed. Only Terminal can compare against a copy kept elsewhere, such as a Time Machine backup, with `--against`. Terminal needs Full Disk Access to read a backup.

`--against` also takes [audit exports](audit-export.md), or a folder of them.

## Record what agents do

Recording is off for each machine. A clone keeps its source's setting. A clone made with `--preset agent-sandbox` turns it on.

1. Open **Machine Settings… > Agents**.
2. Set **Record Agent Sessions** to **Screens and Output**.

Choose **Screens, Output and Video** to add silent video.

In Terminal:

```sh
osmates vm set dev --record on
```

Use `--record video` to include video. `--record trajectory` also keeps every input and a tree after each step, for [agent trajectories](trajectories.md).

A recording covers one agent session on one machine. It keeps:

- Screenshots the agent takes.
- The screen when the agent takes control, after steps that can change it, and when you give control back.
- Accessibility trees the agent reads.
- Output from `vm_exec` and `vm_run`, as asciicast files.
- The machine's [network log](egress.md#review-network-activity) lines from the session.

The network log records traffic only when **Network Access** is **Allowed Destinations Only** or **Blocked**. With **Open**, the recording says the traffic wasn't logged.

Video is silent and records only when the screen changes.

Recordings contain visible text, including text typed on screen. They don't store the agent's input. Keys, pasted text, clipboard contents and file contents show up only as counts and sizes in the audit trail.

A [trajectory](trajectories.md) recording also keeps every input the agent sends, including the text it types or pastes.

Agents can't change the recording setting.

## Watch or export a recording

1. Select **Recordings** in the library and find the session.
2. Double-click it.
3. Select a step.
4. Click a view above it, such as **Tree** or **Details**.
5. Click **Export…** to save everything.

**Tree** shows the accessibility tree the agent read. **Details** shows the call, its outcome and each request. Press Space to open the screen in Quick Look.

Export needs [OSMates Pro](editions.md#what-pro-adds). Watching doesn't.

To delete a recording, choose **Show in Finder** and move it to the Trash.

In Terminal:

```sh
osmates recordings list dev
osmates recordings show rec-0123456789ab
osmates recordings export rec-0123456789ab --to ~/Desktop/dev-session
```

`recordings export` and `recordings show --json` need Pro too. Take the identifier from `recordings list`. The export is an [ATIF](https://github.com/harbor-framework/harbor/blob/main/rfcs/0001-trajectory-format.md) v1.6 trajectory with the screens, trees, casts and videos beside it. Into a new or empty folder, it writes `trajectory.json`, `egress.jsonl` and the `images/`, `trees/`, `casts/` and `video/` folders. A trajectory recording adds `inputs/`.

The export exits 1 if a file is missing or changed, the recording doesn't match the audit trail, or the recording is still in progress.

Casts hold raw guest output. View them in asciinema's web player, not in Terminal.

## Recording storage

Recordings are in `~/Library/Application Support/OSMates/Recordings`. They're outside Time Machine and readable only by your account. Agents can't read them through OSMates, but programs running as you can, including an agent's shell.

| Limit | Value |
|---|---|
| Retention | 14 days |
| Screens and trees per recording | 1 GiB |
| Program output per recording | 512 MiB |
| Video per recording | 1 GiB |
| Network log per recording | 64 MiB |
| All recordings | 10 GiB, oldest removed first |
| Free space needed to write | 6 GiB |

A recording failure never stops the agent.
