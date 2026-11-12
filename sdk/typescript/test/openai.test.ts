import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import type { ComputerAction } from 'openai/resources/responses/responses';

import { ApprovalRefusedError, OSMates, type Question } from '../src/index.ts';
import { ActionRefused, OSMatesComputerDriver } from '../src/openai.ts';
import { FakeTransport, capture, failure, performed, png, result } from './support.ts';

let calls = 0;

function computerCall(...actions: ComputerAction[]) {
    calls += 1;
    return {
        type: 'computer_call' as const,
        id: `cu_${calls}`,
        call_id: `call_${calls}`,
        status: 'completed' as const,
        actions,
    };
}

function setUp(transport: FakeTransport, questions: Question[] = []) {
    const client = new OSMates({ transport, retryDelayMs: 0, onQuestion: (question) => questions.push(question) });
    const driver = new OSMatesComputerDriver('win', { client });
    return { driver, toolset: driver.toolset() };
}

const pngURL = `data:image/png;base64,${Buffer.from(png.data).toString('base64')}`;
const space = { frame_id: 'frame-1', coordinate_space: 'screenshot', screenshot_width: 1280 };

describe('the OpenAI ComputerToolset on OSMates', () => {
    test('beforeAction sends each action once, and the call ends with a screenshot', async () => {
        const transport = new FakeTransport()
            .default('input_actions', performed())
            .default('screen_capture', capture());
        const { driver, toolset } = setUp(transport);
        const output = await toolset.execute(computerCall({ type: 'click', button: 'left', x: 10, y: 20 }), {
            beforeAction: driver.beforeAction,
        });
        assert.deepEqual(output, {
            type: 'computer_call_output',
            call_id: `call_${calls}`,
            output: { type: 'computer_screenshot', image_url: pngURL },
        });
        // The first screenshot gives the click its coordinate space; the last one is the call's observation.
        assert.deepEqual(transport.calls, [
            ['screen_capture', { vm: 'win', max_long_edge: 1280, format: 'png' }],
            ['input_actions', { vm: 'win', actions: [{ button: 'left', x: 10, y: 20, action: 'click' }], ...space }],
            ['screen_capture', { vm: 'win', max_long_edge: 1280, format: 'png' }],
        ]);
    });

    test("each action is in the last screenshot's pixels and frame", async () => {
        const transport = new FakeTransport()
            .default('input_actions', performed())
            .default('type_text', result({ method: 'keys', verification: { status: 'verified', evidence: '' } }))
            .default('screen_wait', result({ state: 'stable' }))
            .default('screen_capture', capture());
        const { driver, toolset } = setUp(transport);
        const options = { beforeAction: driver.beforeAction };
        await toolset.execute(computerCall({ type: 'screenshot' }), options);
        await toolset.execute(
            computerCall(
                { type: 'scroll', x: 5, y: 6, scroll_x: 0, scroll_y: 300 },
                { type: 'keypress', keys: ['CTRL', 'S'] },
                { type: 'type', text: 'notes' },
                {
                    type: 'drag',
                    path: [
                        { x: 1, y: 1 },
                        { x: 2, y: 2 },
                    ],
                },
                { type: 'wait' },
            ),
            options,
        );
        assert.deepEqual(transport.tools(), [
            'screen_capture',
            'input_actions',
            'input_actions',
            'type_text',
            'input_actions',
            'screen_wait',
            'screen_capture',
        ]);
        assert.deepEqual(transport.calls[1]?.[1], {
            vm: 'win',
            actions: [{ x: 5, y: 6, scroll_x: 0, scroll_y: 300, action: 'scroll' }],
            ...space,
        });
        assert.deepEqual(transport.calls[2]?.[1], {
            vm: 'win',
            actions: [{ keys: ['CTRL', 'S'], action: 'keypress' }],
            ...space,
        });
        assert.deepEqual(transport.calls[3]?.[1], { vm: 'win', text: 'notes' });
        assert.deepEqual(transport.calls[5]?.[1], {
            vm: 'win',
            until: 'stable',
            timeout_seconds: 3,
            screenshot: false,
        });
    });

    test('beforeAction waits for the person and the action runs once they allow it', async () => {
        const questions: Question[] = [];
        const transport = new FakeTransport()
            .default('screen_capture', capture())
            .answer('input_actions', failure('approvalPending', 'temporary'))
            .default('input_actions', performed());
        const { driver, toolset } = setUp(transport, questions);
        await toolset.execute(computerCall({ type: 'double_click', x: 3, y: 4, keys: null }), {
            beforeAction: driver.beforeAction,
        });
        assert.equal(questions.length, 1);
        assert.deepEqual(transport.tools(), ['screen_capture', 'input_actions', 'input_actions', 'screen_capture']);
    });

    test("the person's refusal stops the call before anything else runs", async () => {
        const transport = new FakeTransport()
            .default('screen_capture', capture())
            .default('input_actions', failure('approvalRefused', 'failed', 'The person did not allow it.'));
        const { driver, toolset } = setUp(transport);
        const error = await toolset
            .execute(computerCall({ type: 'move', x: 1, y: 1 }, { type: 'click', button: 'left', x: 1, y: 1 }), {
                beforeAction: driver.beforeAction,
            })
            .catch((thrown: unknown) => thrown);
        assert.ok(error instanceof ActionRefused);
        assert.equal(error.message, 'The person on the Mac did not allow it.');
        assert.ok(error.cause instanceof ApprovalRefusedError);
        assert.deepEqual(transport.tools(), ['screen_capture', 'input_actions']);
    });

    test("a failure after the approval is the driver's refusal", async () => {
        const transport = new FakeTransport()
            .default('screen_capture', capture())
            .default('input_actions', failure('controlPausedByPerson', 'temporary'));
        const { driver, toolset } = setUp(transport);
        await assert.rejects(
            toolset.execute(computerCall({ type: 'move', x: 1, y: 1 }), { beforeAction: driver.beforeAction }),
            {
                name: 'ActionRefused',
                message: 'The person on the Mac took control of the machine. Take a screenshot later.',
            },
        );
        assert.deepEqual(transport.tools(), ['screen_capture', 'input_actions']);
    });

    test('without beforeAction OSMates still gates each call', async () => {
        const questions: Question[] = [];
        const transport = new FakeTransport()
            .default('screen_capture', capture())
            .answer('input_actions', failure('approvalPending', 'temporary'))
            .default('input_actions', performed());
        const { toolset } = setUp(transport, questions);
        await toolset.execute(computerCall({ type: 'click', button: 'right', x: 7, y: 8 }));
        assert.equal(questions.length, 1);
        assert.deepEqual(transport.tools(), ['screen_capture', 'input_actions', 'input_actions', 'screen_capture']);
    });

    test('release gives the lease back once the session drove the machine', async () => {
        const transport = new FakeTransport()
            .default('screen_capture', capture())
            .default('input_actions', performed())
            .default('control_release', result({ vm: 'win' }));
        const { driver, toolset } = setUp(transport);
        await toolset.execute(computerCall({ type: 'click', button: 'left', x: 1, y: 1 }), {
            beforeAction: driver.beforeAction,
        });
        await driver.release();
        assert.equal(transport.tools().at(-1), 'control_release');
    });
});
