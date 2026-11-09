# Code with an agent in its own machine

Run Claude Code or Codex CLI in a Linux machine that only sees a copy of your project. You keep its work as a patch, and undo a whole session with one command.

## Open a project

```sh
cd ~/Projects/shop
osmates code .
```

The first time, OSMates makes a machine for the folder and names it after it, such as `shop-code`. It's a clone of the [template for agents](templates.md#the-template-for-agents) with 4 CPUs, 4 GiB of memory and a 32 GiB disk. It copies your folder into the machine, installs Claude Code, takes a snapshot and opens Claude Code in the copy. The first open takes a few minutes. Later opens take seconds.

When you quit Claude Code, you're back on your Mac. The machine keeps running, so the next `osmates code .` opens right away. Stop it with `osmates vm stop shop-code` when you're done for the day.

The machine is an ordinary library machine. It shows in the library, and `osmates ssh shop-code` opens a shell in it.

## What the machine sees

Your folder goes in as a [workspace](files.md#work-on-a-copy-of-a-repository): a copy in the account's home, such as `/home/you/shop`. It's never a shared folder, so nothing in the machine can read or change the rest of your Mac. Clipboard sharing is off too.

Your edits on the Mac after the first open don't reach the machine. The machine works on its copy, and its changes come back as a patch.

## What the machine reaches

The machine gets the agent sandbox's network allowlist from its first start: npm, PyPI and other package registries, the Debian archive, GitHub, and the Anthropic, OpenAI and Gemini APIs. It can't reach your Mac or your local network. `osmates code` says this each time it opens.

To allow another host, use `osmates vm egress`:

```sh
osmates vm egress shop-code --allow registry.example.com
```

See [Limit what a machine reaches](network.md#limit-what-a-machine-reaches).

## Sign in

The agent runs inside the machine, so it signs in there and keeps your key or sign-in there. Anything that runs in the machine can read it. OSMates can't keep it on your Mac yet.

With an API key, put it in the machine's `~/.profile`. The session reads it when it starts:

```sh
osmates ssh shop-code
echo 'export ANTHROPIC_API_KEY=<key>' >> ~/.profile
```

Use `OPENAI_API_KEY` for Codex CLI. The model APIs are on the allowlist, so nothing else is needed.

To sign in with a Claude or ChatGPT subscription instead, allow its sign-in hosts first. `osmates code` prints the command, such as:

```sh
osmates vm egress shop-code --allow claude.ai --allow platform.claude.com
```

Codex CLI needs `auth.openai.com` and `chatgpt.com`. In the machine, `codex login --device-auth` signs in with a code you enter in your Mac's browser, once device code sign-in is on in ChatGPT's security settings.

## Take the changes back

```sh
osmates workspace diff shop-code
```

You get a patch for `git apply` and a report beside it. Read the report before you apply the patch: it lists the changes that could run code on your Mac, such as Git hooks, `CLAUDE.md`, CI files and build scripts. Each patch holds every change since the first open, so you can take it whenever you like.

```sh
git apply shop-code-*.patch
```

## Undo a session

Each open takes a snapshot named after the agent, such as "Before Claude Code, 2026-11-10 09:14". To put the machine back to how it was when the latest session began:

```sh
osmates code --undo .
```

Everything the session changed goes: the copy of your project, and files it made elsewhere, such as in `/tmp` or the home folder. Packages it installed go too. A running machine restarts from the snapshot. Your Mac's files never changed, so they stay as they are.

The machine as it was before the undo is saved first as another snapshot, so you can go back with `osmates snapshot revert`. OSMates keeps the newest session snapshots, 5 unless you change the machine's snapshot settings.

If you signed in during that session, the undo signs you out too.

## Pick the agent or the machine

```sh
osmates code . --agent codex
osmates code . --vm agents
```

`--agent` takes `claude` or `codex`. Without it, `osmates code` opens the agent from the last session. OSMates installs each one from its vendor's npm package the first time you pick it.

`--vm` opens the folder in another Linux machine from your library, or makes a new one with that name. OSMates refuses a machine that holds another folder's workspace, a template and a temporary machine. A machine you name keeps its own network access and shared folders, and `osmates code` lists them.

Put options for the agent after `--`:

```sh
osmates code . -- --resume
```

## Use it from a script

```sh
osmates code . --json
```

With `--json`, OSMates prepares the machine and takes the snapshot, then prints the session as JSON instead of opening the agent. Open it with the `terminal` arguments:

```sh
osmates ssh shop-code -- <terminal arguments>
```

`osmates code --undo . --json` prints the revert.
