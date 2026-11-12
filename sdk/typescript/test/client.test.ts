import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { ApprovalPendingError, ApprovalRefusedError, OSMates, type Question } from '../src/index.ts';
import { FakeTransport, capture, failure, performed, png, result } from './support.ts';

function client(transport: FakeTransport, questions: Question[] = []): OSMates {
    return new OSMates({ transport, retryDelayMs: 0, onQuestion: (question) => questions.push(question) });
}

const empty = { guestData: '', bytes: 0, shown: 0 };

describe('machines', () => {
    test('lists every machine and the templates', async () => {
        const transport = new FakeTransport().default(
            'vm_list',
            result({
                machines: [
                    { id: 'm1', name: 'dev', state: 'running', canSuspend: true, updatedAt: '2026-11-11T10:00:00Z' },
                ],
                templates: [
                    {
                        id: 't1',
                        name: 'win-base',
                        operatingSystem: 'windows',
                        diskSize: 1,
                        engine: 'vz',
                        since: 'x',
                        machines: [],
                    },
                ],
                creations: [],
            }),
        );
        const osmates = client(transport);
        const machines = await osmates.machines();
        const templates = await osmates.templates();
        assert.deepEqual(
            machines.map(({ name, id, state }) => [name, id, state]),
            [['dev', 'm1', 'running']],
        );
        assert.equal(machines[0]?.raw['canSuspend'], true);
        assert.deepEqual(
            templates.map(({ name, operatingSystem }) => [name, operatingSystem]),
            [['win-base', 'windows']],
        );
        assert.deepEqual(transport.calls[0], ['vm_list', { include_stopped: true }]);
    });

    test('create follows the job to the new machine', async () => {
        const transport = new FakeTransport()
            .default('vm_create', result({ job: 'job-1', state: 'running' }))
            .answer('job_status', result({ job: 'job-1', state: 'running' }))
            .default('job_status', result({ job: 'job-1', name: 'box', id: 'm2' }));
        const machine = await client(transport).create('box', { image: 'debian-13', options: { memory_gib: 8 } });
        assert.equal(machine.name, 'box');
        assert.deepEqual(transport.calls, [
            ['vm_create', { wait_seconds: 30, name: 'box', image: 'debian-13', memory_gib: 8 }],
            ['job_status', { job: 'job-1', wait_seconds: 30 }],
            ['job_status', { job: 'job-1', wait_seconds: 30 }],
        ]);
    });

    test('create from a template clones it', async () => {
        const transport = new FakeTransport().default('vm_clone', result({ id: 'm3', name: 'win-1' }));
        const machine = await client(transport).create('win-1', { template: 'win-base' });
        assert.equal(machine.name, 'win-1');
        assert.deepEqual(transport.calls, [['vm_clone', { source: 'win-base', name: 'win-1' }]]);
        await assert.rejects(client(transport).create('x', { template: 'a', image: 'b' }), TypeError);
    });

    test('a machine clones itself with the clone options', async () => {
        const transport = new FakeTransport().default('vm_clone', result({ id: 'm4', name: 'dev-2' }));
        await client(transport).machine('dev').clone('dev-2', { ephemeral: true, bindToSession: true });
        assert.deepEqual(transport.calls[0]?.[1], {
            source: 'dev',
            name: 'dev-2',
            ephemeral: true,
            bind_to_session: true,
        });
    });

    test('aborting while a job runs cancels the job', async () => {
        const controller = new AbortController();
        const transport = new FakeTransport()
            .default('vm_start', result({ job: 'job-2', state: 'running' }))
            .default('job_status', (_args, options) => {
                controller.abort();
                return options.signal?.reason as Error;
            })
            .default('job_cancel', result({ job: 'job-2', state: 'cancelled' }));
        await assert.rejects(client(transport).machine('dev').start({ signal: controller.signal }), {
            name: 'AbortError',
        });
        assert.deepEqual(transport.tools(), ['vm_start', 'job_status', 'job_cancel']);
        assert.deepEqual(transport.calls[2]?.[1], { job: 'job-2' });
    });

    test('snapshots read each record, with a name the guest gave', async () => {
        const transport = new FakeTransport().default(
            'vm_snapshots',
            result({
                snapshots: [
                    {
                        record: { id: 's1', name: 'clean', createdAt: '2026-11-11T09:00:00Z', includesMemory: true },
                        hasScreen: false,
                    },
                    { record: { id: 's2', name: { guestData: 'from guest' }, createdAt: '2026-11-11T09:30:00Z' } },
                ],
            }),
        );
        const snapshots = await client(transport).machine('dev').snapshots();
        assert.deepEqual(
            snapshots.map(({ id, name, includesMemory }) => [id, name, includesMemory]),
            [
                ['s1', 'clean', true],
                ['s2', 'from guest', false],
            ],
        );
    });
});

