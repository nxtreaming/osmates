import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { describe, test } from 'node:test';

import {
    CODE_ERRORS,
    CheckFailedError,
    ERROR_CODES,
    MachineNotRunningError,
    NoSuchMachineError,
    OSMatesError,
    ProtocolError,
    errorFrom,
} from '../src/index.ts';

describe('errors', () => {
    test('the codes are the ones the API index lists', async () => {
        const index = JSON.parse(await readFile(new URL('../../../docs/reference/api.json', import.meta.url), 'utf8'));
        assert.deepEqual([...ERROR_CODES].sort(), [...index.errorCodes].sort());
        for (const code of Object.keys(CODE_ERRORS)) assert.ok(ERROR_CODES.has(code), code);
    });

    test('documented codes have their own classes', () => {
        const missing = errorFrom({
            error: { code: 'noSuchMachine', kind: 'failed', message: 'No machine dev.', actions: [] },
        });
        assert.ok(missing instanceof NoSuchMachineError);
        assert.ok(missing instanceof OSMatesError);
        const stopped = errorFrom(
            {
                error: {
                    code: 'machineNotRunning',
                    kind: 'failed',
                    message: 'dev is stopped.',
                    actions: [
                        {
                            purpose: 'Start it',
                            destructive: false,
                            calls: [{ tool: 'vm_start', arguments: { name: 'dev' } }],
                            needs: [],
                        },
                    ],
                },
            },
            { tool: 'vm_exec', exitStatus: 1 },
        );
        assert.ok(stopped instanceof MachineNotRunningError);
        assert.equal(stopped.tool, 'vm_exec');
        assert.equal(stopped.exitStatus, 1);
        assert.equal(stopped.actions[0]?.purpose, 'Start it');
        assert.equal(stopped.actions[0]?.calls[0]?.tool, 'vm_start');
        const later = errorFrom({ error: { code: 'somethingNew', kind: 'temporary', message: 'Later.', actions: [] } });
        assert.equal(later.constructor, OSMatesError);
        assert.equal(later.temporary, true);
    });

    // No agent's session gets the account's requests, so their codes have no class of their own.
    test('an account code is an OSMatesError', () => {
        const error = errorFrom({
            error: { code: 'accountKeychainUnavailable', kind: 'temporary', message: 'x', actions: [] },
        });
        assert.equal(error.constructor, OSMatesError);
        assert.ok(ERROR_CODES.has('accountKeychainUnavailable'));
        assert.equal(error.temporary, true);
    });

    test('a failed job names its job and state', () => {
        const error = errorFrom({
            error: { code: 'jobCancelled', kind: 'failed', message: 'Cancelled.', actions: [] },
            job: 'job-1',
            state: 'cancelled',
        });
        assert.equal(error.job, 'job-1');
        assert.equal(error.state, 'cancelled');
    });

    test("a failed check keeps the tool's result", () => {
        const error = errorFrom(
            { error: { kind: 'failed', message: 'The display kept its size.', actions: [] } },
            { result: { width: 1024 } },
        );
        assert.ok(error instanceof CheckFailedError);
        assert.deepEqual(error.result, { width: 1024 });
    });

    test('a failure without an error object is a protocol error', () => {
        assert.ok(errorFrom({ problem: 'x' }) instanceof ProtocolError);
    });
});
