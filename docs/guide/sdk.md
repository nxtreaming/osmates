# Drive machines from Python or TypeScript

Create, run and drive machines from your own program, or give a model a machine's desktop through Anthropic's or OpenAI's computer-use tool.

## Before you start

- [Add the command line](install.md#add-the-command-line). The SDKs run `osmates` for each call.
- Install Python 3.9 or later, or Node 22.18 or later.
- Get a copy of the OSMates repository. The SDKs are in its `sdk/python` and `sdk/typescript` folders.

## Install an SDK

### Python

From the repository's folder:

```sh
pip install ./sdk/python
pip install './sdk/python[anthropic]'
pip install './sdk/python[openai]'
```

The core needs only Python's standard library. Each extra adds the vendor SDK its driver was built for.

### TypeScript

Pack the SDK from the repository's folder:

```sh
cd sdk/typescript
npm ci
npm pack
```

Then install the package in your project:

```sh
npm install <repository>/sdk/typescript/osmates-sdk-0.1.0.tgz
```

For a driver, also install `@anthropic-ai/sdk@1.8.0` or `openai@7.55.0`.

## Run a command in a clone

In Python:

```python
from osmates import OSMates

client = OSMates()
result = client.run(["uname", "-a"], source="dev")
print(result.exit_code, result.stdout_text)
```

In TypeScript:

```ts
import { OSMates } from '@osmates/sdk';

const client = new OSMates();
const result = await client.run(['uname', '-a'], { source: 'dev' });
console.log(result.exitCode, result.stdoutText);
```

This clones `dev`, runs the command and deletes the clone, as [`osmates run`](clone.md#run-one-command-in-a-temporary-clone) does.

The SDKs also create, start, stop, snapshot and delete machines, take screenshots and send input. Each README lists the methods: [Python](../../sdk/python/README.md) and [TypeScript](../../sdk/typescript/README.md).

## Allow your program

Your program is an agent to OSMates. It goes through [`osmates agent`](agents.md#let-an-agent-use-the-command-line), with the same profiles and permissions as MCP.

1. Run your program.
2. When the question window opens on your Mac, click **Allow**.

While the question waits, the SDK repeats the call for up to 10 minutes. Nothing in the SDK answers for you.

The question names the Python or Node program that runs the SDK. Use a Python you installed, such as Homebrew's or one from python.org. A program OSMates can't identify gets access for its current session only.

The first change takes a snapshot, and **Take Control** pauses your program, as for any [agent](agent-control.md#take-control).

For a job that runs while you're away, [give access before the agent asks](agent-access.md#give-access-before-the-agent-asks).

## Give a model a machine's desktop

Each driver connects a machine to a vendor's computer-use tool:

| SDK | Anthropic | OpenAI |
|---|---|---|
| Python | `OSMatesComputer` in `osmates.anthropic` | `OSMatesComputerDriver` in `osmates.openai` |
| TypeScript | `OSMatesComputer` in `@osmates/sdk/anthropic` | `OSMatesComputerDriver` in `@osmates/sdk/openai` |

In Python, with Anthropic's SDK:

```python
import anthropic
from osmates.anthropic import OSMatesComputer

with OSMatesComputer("win") as desktop:
    runner = anthropic.Anthropic().beta.messages.tool_runner(
        model="claude-opus-5-5",
        max_tokens=16000,
        tools=[desktop],
        messages=[{"role": "user", "content": "Open Notepad and type hello."}],
    )
    for message in runner:
        print(message.content)
```

The model sees screenshots 1280 pixels on the long edge. Its clicks land on that screenshot's pixels.

Before an action that changes the machine, the driver asks OSMates. If you haven't allowed the program yet, the question window opens and the action waits. If you refuse, the action doesn't run.

Close the driver when the task ends, or end your program. Until then, other agents can't drive the machine.

## Run benchmarks

The Python SDK has a provider for OSWorld and an environment for Harbor. By default, each task runs in a clone that's deleted afterwards. The [Python SDK's README](../../sdk/python/README.md) has the setup.

## Limits

- The SDKs drive the machines of the Mac they run on.
- Harbor's Compose tasks aren't supported.
