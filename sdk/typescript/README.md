# OSMates for TypeScript

Drive OSMates machines from Node: list, create, clone, start, stop, snapshot, revert and delete them, run programs, take screenshots and send input. Optional parts plug OSMates into Anthropic's and OpenAI's computer-use tools.

The core has no dependencies and runs on Node 22.18 or later. The vendor parts need their SDKs at the versions below.

## How it reaches OSMates

Each call runs `osmates agent call <tool> - --json`, the command line that [Connect an agent](../../docs/guide/agents.md#let-an-agent-use-the-command-line) gives programs that drive machines as an agent. The arguments go in on standard input as one JSON object. The result is the tool's structured content, the shapes [Write scripts](../../docs/guide/api.md) and the schemas in [docs/reference](../../docs/reference/api.json) describe.

That makes your program an agent in OSMates:

- Its calls share one session, the session of your Node process.
- The person allows it on the Mac, in OSMates' question window. Profiles and permissions apply as for MCP.
- Its first change takes a snapshot, its sessions are recorded, and Take Control pauses it.

OSMates names the session after the first program above `osmates` that isn't part of macOS, here `node`. A `node` that OSMates can't identify gets access for its current session only.

## Install

```sh
npm install @osmates/sdk
npm install @osmates/sdk @anthropic-ai/sdk@1.8.0
npm install @osmates/sdk openai@7.55.0
```

The SDK finds `osmates` on your PATH, in `~/.local/bin` or in `/Applications/OSMates.app`. Pass `new OSMates({ executable: '/path/to/osmates' })` to use another copy.

## Use machines

```ts
import { OSMates } from '@osmates/sdk';

const osmates = new OSMates();
console.log((await osmates.machines()).map((machine) => machine.name));

const web = await osmates.create('web', { template: 'base' });
await web.start({ waitFor: 'agent' });
const result = await web.exec(['uname', '-a']);
console.log(result.exitCode, result.stdoutText);

await web.snapshot('clean');
const shot = await web.screenshot({ format: 'png' });
await web.click(200, 150, { frameId: shot.frameId });
await web.typeText('hello', { submit: true });
await web.key('ctrl+s');
await web.scroll(400, 300, { dy: 3 });
await web.revert('clean');
await web.stop();
await web.delete();
```

- `create(name, { template })` clones a template. `create(name, { image, options })` runs `vm_create` with its arguments, such as `cpus` or `user_data`.
- `clone(source, name, { ephemeral: true, bindToSession: true })` makes a clone that goes away with your program.
- `run(argv, { source, copyIn: [[host, guest]], copyOut: [[guest, host]] })` runs one command in a throwaway clone.
- `exec(argv, { timeout: null })` runs without a time limit as a background job and follows it. Output past the first 16 KiB is read from the job.
- `call(tool, args)` runs any tool with its MCP arguments.
- Every method takes `signal`. Aborting interrupts the command, and a job it follows is cancelled.

Coordinates are display pixels unless you pass `coordinateSpace` and `screenshotWidth`.

## Handle errors

A failed call throws `OSMatesError` with the error object's `code`, `kind`, `message` and `actions`. Common codes have their own class, such as `ApprovalRefusedError`, `NoSuchMachineError`, `MachineNotRunningError` and `FrameOutdatedError`. `ERROR_CODES` lists every documented code.

- `error.temporary` means the same call may work later.
- `error.wrongInput` means the arguments were wrong.
- A failed check, such as a resize the guest didn't take, throws `CheckFailedError` with the result in `error.result`.
- A wrong command line throws `CommandLineError`. A missing `osmates` throws `OSMatesNotFoundError`.

While OSMates waits for the person to answer a question, the SDK asks again with the same call, for up to 10 minutes. `onQuestion` tells you each time. Nothing in the SDK answers a question.

## Computer use

Both drivers share `Computer`. It takes screenshots at a fixed size, 1280 pixels on the long edge by default, and sends the model's coordinates in that screenshot's pixels, with the screenshot's `frameId`. Each action goes through `input_actions` as the vendor named it. Text goes through `type_text`.

The vendor's approval hook is OSMates' approval. OSMates approves a call by receiving it, so the hook sends the action to OSMates:

- When the person allowed the agent to use the machine, OSMates runs the action and the hook allows it.
- When they haven't yet, OSMates asks in its question window. The hook waits for the answer, up to 10 minutes.
- When the person refuses, or the agent's profile doesn't allow it, nothing runs and the hook refuses.
- The driver's method then returns what OSMates did, without sending the action again.

OSMates' error messages can quote the guest. The drivers give the model fixed phrases instead.

### Anthropic

Built against `@anthropic-ai/sdk@1.8.0`: `BetaAbstractComputerToolset20260801` in `@anthropic-ai/sdk/helpers/beta/toolsets` (`src/helpers/beta/toolsets/computer.ts` in that release). `OSMatesComputer` serves every member of `computer_toolset_20260801`. Its `confirm` is OSMates' approval. A `confirm` you pass runs first, and anything but `true` declines the call without reaching OSMates.

```ts
import Anthropic from '@anthropic-ai/sdk';
import { OSMatesComputer } from '@osmates/sdk/anthropic';

const desktop = new OSMatesComputer('win');
try {
    const message = await new Anthropic().beta.messages.toolRunner({
        model: 'claude-opus-5-5',
        max_tokens: 16000,
        tools: [desktop],
        messages: [{ role: 'user', content: 'Open Notepad and type hello.' }],
    });
    console.log(message.content);
} finally {
    await desktop.close();
}
```

Closing the toolset gives the lease back.

### OpenAI

Built against `openai@7.55.0`: `ComputerToolset` and `ComputerDriver` in `openai` (`src/helpers/computer.ts` in that release). `OSMatesComputerDriver` is its `ComputerDriver`, and `beforeAction` is OSMates' approval. A refusal throws `ActionRefused` with the reason, which ends the run.

```ts
import OpenAI from 'openai';
import { OSMatesComputerDriver } from '@osmates/sdk/openai';

const driver = new OSMatesComputerDriver('win');
try {
    const response = await driver
        .toolset()
        .run(
            new OpenAI(),
            { model: '<a model with the computer tool>', input: 'Open Notepad and type hello.' },
            { beforeAction: driver.beforeAction },
        );
    console.log(response.output_text);
} finally {
    await driver.release();
}
```

`wait` waits for the screen to stand still, up to 3 seconds. A call with pending safety checks stops unless you pass `approveSafetyChecks`: OSMates' question window shows only OSMates' own words.

## Test

```sh
cd sdk/typescript
npm ci
npm run typecheck
npm test
npm run lint
```

The tests use `FakeTransport` from `@osmates/sdk/testing`, and a stand-in `osmates` script for the command line, so no machine starts. `npm run build` writes `dist`.

## Examples

`examples/windows-anthropic.ts` and `examples/windows-openai.ts` clone a Windows machine, have the model write a file in Notepad, check the file with PowerShell and delete the clone. `examples/anthropic-task.ts` runs any task in a clone and can check a file it wrote.

```sh
cd sdk/typescript
node examples/windows-anthropic.ts win-base
OPENAI_MODEL=<model> node examples/windows-openai.ts win-base
node examples/anthropic-task.ts debian-desktop --task "<task>" --check /tmp/osmates-example.txt --expect "Hello from OSMates"
```
