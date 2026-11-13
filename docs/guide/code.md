# Code with an agent in its own machine

Run Claude Code or Codex CLI in a Linux machine that sees only a copy of your project. You take its work back as a patch and can undo a whole session.

## Open a project

```sh
cd ~/Projects/shop
osmates code .
```

The first time, this creates a machine named after the folder, such as `shop-code`. It copies your folder in, grants it your API key's [credential](#keep-your-api-key-on-your-mac) if you have one, installs Claude Code, takes a snapshot and opens Claude Code in the copy. That takes a few minutes. Later opens take seconds.

When you quit Claude Code, you're back on your Mac. The machine keeps running. Stop it with `osmates vm stop shop-code`.

The machine is a clone of the [template for agents](templates.md#the-template-for-agents). It shows in the library, and `osmates ssh shop-code` opens a shell in it.

## What the machine sees and reaches

Your folder goes in as a [workspace](files.md#work-on-a-copy-of-a-repository), a copy in the account's home. It's not a shared folder, so nothing in the machine can read or change the rest of your Mac. Clipboard sharing is off.

Edits you make on the Mac after the first open don't reach the machine.

The network allowlist is the [agent sandbox's](agent-sandbox.md#network-access): package registries such as npm and PyPI, the Debian archive, GitHub, and the Anthropic, OpenAI and Gemini APIs. The machine can't reach your Mac or local network.

Claude Code also needs `platform.claude.com` when it first starts, even with an API key. `osmates code` allows it.

To allow another host:

```sh
osmates vm egress shop-code --allow registry.example.com
```

## Keep your API key on your Mac

Add your API key once as a [credential](credentials.md). OSMates asks for it and keeps it in your Keychain. This needs [OSMates Pro](editions.md#what-pro-adds).

```sh
osmates credential add anthropic --host api.anthropic.com --header x-api-key --variable ANTHROPIC_API_KEY
```

For Codex CLI:

```sh
osmates credential add openai --host api.openai.com --header Authorization --prefix "Bearer " --variable OPENAI_API_KEY
```

Each `osmates code` then grants it to the machine for 24 hours. The agent gets a placeholder in `ANTHROPIC_API_KEY`. The first time, Claude Code asks whether to use the key it found. Say yes: it's the placeholder.

The key never enters the machine. While the grant lasts, anything there can use it, but only with Anthropic's API.

- If the machine's network access doesn't allow the API's host, `osmates code` allows it.
- A grant you made for another time, such as `--until-stop`, stays as it is.
- Delete any key you put in the machine's `~/.profile` before.

To end the grant early:

```sh
osmates credential revoke anthropic shop-code
```

The next `osmates code` grants it again, unless you run `osmates credential remove anthropic`.

## Sign in without a credential

Without a credential, the agent signs in inside the machine, and anything running there can read the key or sign-in.

With an API key, add it to the machine's `~/.profile`:

```sh
osmates ssh shop-code
echo 'export ANTHROPIC_API_KEY=<key>' >> ~/.profile
```

Use `OPENAI_API_KEY` for Codex CLI.

To sign in with a Claude or ChatGPT subscription, allow its sign-in hosts first. `osmates code` prints the command:

```sh
osmates vm egress shop-code --allow claude.ai
```

Codex CLI needs `auth.openai.com` and `chatgpt.com`. Then run `codex login --device-auth` in the machine and enter the code in your Mac's browser. Turn on device code sign-in in ChatGPT's security settings first.

## Take the changes back

```sh
osmates workspace diff shop-code
git apply shop-code-*.patch
```

The first command writes a patch and a report. Read the report before you apply the patch. It lists changes that could run code on your Mac, such as Git hooks, `CLAUDE.md`, CI files and build scripts.

Each patch holds every change since the first open.

## Undo a session

Each open takes a snapshot named for the agent, such as "Before Claude Code, 2026-11-10 09:14". To go back to the start of the latest session:

```sh
osmates code --undo .
```

This removes everything the session changed in the machine: your project copy, files it made elsewhere and packages it installed. A running machine restarts from the snapshot. If you signed in during that session, you're signed out. A granted credential stays granted. Files on your Mac are untouched.

The state before the undo is saved as another snapshot. Go back to it with `osmates snapshot revert`. The newest 5 session snapshots are kept.

## Pick the agent or the machine

```sh
osmates code . --agent codex
osmates code . --vm agents
```

`--agent` takes `claude` or `codex`. Without it, `osmates code` opens the agent from the last session. The first time you pick one, it's installed from its npm package.

`--vm` uses another Linux machine from your library, or creates one with that name. A machine that holds another folder's workspace, a template or a temporary machine is refused. A machine you name keeps its own network access and shared folders.

Pass options to the agent after `--`:

```sh
osmates code . -- --resume
```

## Script it

```sh
osmates code . --json
```

This prepares the machine and takes the snapshot, then prints the session as JSON instead of opening the agent. Open it with the `terminal` arguments from the JSON:

```sh
osmates ssh shop-code -- <terminal arguments>
```

`osmates code --undo . --json` prints the revert.
