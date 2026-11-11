from __future__ import annotations

import sys

import anthropic
from windows_task import TASK, arguments, check, connect, windows_clone

from osmates.anthropic import OSMatesComputer


def main() -> int:
    options = arguments("Run a Windows task through Anthropic's computer toolset.", "claude-opus-5-5")
    osmates = connect(options)
    with windows_clone(osmates, options.source, options.keep) as machine:
        with OSMatesComputer(machine, max_long_edge=1280) as desktop:
            runner = anthropic.Anthropic().beta.messages.tool_runner(
                model=options.model,
                max_tokens=16000,
                tools=[desktop],
                messages=[{"role": "user", "content": TASK}],
                betas=["server-side-fallback-2026-07-01"],
                fallbacks="default",
            )
            for message in runner:
                if message.stop_reason == "refusal":
                    print("The model declined the task.")
                    return 1
                for block in message.content:
                    if block.type == "text":
                        print(block.text)
        return 0 if check(machine) else 1


if __name__ == "__main__":
    sys.exit(main())