describe('programs', () => {
    test('exec reads the rest of each stream from the job', async () => {
        const transport = new FakeTransport()
            .default(
                'vm_exec',
                result({
                    job: 'job-3',
                    exitCode: 0,
                    timedOut: false,
                    stdout: { guestData: 'abc', bytes: 6, shown: 3 },
                    stderr: {
                        guestData: Buffer.from('warn\n').toString('base64'),
                        encoding: 'base64',
                        bytes: 5,
                        shown: 5,
                    },
                    verification: { status: 'verified', evidence: '' },
                }),
            )
            .default(
                'job_output',
                result({
                    job: 'job-3',
                    stream: 'stdout',
                    offset: 3,
                    nextOffset: 6,
                    end: true,
                    data: { guestData: 'def', bytes: 3, shown: 3 },
                }),
            );
        const done = await client(transport)
            .machine('dev')
            .exec(['sh', '-c', 'echo'], { env: { A: '1' }, timeout: 5 });
        assert.equal(done.ok, true);
        assert.equal(done.stdoutText, 'abcdef');
        assert.equal(done.stderrText, 'warn\n');
        assert.deepEqual(transport.calls, [
            ['vm_exec', { vm: 'dev', argv: ['sh', '-c', 'echo'], env: ['A=1'], timeout_seconds: 5, wait_seconds: 30 }],
            ['job_output', { job: 'job-3', stream: 'stdout', offset: 3, max_bytes: 32768 }],
        ]);
    });

    test('exec without a limit runs in the background and follows the job', async () => {
        const transport = new FakeTransport()
            .default('vm_exec', result({ job: 'job-4', state: 'running' }))
            .answer('job_status', result({ job: 'job-4', state: 'running' }))
            .default(
                'job_status',
                result({ job: 'job-4', exitCode: 3, timedOut: false, stdout: empty, stderr: empty }),
            );
        const done = await client(transport).machine('dev').exec(['make'], { timeout: null });
        assert.equal(done.exitCode, 3);
        assert.equal(done.ok, false);
        assert.deepEqual(transport.calls[0]?.[1], { vm: 'dev', argv: ['make'], background: true });
    });

    test('a run copies in and out and keeps the clone it used', async () => {
        const transport = new FakeTransport().default(
            'vm_run',
            result({
                job: 'job-5',
                signal: 9,
                timedOut: true,
                clone: 'run-1',
                machine: 'agents',
                copiedOut: [],
                stdout: empty,
                stderr: empty,
            }),
        );
        const run = await client(transport).run(['sleep', '999'], {
            copyIn: [['/tmp/in', '/root/in']],
            copyOut: [['/root/out', '/tmp/out']],
            timeout: 1,
        });
        assert.equal(run.exitCode, undefined);
        assert.equal(run.signal, 9);
        assert.equal(run.timedOut, true);
        assert.equal(run.clone, 'run-1');
        assert.deepEqual(transport.calls[0]?.[1], {
            argv: ['sleep', '999'],
            copy_in: [{ host_path: '/tmp/in', guest_path: '/root/in' }],
            copy_out: [{ guest_path: '/root/out', host_path: '/tmp/out' }],
            timeout_seconds: 1,
            wait_seconds: 30,
        });
    });
});

