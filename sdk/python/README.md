# OSMates for Python

Drive OSMates machines from Python: list, create, clone, start, stop, snapshot, revert and delete them, run programs, take screenshots and send input. Optional parts plug OSMates into Anthropic's and OpenAI's computer-use tools, OSWorld and Harbor.

The core uses only the standard library and runs on Python 3.9 or later. The vendor parts need what their SDKs need.

## How it reaches OSMates

Each call runs `osmates agent call <tool> - --json`, the command line that [Let an agent use the command line](https://osmates.com/docs/agent-cli) gives programs that drive machines as an agent. The arguments go in on standard input as one JSON object. The result is the tool's structured content, the shapes [Write scripts](https://osmates.com/docs/api) and the schemas in [docs/reference](../../docs/reference/api.json) describe.

That makes your program an agent in OSMates:

- Its calls share one session, the session of your Python process.
- The person allows it on the Mac, in OSMates' question window. Profiles and permissions apply as for MCP.
- Its first change takes a snapshot, its sessions are recorded, and Take Control pauses it.

OSMates names the session after the first program above `osmates` that isn't part of macOS. Run the SDK from a Python you installed, such as Xcode's, Homebrew's or one from python.org. A Python that OSMates can't identify gets access for its current session only.

## Install

```sh
pip install ./sdk/python
pip install './sdk/python[anthropic]'
pip install './sdk/python[openai]'
pip install './sdk/python[harbor]'
```

The SDK finds `osmates` on your PATH, in `~/.local/bin` or in `/Applications/OSMates.app`. Pass `CommandLine("/path/to/osmates")` to `OSMates()` to use another copy.

## Use machines

```python
from osmates import OSMates

osmates = OSMates()
print([machine.name for machine in osmates.machines()])

web = osmates.create("web", template="base")
web.start(wait_for="agent")
result = web.exec(["uname", "-a"])
print(result.exit_code, result.stdout_text)

web.snapshot("clean")
shot = web.screenshot(format="png")
web.click(200, 150, frame_id=shot.frame_id)
web.type_text("hello", submit=True)
web.key("ctrl+s")
web.scroll(400, 300, dy=3)
web.revert("clean")
web.stop()
web.delete()
```

- `create(name, template=...)` clones a template. `create(name, image=..., **options)` runs `vm_create` with its options, such as `cpus` or `user_data`.
- `clone(source, name, ephemeral=True, bind_to_session=True)` makes a clone that goes away with your program.
- `run(argv, source=..., copy_in=[(host, guest)], copy_out=[(guest, host)])` runs one command in a throwaway clone.
- `exec(argv, timeout=None)` runs without a time limit as a background job and follows it. Output past the first 16 KiB is read from the job.
- `start_exec(argv, ...)` starts the program as a background job and returns at once. `result()` waits for it, and `cancel()` from another thread stops it.
- `call(tool, arguments)` runs any tool with its MCP arguments.

Coordinates are display pixels unless you pass `coordinate_space` and `screenshot_width`.

## Handle errors

A failed call raises `OSMatesError` with the error object's `code`, `kind`, `message` and `actions`. Common codes have their own class, such as `ApprovalRefusedError`, `NoSuchMachineError`, `MachineNotRunningError` and `FrameOutdatedError`. `ERROR_CODES` lists every documented code.

- `error.temporary` means the same call may work later.
- `error.wrong_input` means the arguments were wrong.
- A failed check, such as a resize the guest didn't take, raises `CheckFailedError` with the result in `error.result`.
- A wrong command line raises `CommandLineError`. A missing `osmates` raises `OSMatesNotFoundError`.

While OSMates waits for the person to answer a question, the SDK asks again with the same call, for up to 10 minutes. Nothing in the SDK answers a question.

## Computer use

Both drivers share `Computer`. It takes screenshots at a fixed size, 1280 pixels on the long edge by default, and sends the model's coordinates in that screenshot's pixels, with the screenshot's `frameId`. Each action goes through `input_actions` as the vendor named it. Text goes through `type_text`.

Before an action that changes the machine, `HostApproval` takes the machine's lease with `control_acquire`:

- It goes ahead when the person allowed the agent to change the machine.
- While the person has the machine (Take Control), it waits for them to hand it back, up to 10 minutes.
- It refuses when the person refused, another agent's session drives the machine, or OSMates' profile doesn't allow it.
- When the person hasn't allowed anything that changes the machine yet, it lets the action reach OSMates. OSMates then asks in its question window, and the action waits for the answer. Only the person allows it.

OSMates' error messages can quote the guest. The drivers give the model fixed phrases instead.

### Anthropic

Built against `anthropic==2.8.0`: `BetaAbstractComputerToolset20260801` in `anthropic.tools.computer` (`src/anthropic/lib/tools/_toolsets/_computer.py` and `computer-toolset.md` in that release). `OSMatesComputer` serves every member of `computer_toolset_20260801`. Its `confirm` is `HostApproval`.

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

`AsyncOSMatesComputer` does the same for `AsyncAnthropic`. Closing the toolset gives the lease back.

### OpenAI

Built against `openai==3.49.0`: `ComputerToolset` in `openai.lib.computer`. `OSMatesComputerDriver` is its `ComputerDriver`, and `before_action` is `HostApproval`. A refusal raises `ActionRefused` with the reason, which ends the run.

```python
import openai
from osmates.openai import OSMatesComputerDriver

driver = OSMatesComputerDriver("win")
response = driver.toolset().run(
    openai.OpenAI(),
    {"model": "<a model with the computer tool>", "input": "Open Notepad and type hello."},
    before_action=driver.before_action,
)
driver.release()
```

`wait` waits for the screen to stand still, up to 3 seconds. `AsyncOSMatesComputerDriver` works with `AsyncComputerToolset`.

## OSWorld

`osmates.osworld` has `OSMatesProvider` and `OSMatesVMManager`, built on `desktop_env/providers/base.py` of xlang-ai/OSWorld at commit `9466ba2c`. A machine's name is its `path_to_vm`.

OSWorld chooses providers by name in two places. Add OSMates to both in your checkout:

```python
# desktop_env/providers/__init__.py, in create_vm_manager_and_provider
elif provider_name == "osmates":
    from osmates.osworld import create_vm_manager_and_provider as osmates_provider
    return osmates_provider(region)

# desktop_env/desktop_env.py: add "osmates" to the set of providers that start clean
```

Then run `DesktopEnv(provider_name="osmates", os_type="Ubuntu", screen_size=(1920, 1080))`.

- Without `path_to_vm`, the manager clones `osworld-ubuntu`, `osworld-windows` or `osworld-macos` and deletes the clone when OSWorld stops it.
- The template must run OSWorld's server from `desktop_env/server` on port 5000. OSWorld reaches it at the guest's IPv4 address.
- The provider sets the exact screen size at 100% and checks it.
- Snapshots keep memory, so a revert resumes the machine. A clone the manager made saves `init_state` at its first start. A machine you name with `path_to_vm` needs that snapshot already.

On macOS the provider checks that System Integrity Protection is on, and that the template allowed OSMates Agent once, as [Let agents read the controls](https://osmates.com/docs/macos#let-agents-read-the-controls) says. Clones keep that permission. It never changes SIP.

## Harbor

`osmates.harbor:OSMatesEnvironment` is a Harbor environment, built against `harbor==0.25.0` from PyPI. Each trial runs in a clone that is deleted when Harbor stops the trial.

```sh
harbor run -t hello-world/hello-world -a oracle -e osmates.harbor:OSMatesEnvironment \
  --ek source=harbor-base --ek workdir=/app
```

- `source` is the machine or template to clone. Without it, the clone comes from the [template for agents](https://osmates.com/docs/templates#the-template-for-agents).
- A task with `environment/Dockerfile` needs a template that holds what the Dockerfile installs. Compose tasks aren't supported.
- `workdir=/app` is where commands run when the task names no folder, as the Dockerfile's `WORKDIR` would set.
- `keep=true` leaves the clones.
- A task without network gets a clone whose network is blocked.

Copies between the Mac and a clone ask the person each time, unless they allowed the folder. A clone gets the access the program has on its source. Before an unattended job, run one trial and answer OSMates' questions, then allow the Python that runs Harbor ahead, by the key `osmates agents list` shows for it:

```sh
osmates agents list
osmates agents allow <key> --new-machines --scope lifecycle --for 24h
osmates agents allow <key> --vm harbor-base --scope observe,lifecycle,exec_admin,guest_files,host_transfer \
  --folder "$PWD/jobs" --folder ~/.cache/harbor --for 24h
```

## Trajectories

`osmates.Trajectories` runs `osmates trajectory run` and `export`, the person's commands that collect an agent's attempts at one task in throwaway clones. It needs OSMates Pro.

```python
from osmates import Trajectories

run = Trajectories().run("ubuntu", "Make a folder named done", ["./agent.sh"], count=4, check="check.sh")
print(run.passed, run.failed, run.entries())
Trajectories().export([run.folder], to="dataset", outcomes=["passed"])
```

`run.complete` is false when a clone gave no entry or stayed. Entries stay in the folder the run wrote. See [Collect agent trajectories](https://osmates.com/docs/trajectories).

## Test

```sh
cd sdk/python
python3 -m unittest discover -s tests
```

The tests use `osmates.testing.FakeTransport`, so no machine starts. The Anthropic, OpenAI and Harbor tests run when those SDKs are installed at the pinned versions, and skip otherwise. `make test` runs them through `scripts/test/test-sdk-python.sh`.

## Examples

`examples/windows_anthropic.py` and `examples/windows_openai.py` clone a Windows machine, have the model write a file in Notepad, check the file with PowerShell and delete the clone.

```sh
cd sdk/python/examples
python3 windows_anthropic.py win-base
OPENAI_MODEL=<model> python3 windows_openai.py win-base
```
