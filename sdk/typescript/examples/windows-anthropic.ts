import Anthropic from '@anthropic-ai/sdk';

import { OSMatesComputer } from '../src/anthropic.ts';
import { OSMates } from '../src/index.ts';
import { withClone } from './clone.ts';
import { TASK, check, windowsArguments } from './windows-task.ts';

const options = windowsArguments(
    'Usage: node examples/windows-anthropic.ts <windows machine or template> [--model <model>] [--keep]',
    'claude-opus-5-5',
);
const osmates = new OSMates({ onQuestion: () => console.error('OSMates is asking on the Mac. Answer it there.') });

const passed = await withClone(osmates, options.source, options.keep, async (machine) => {
    console.error(`Driving ${machine.name} with Claude.`);
    const desktop = new OSMatesComputer(machine);
    try {
        const message = await new Anthropic().beta.messages.toolRunner({
            model: options.model,
            max_tokens: 16000,
            thinking: { type: 'adaptive' },
            output_config: { effort: 'high' },
            betas: ['server-side-fallback-2026-07-01'],
            fallbacks: 'default',
            max_iterations: 80,
            tools: [desktop],
            messages: [{ role: 'user', content: TASK }],
        });
        if (message.stop_reason === 'refusal') {
            console.log('The model declined the task.');
            return false;
        }
        for (const block of message.content) {
            if (block.type === 'text') console.log(block.text);
        }
    } finally {
        await desktop.close();
    }
    return check(machine);
});
process.exit(passed ? 0 : 1);
