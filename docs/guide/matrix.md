# Run tests on several systems

Run one script in a throwaway copy of each machine you name, several at once, and get a report your CI server reads. You need OSMates Pro.

## Before you start

- Keep a machine or [template](templates.md) for each system you test, such as Windows, Ubuntu, Fedora and two macOS versions.
- Write a script for Linux and macOS. If you test on Windows, write a `.ps1`, `.cmd` or `.bat` script for it too.

## Run the matrix

Run:

```sh
osmates matrix win11 ubuntu fedora macos-26 macos-15 --script test.sh --script test.ps1
```

Each machine gets a clone. The script for its system is copied in and runs there. Then the clone is deleted, also when the script fails.

A line shows each machine as it starts, moves on to the next step and ends. The command exits 0 when every script exited 0, and 1 otherwise.

The script runs as root, or LocalSystem on Windows. To run it as the account at the screen, add `--desktop`.

## Copy files in and out

```sh
osmates matrix ubuntu fedora --script test.sh --copy-in ./src --copy-out /tmp/results.xml
```

`--copy-in ./src` puts the folder beside the script. That's `/tmp/` on Linux and macOS, and `C:\Users\Public\` on Windows. The script runs in that folder. To put a copy elsewhere, add the guest path: `--copy-in ./src:/opt/src`.

`--copy-out` copies a file or folder out of each clone after the script, also when the script fails. A path without a folder, such as `results.xml`, is read beside the script.

## What the matrix writes

The matrix writes a new folder, `matrix-<date>-<time>`, in the current folder. To name another, add `--to <folder>`.

| File | What it holds |
|---|---|
| `junit.xml` | A test suite for each machine and a test case for each step |
| `<machine>/stdout.txt` and `<machine>/stderr.txt` | The script's whole output |
| `<machine>/artifacts/` | The files `--copy-out` copied |

Point your CI server's JUnit report at `junit.xml`. The script's test case holds the last MiB of its output.

A step that couldn't finish, such as a clone that didn't start, is an error. The steps after it are skipped.

To read the results from a program of your own, add `--json`. The [command reference](https://osmates.com/docs/cli/matrix) lists every option.

## How many run at once

- Two macOS machines run at a time. A third waits for one to end.
- Each clone takes its machine's memory. The matrix keeps 4 GiB for your Mac and counts the machines that already run.
- The first clone always starts, whatever its size.
- To run fewer at once, add `--parallel 2`.

## Stop a matrix

Press Control-C. Each clone is deleted before the command ends, and machines that haven't started don't start. The report is still written, and the command exits 130.