describe('screen and input', () => {
    test('a screenshot carries its image and frame', async () => {
        const transport = new FakeTransport().default('screen_capture', capture());
        const shot = await client(transport).machine('dev').screenshot({ maxLongEdge: 1280, format: 'png' });
        assert.equal(shot.mediaType, 'image/png');
        assert.equal(shot.width, 1280);
        assert.equal(shot.frameId, 'frame-1');
        assert.equal(shot.dataURL(), `data:image/png;base64,${Buffer.from(png.data).toString('base64')}`);
        assert.deepEqual(transport.calls[0]?.[1], { vm: 'dev', max_long_edge: 1280, format: 'png' });
    });

    test('each input method sends input_actions actions', async () => {
        const transport = new FakeTransport()
            .default('input_actions', performed())
            .default(
                'type_text',
                result({ method: 'keys', verification: { status: 'verified', evidence: 'changed' } }),
            );
        const machine = client(transport).machine('dev');
        await machine.click(10, 20, { count: 2, holding: 'shift+ctrl', frameId: 'frame-1' });
        await machine.scroll(5, 6, { dy: 3 });
        await machine.key(['ctrl+a', 'Delete'], { repeat: 2 });
        await machine.drag([
            [1, 2],
            [3, 4],
        ]);
        const typed = await machine.typeText('héllo', { submit: true });
        assert.equal(typed.method, 'keys');
        assert.deepEqual(
            transport.calls.map(([, args]) => args),
            [
                {
                    vm: 'dev',
                    actions: [{ action: 'double_click', coordinate: [10, 20], keys: ['shift', 'ctrl'] }],
                    frame_id: 'frame-1',
                },
                { vm: 'dev', actions: [{ action: 'scroll', coordinate: [5, 6], scroll_x: 0, scroll_y: 300 }] },
                {
                    vm: 'dev',
                    actions: [
                        { action: 'key', text: 'ctrl+a', repeat: 2 },
                        { action: 'key', text: 'Delete', repeat: 2 },
                    ],
                },
                {
                    vm: 'dev',
                    actions: [
                        {
                            action: 'left_click_drag',
                            path: [
                                { x: 1, y: 2 },
                                { x: 3, y: 4 },
                            ],
                        },
                    ],
                },
                { vm: 'dev', text: 'héllo', submit: true },
            ],
        );
        assert.throws(() => machine.click(1, 1, { count: 4 }), RangeError);
        assert.throws(() => machine.drag([[1, 1]]), RangeError);
    });

    test('a batch pairs each screenshot with its image', async () => {
        const transport = new FakeTransport().default(
            'input_actions',
            result(
                {
                    performed: 2,
                    cursor: { x: 3, y: 4 },
                    screenshots: [
                        {
                            width: 640,
                            height: 400,
                            displayWidth: 1280,
                            displayHeight: 800,
                            scale: 2,
                            format: 'jpeg',
                            frameId: 'f9',
                        },
                    ],
                },
                [{ mediaType: 'image/jpeg', data: new Uint8Array([1]) }],
            ),
        );
        const done = await client(transport)
            .machine('dev')
            .actions([{ action: 'cursor_position' }, { action: 'screenshot' }]);
        assert.deepEqual(done.cursor, [3, 4]);
        assert.equal(done.screenshots[0]?.frameId, 'f9');
        assert.equal(done.screenshots[0]?.width, 640);
    });
});

describe('host approval', () => {
    test('a call waits for the person and is sent again with the same arguments', async () => {
        const questions: Question[] = [];
        const transport = new FakeTransport()
            .answer(
                'vm_exec',
                failure(
                    'approvalPending',
                    'temporary',
                    'OSMates is asking the person on the Mac whether to run a program.',
                ),
                failure('approvalPending', 'temporary'),
            )
            .default('vm_exec', result({ job: 'job-6', exitCode: 0, timedOut: false, stdout: empty, stderr: empty }));
        const done = await client(transport, questions).machine('dev').exec(['true']);
        assert.equal(done.exitCode, 0);
        assert.equal(questions.length, 2);
        assert.equal(questions[0]?.tool, 'vm_exec');
        assert.match(questions[0]?.message ?? '', /asking the person/);
        assert.equal(transport.calls.length, 3);
        assert.deepEqual(transport.calls[0], transport.calls[2]);
    });

    test("the person's refusal ends the call", async () => {
        const transport = new FakeTransport()
            .answer('vm_delete', failure('approvalRefused'))
            .default('vm_delete', result({ job: 'job-7' }));
        await assert.rejects(client(transport).machine('dev').delete(), ApprovalRefusedError);
        assert.equal(transport.calls.length, 1);
    });

    test('past the approval timeout an open question throws', async () => {
        const transport = new FakeTransport().default('vm_info', failure('approvalPending', 'temporary'));
        const osmates = new OSMates({ transport, approvalTimeout: 0 });
        await assert.rejects(osmates.machine('dev').info(), ApprovalPendingError);
        assert.equal(transport.calls.length, 1);
    });

    test('an abort stops waiting for the answer', async () => {
        const controller = new AbortController();
        const transport = new FakeTransport().default('vm_info', () => {
            controller.abort();
            return failure('approvalPending', 'temporary');
        });
        const osmates = new OSMates({ transport, retryDelayMs: 10_000 });
        await assert.rejects(osmates.machine('dev').info({ signal: controller.signal }), { name: 'AbortError' });
        assert.equal(transport.calls.length, 1);
    });
});
