import OpenAI from 'openai';

import { OSMates } from '../src/index.ts';
import { OSMatesComputerDriver } from '../src/openai.ts';
import { withClone } from './clone.ts';
import { TASK, check, windowsArguments } from './windows-task.ts';

const options = windowsArguments(
    'Usage: OPENAI_MODEL=<model> node examples/windows-openai.ts <windows machine or template> [--keep]',
    process.env['OPENAI_MODEL'],
);
const osmates = new OSMates({ onQuestion: () => console.error('OSMates is asking on the Mac. Answer it there.') });

const passed = await withClone(osmates, options.source, options.keep, async (machine) => {
    console.error(`Driving ${machine.name} with ${options.model}.`);
    const driver = new OSMatesComputerDriver(machine);
    const toolset = driver.toolset();
    try {
        // Without approveSafetyChecks a call with pending safety checks stops the run: nobody here can judge one.
        const response = await toolset.run(
            new OpenAI(),
            { model: options.model, input: TASK },
            { beforeAction: driver.beforeAction, maxSteps: 60 },
        );
        console.log(response.output_text);
    } finally {
        toolset.close();
        await driver.release();
    }
    return check(machine);
});
process.exit(passed ? 0 : 1);
