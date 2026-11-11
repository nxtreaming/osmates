import Anthropic from '@anthropic-ai/sdk';
import { parseArgs } from 'node:util';

import { OSMatesComputer } from '../src/anthropic.ts';
import { OSMates } from '../src/index.ts';
import { fileHolds, withClone } from './clone.ts';

const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
        task: { type: 'string' },
        check: { type: 'string' },
        expect: { type: 'string' },
        model: { type: 'string', default: 'claude-opus-5-5' },
        keep: { type: 'boolean', default: false },
    },
});
const source = positionals[0];
const { task, check, expect, model, keep } = values;
if (source === undefined || task === undefined || (check === undefined) !== (expect === undefined)) {
    console.error(
        'Usage: node examples/anthropic-task.ts <machine or template> --task "<task>" ' +
            '[--check <file in the guest> --expect "<its text>"] [--model <model>] [--keep]',
    );
    process.exit(64);
}
const osmates = new OSMates({ onQuestion: () => console.error('OSMates is asking on the Mac. Answer it there.') });

const passed = await withClone(osmates, source, keep, async (machine) => {
    console.error(`Driving ${machine.name} with Claude.`);
    const desktop = new OSMatesComputer(machine);
    try {
        const message = await new Anthropic().beta.messages.toolRunner({
            model,
            max_tokens: 16000,
            thinking: { type: 'adaptive' },
            output_config: { effort: 'high' },
            betas: ['server-side-fallback-2026-07-01'],
            fallbacks: 'default',
            max_iterations: 80,
            tools: [desktop],
            messages: [{ role: 'user', content: task }],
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
    return check === undefined || expect === undefined ? true : fileHolds(machine, ['cat', check], expect);
});
process.exit(passed ? 0 : 1);
