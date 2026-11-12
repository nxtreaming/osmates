import assert from 'node:assert/strict';
import { access, chmod, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';

import {
    ApprovalPendingError,
    CheckFailedError,
    CommandLine,
    CommandLineError,
    InterruptedCallError,
    MachineNotRunningError,
    OSMatesNotFoundError,
    ProtocolError,
} from '../src/index.ts';

// A stand-in for osmates: it records its arguments and standard input, then answers as the scenario file says.
const fake = `#!${process.execPath}
const { readFileSync, writeFileSync } = require('node:fs');
const { join } = require('node:path');
const folder = __dirname;
const scenario = JSON.parse(readFileSync(join(folder, 'scenario.json'), 'utf8'));
let input = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (chunk) => { input += chunk; });
process.stdin.on('end', () => {
  writeFileSync(join(folder, 'received.json'), JSON.stringify({ argv: process.argv.slice(2), input }));
  if (scenario.hang) { setInterval(() => {}, 1000); return; }
  for (const [name, bytes] of Object.entries(scenario.images ?? {})) {
    const path = join(folder, name);
    writeFileSync(path, Buffer.from(bytes));
    process.stderr.write('image: ' + path + '\\n');
  }
  process.stdout.write(scenario.stdout ?? '');
  process.stderr.write(scenario.stderr ?? '');
  process.exit(scenario.status ?? 0);
});
`;

let folder = '';
let transport: CommandLine;

async function scenario(value: object): Promise<void> {
    await writeFile(join(folder, 'scenario.json'), JSON.stringify(value));
}

async function received(): Promise<{ argv: string[]; input: string }> {
    return JSON.parse(await readFile(join(folder, 'received.json'), 'utf8'));
}

const errorLine = (error: object, extra: object = {}): string => JSON.stringify({ error, ...extra }) + '\n';

describe('the osmates agent call command', () => {
    before(async () => {
        folder = await mkdtemp(join(tmpdir(), 'osmates-sdk-'));
        const executable = join(folder, 'osmates.cjs');
        await writeFile(executable, fake);
        await chmod(executable, 0o755);
        transport = new CommandLine({ executable });
    });

    after(async () => {
        await rm(folder, { recursive: true, force: true });
    });

    test('sends the arguments on standard input and reads the JSON and the images', async () => {
        await scenario({
            stdout: '{"displayHeight":800,"displayWidth":1280,"format":"png","frameId":"f1","height":800,"scale":1,"width":1280}\n',
            images: { '1-1.png': [1, 2, 3], '1-2.jpg': [4] },
        });
        const answer = await transport.call('screen_capture', { vm: 'dev', format: 'png' });
        assert.deepEqual(await received(), {
            argv: ['agent', 'call', 'screen_capture', '-', '--json'],
            input: '{"vm":"dev","format":"png"}',
        });
        assert.equal(answer.content['frameId'], 'f1');
        assert.deepEqual(
            answer.images.map((image) => [image.mediaType, [...image.data]]),
            [
                ['image/png', [1, 2, 3]],
                ['image/jpeg', [4]],
            ],
        );
        // The images were read, so their files go.
        await assert.rejects(access(join(folder, '1-1.png')));
    });

    test('keeps the image files when asked', async () => {
        await scenario({ stdout: '{"width":1}\n', images: { '2-1.png': [9] } });
        await new CommandLine({ executable: join(folder, 'osmates.cjs'), keepImages: true }).call('screen_capture', {});
        await access(join(folder, '2-1.png'));
    });

    test("a failure throws the class of its code with osmates' words", async () => {
        await scenario({
            status: 1,
            stderr: errorLine({
                code: 'machineNotRunning',
                kind: 'failed',
                message: 'dev is not running.',
                actions: [{ purpose: 'Start it', destructive: false, calls: [], needs: [] }],
            }),
        });
        const error = await transport.call('vm_exec', { vm: 'dev', argv: ['true'] }).catch((thrown: unknown) => thrown);
        assert.ok(error instanceof MachineNotRunningError);
        assert.equal(error.message, 'dev is not running.');
        assert.equal(error.tool, 'vm_exec');
        assert.equal(error.exitStatus, 1);
        assert.equal(error.actions[0]?.purpose, 'Start it');
    });

    test('an open question is temporary, with the job a failure names', async () => {
        await scenario({
            status: 75,
            stderr:
                'osmates: a note\n' +
                errorLine(
                    { code: 'approvalPending', kind: 'temporary', message: 'Asking.', actions: [] },
                    { job: 'job-1' },
                ),
        });
        const error = await transport.call('vm_push', {}).catch((thrown: unknown) => thrown);
        assert.ok(error instanceof ApprovalPendingError);
        assert.equal(error.temporary, true);
        assert.equal(error.job, 'job-1');
    });

    test('a failed check keeps what it printed', async () => {
        await scenario({
            status: 1,
            stdout: '{"width":1024}\n',
            stderr: errorLine({ kind: 'failed', message: 'The size did not take.', actions: [] }),
        });
        const error = await transport.call('vm_resize', {}).catch((thrown: unknown) => thrown);
        assert.ok(error instanceof CheckFailedError);
        assert.deepEqual(error.result, { width: 1024 });
    });

    test('a wrong command line is a command-line error', async () => {
        await scenario({ status: 64, stderr: 'Error: Unknown option --json\n' });
        const error = await transport.call('vm_list', {}).catch((thrown: unknown) => thrown);
        assert.ok(error instanceof CommandLineError);
        assert.equal(error.wrongInput, true);
        assert.match(error.message, /Unknown option/);
    });

    test('output that is not JSON, or a failure without an error object, is a protocol error', async () => {
        await scenario({ stdout: 'Listed 2 machines.\n' });
        await assert.rejects(transport.call('vm_list', {}), ProtocolError);
        await scenario({ status: 1, stderr: 'Something broke.\n' });
        await assert.rejects(transport.call('vm_list', {}), ProtocolError);
    });

    test('a signal is an interrupted call', async () => {
        await scenario({ status: 130 });
        await assert.rejects(transport.call('vm_list', {}), InterruptedCallError);
    });

    test('an abort interrupts the command', async () => {
        await scenario({ hang: true });
        const controller = new AbortController();
        const call = transport.call('screen_wait', { vm: 'dev' }, { signal: controller.signal });
        setTimeout(() => controller.abort(), 200);
        await assert.rejects(call, { name: 'AbortError' });
    });

    test('a timeout interrupts the command', async () => {
        await scenario({ hang: true });
        const slow = new CommandLine({ executable: join(folder, 'osmates.cjs'), timeout: 0.3 });
        await assert.rejects(slow.call('screen_wait', {}), InterruptedCallError);
    });

    test('a missing command says so', async () => {
        const missing = new CommandLine({ executable: join(folder, 'no-such-osmates') });
        await assert.rejects(missing.call('vm_list', {}), OSMatesNotFoundError);
    });
});
