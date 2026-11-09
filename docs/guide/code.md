# Code with an agent in its own machine

Run Claude Code or Codex CLI in a Linux machine that only sees a copy of your project. You keep its work as a patch, and undo a whole session with one command.

## Open a project

```sh
cd ~/Projects/shop
osmates code .
```

The first time, OSMates makes a machine for the folder and names it after it, such as `shop-code`. It's a clone of the [template for agents](templates.md#the-template-for-agents) with 4 CPUs, 4 GiB of memory and a 32 GiB disk. It copies your folder into the machine and grants it your API key's [credential](#keep-your-api-key-on-your-mac), if you have one. Then it installs Claude Code, takes a snapshot and opens Claude Code in the copy. The first open takes a few minutes. Later opens take seconds.

When you quit Claude Code, you're back on your Mac. The machine keeps running, so the next `osmates code .` opens right away. Stop it with `osmates vm stop shop-code` when you're done for the day.

It's an ordinary library machine. `osmates ssh shop-code` opens a shell in it.

## What the machine sees

Your folder goes in as a [workspace](files.md#work-on-a-copy-of-a-repository): a copy in the account's home, such as `/home/you/shop`. It's never a shared folder, so nothing in the machine can read or change the rest of your Mac. Clipboard sharing is off too.

Your edits on the Mac after the first open don't reach the machine. The machine works on its copy, and its changes come back as a patch.

## What the machine reaches

The machine gets the agent sandbox's network allowlist from its first start: npm, PyPI and other package registries, the Debian archive, GitHub, and the Anthropic, OpenAI and Gemini APIs. It can't reach your Mac or your local network.

To allow another host, use `osmates vm egress`:

```sh
osmates vm egress shop-code --allow registry.example.com
```

See [Limit what a machine reaches](network.md#limit-what-a-machine-reaches).

## Keep your API key on your Mac

Add your API key once as a [credential](credentials.md). OSMates asks for it and keeps it in your Mac's Keychain:

```sh
osmates credential add anthropic --host api.anthropic.com --header x-api-key --variable ANTHROPIC_API_KEY
```

For Codex CLI:

```sh
osmates credential add openai --host api.openai.com --header Authorization --prefix "Bearer " --variable OPENAI_API_KEY
```

Each `osmates code` then grants it to the machine for 24 hours. Claude Code gets a placeholder in `ANTHROPIC_API_KEY`. OSMates swaps in your key on the way to `api.anthropic.com`. The first time, Claude Code asks whether to use the key it found. Say yes: it's the placeholder.

The key never enters the machine. While the grant lasts, anything there can use it, but only with Anthropic's API.

If the machine's network access doesn't allow the API's host, `osmates code` allows it. If it can't grant the credential, it says why.

If you grant it yourself for another time, such as with `--until-stop`, `osmates code` leaves that grant as it is.

To end the grant early:

```sh
osmates credential revoke anthropic shop-code
```

The next `osmates code` grants it again, unless you run `osmates credential remove anthropic`.

Delete any key you put in the machine's `~/.profile` before.

## Sign in without a credential

Without a credential, your key or sign-in stays in the machine, where anything can read it.

Put an API key in the machine's `~/.profile`. The session reads it at start:

```sh
osmates ssh shop-code
echo 'export ANTHROPIC_API_KEY=<key>' >> ~/.profile
```

Use `OPENAI_API_KEY` for Codex CLI.

For a Claude or ChatGPT subscription, allow its sign-in hosts first. `osmates code` prints the command, such as:

```sh
osmates vm egress shop-code --allow claude.ai --allow platform.claude.com
```

Codex CLI needs `auth.openai.com` and `chatgpt.com`. In the machine, `codex login --device-auth` signs in with a code you enter in your Mac's browser. Turn on device code sign-in in ChatGPT's security settings first.

## Take the changes back

```sh
osmates workspace diff shop-code
```

You get a patch for `git apply` and a report beside it. Read the report before you apply the patch: it lists the changes that could run code on your Mac, such as Git hooks, `CLAUDE.md`, CI files and build scripts. Each patch holds every change since the first open.

```sh
git apply shop-code-*.patch
```

## Undo a session

Each open takes a snapshot named after the agent, such as "Before Claude Code, 2026-11-10 09:14". To put the machine back to how it was when the latest session began:

```sh
osmates code --undo .
```

Everything the session changed goes: the copy of your project, and files it made elsewhere, such as in `/tmp` or the home folder. Packages it installed go too. A running machine restarts from the snapshot. Your Mac's files stay as they are.

The undo first saves the machine as another snapshot, so `osmates snapshot revert` can go back. OSMates keeps the 5 newest session snapshots unless you change the machine's snapshot settings.

If you signed in during that session, the undo signs you out too. A granted credential stays granted.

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
