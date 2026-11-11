from __future__ import annotations

import os
import sys

import openai
from windows_task import TASK, arguments, check, connect, windows_clone

from osmates.openai import OSMatesComputerDriver


def main() -> int:
    options = arguments("Run a Windows task through OpenAI's computer tool.", os.environ.get("OPENAI_MODEL"))
    osmates = connect(options)
    with windows_clone(osmates, options.source, options.keep) as machine:
        driver = OSMatesComputerDriver(machine, max_long_edge=1280)
        toolset = driver.toolset()
        try:
            response = toolset.run(
                openai.OpenAI(),
                {"model": options.model, "input": TASK},
                max_steps=60,
                before_action=driver.before_action,
            )
            print(response.output_text)
        finally:
            toolset.close()
            driver.release()
        return 0 if check(machine) else 1


if __name__ == "__main__":
    sys.exit(main())
