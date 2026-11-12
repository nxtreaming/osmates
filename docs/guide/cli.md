# Use the command line

Run `osmates` in Terminal to create machines, run programs and drive the screen from a script. Every command and option is in the [Commands reference](https://osmates.com/docs/cli).

## Set up Terminal

1. [Add the command line](install.md#add-the-command-line).
2. Open a new Terminal window.
3. Run the commands below.

```sh
osmates --version
osmates --help
```

Add `--help` to any command to see its options. For an AI agent's shell, use [`osmates agent`](agents.md#let-an-agent-use-the-command-line).

## Create a machine

```sh
osmates vm images
osmates vm create dev
osmates vm list
```

`vm create` with no options makes a Linux machine from the default image. Commands take a machine's name or its identifier.

If a creation fails or your Mac restarts, it stays in `vm list`. Continue it with `osmates vm create dev --resume`. Delete it with `osmates vm delete dev`.

See [Create a machine](create-machine.md) for Windows and macOS files and options.

## Start a machine

```sh
osmates vm start dev
```

Add `--no-window` to start without a window. Screenshots and input still work. OSMates Free refuses a third running machine. Add `--queue` and the start waits for one to stop.

## Run a program

Put the program after `--`:

```sh
osmates vm exec dev -- uname -a
```

Control-C stops the program. The command exits with the program's status. See [Write scripts](api.md#read-the-exit-status).

## Run long work as a job

1. Start the program with `--detach`. It prints a job identifier.

```sh
osmates vm exec --detach dev -- make -C /srv
```

2. Follow the job. Replace `<job>` with the identifier.

```sh
osmates job status <job> --wait
osmates job output <job> --follow
```

To stop it, run `osmates job cancel <job>`. `osmates job list` shows all jobs. Finished jobs stay for an hour.

## Watch a machine

```sh
osmates vm events dev --follow
osmates vm logs dev --source console
osmates vm screenshot dev --output screen.png
osmates vm text dev
osmates vm wait dev --until stable
```

`vm text` reads the text on screen and returns a bounding box for each piece.

## Drive a machine

1. Take a screenshot with `osmates vm screenshot dev --output screen.png`. It prints a frame identifier.
2. Read the coordinates from the image. They count pixels from the top-left corner.
3. Click or type.

```sh
osmates vm click dev 250 150 --frame <frame>
osmates vm type dev "hello\n"
osmates vm key dev ctrl+c
```

The frame stops a click from landing after the display changed or the machine restarted. If the click is refused, take a new screenshot.

### Use controls by their references

Read a machine's controls, then act on one by its reference:

```sh
osmates vm elements win --mode interactive
osmates vm act win <reference> set-value "hello"
```

Wayland desktops return controls without positions.

## Recover from a failed command

An error lists commands that may fix it. For a failed machine, `osmates vm info <machine>` lists recovery steps.

To check an unfinished update, run `osmates status`. Then follow [Finish an update with machines running](install.md#finish-an-update-with-machines-running).

If the error names another app copy, run the command it gives. Retrying the same command fails.

## Find a task

| Task | Page |
|---|---|
| Change CPUs, memory or disk size (`vm set`, `vm resize`) | [Change settings](settings.md) |
| Insert or eject a disc | [Use a machine's window](window.md#insert-a-disc) |
| Import a machine | [Move a machine from another app](import-machine.md) |
| Export a disk, move a machine, change backups | [Manage disk space](storage.md) |
| Add or grant a token | [Keep tokens out of your machines](credentials.md) |
| Push or pull a template (`template push`, `template pull`) | [Share templates through a registry](registries.md) |
| Read the audit trail and recordings | [Review what an agent did](agent-history.md) |
| Serve MCP over HTTP, pair Macs | [Connect clients and other Macs](remote.md) |
| Read JSON and exit statuses | [Write scripts](api.md) |
| Run one script on several systems (`osmates matrix`) | [Run tests on several systems](matrix.md) |
| Run GitHub Actions or GitLab CI jobs (`osmates runner`) | [Run CI jobs in throwaway clones](ci-runners.md) |
| Collect diagnostics | [Report a problem](diagnostics.md) |
| See this Mac's edition (`osmates account`) | [Choose an edition](editions.md#see-your-edition) |
