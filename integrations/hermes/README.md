# OSMates for Hermes Agent

A terminal backend for [Hermes Agent](https://github.com/NousResearch/hermes-agent). Each task runs its terminal, file and code tools in a new clone of an OSMates machine on your Mac. The clone is deleted when the task ends, also when the task fails or you stop it.

Built against Hermes Agent v0.23.1: `TerminalEnvironmentProvider` in `agent/terminal_env_provider.py`, `BaseEnvironment` in `tools/environments/base.py` and `website/docs/developer-guide/terminal-environment-plugin.md` of that release. It runs on [the Python SDK](../../sdk/python).

## Install

You need Hermes Agent 0.23.1 or later, and OSMates with **osmates in Terminal** turned on in **OSMates > Settings… > Command Line**. See [Add the command line](https://osmates.com/docs/install#add-the-command-line).

Hermes installs a plugin's Python packages itself, from the package index it uses. The SDK isn't on PyPI yet, so build it from this checkout and let Hermes find it there:

```sh
python3 -m pip wheel --no-deps -w ~/.cache/osmates-wheels ./sdk/python
UV_FIND_LINKS=~/.cache/osmates-wheels hermes plugins install "file://$PWD#integrations/hermes" --enable --yes-deps
```

Keep the folder. Set `UV_FIND_LINKS` the same way for `hermes update` and `hermes plugins update`.

## Set it up

```sh
hermes config set terminal.backend osmates
hermes config set terminal.container_persistent false
hermes config set plugins.entries.osmates.settings.machine debian
```

`terminal.container_persistent false` gives each task a sandbox of its own. With `true`, Hermes keeps one sandbox for a whole session, and the backend refuses to run.

The settings are under `plugins.entries.osmates.settings`, also in the Desktop app's plugin settings:

| Setting | What it does |
|---|---|
| `machine` | The machine or template each task clones. Empty clones the [template for agents](https://osmates.com/docs/templates#the-template-for-agents). |
| `snapshot` | A snapshot of that machine to clone instead of its current state. |
| `user` | The guest account commands run as. Empty runs them as root. |
| `sandbox` | `true` makes each clone an [agent sandbox](https://osmates.com/docs/agent-sandbox): no shares, network access never open. Needs OSMates Pro. |

A batch run that gives each prompt its own image names the machine that prompt clones.

`hermes doctor` shows whether the command line is found, which machine tasks clone and whether `container_persistent` is off.

## What a task gets

A task is one turn: one `hermes chat -q` run, one message in a chat, one cron job run. Subagents from `delegate_task` share their parent's clone.

- The clone is ephemeral and stops when the Hermes process ends.
- It starts without a window. Hermes runs its first command once the guest agent answers.
- Commands start in the account's home folder, and Hermes keeps the folder and exported variables between commands.
- Hermes runs commands with `bash`, so the guest needs it. Linux and macOS have it.
- The clone keeps its source's processor, memory and network access. Hermes' `container_cpu`, `container_memory` and `container_disk` don't apply.
- Hermes' skills and credential files stay on the Mac. To give a clone a key, [grant it a credential](https://osmates.com/docs/credentials).

Hermes also reads the guest's system for its first prompt. It makes a clone for that, runs `uname` and deletes it.

## When the clone goes

- **The task ends.** Hermes tears down the task's environment. The backend turns the clone off, which deletes it, and waits until OSMates no longer lists it.
- **The task fails or you stop it.** Hermes ends the turn the same way.
- **The clone doesn't start.** It's deleted before Hermes sees the error.
- **A command times out or you interrupt it.** Its job is cancelled. The clone stays for the rest of the task.
- **Hermes exits.** Its exit cleanup deletes the clones still open. If Hermes is killed, OSMates stops each clone when the Hermes process ends, and a stopped ephemeral clone is deleted.

If OSMates can't delete a clone, Hermes' log names it with `osmates vm delete <name>`.

## Dangerous commands

Hermes asks before a dangerous command exactly as it does with the local backend. The backend doesn't mark its clones as disposable enough to skip the question.

In `hermes chat -q` nobody can answer, so `approvals.single_query_mode` decides, as it does locally. It blocks the command by default.

## Allow Hermes ahead

OSMates asks on the Mac the first time Hermes clones a machine and runs a command in it. Hermes shows up as the Python it runs on. Before an unattended run, allow that Python by the key `osmates agents list` shows for it:

```sh
osmates agents list
osmates agents allow <key> --new-machines --scope lifecycle --for 24h
osmates agents allow <key> --vm debian --scope observe,lifecycle,exec_admin --for 24h
```

A clone gets the access Hermes has on its source.

## Test

```sh
cd integrations/hermes
python3 -m unittest discover -s tests
```

The tests use the SDK's `FakeTransport`, so no machine starts. Some run each command on this Mac's own shell instead of a guest.

The provider and environment tests need Hermes Agent's code. They skip without it. To run them, point `HERMES_AGENT_REPO` at a v0.23.1 checkout and use a Python that has Hermes' packages, such as Hermes' own:

```sh
HERMES_AGENT_REPO=~/src/hermes-agent <hermes python> -m unittest discover -s tests
```
