import { randomUUID } from 'node:crypto';

import { NoSuchMachineError, OSMatesError, type Machine, type OSMates } from '../src/index.ts';

// A clone bound to the session stops when this program ends, even killed, and an ephemeral one is then deleted.
export async function withClone<T>(
    osmates: OSMates,
    source: string,
    keep: boolean,
    run: (machine: Machine) => Promise<T>,
): Promise<T> {
    const name = `cu-example-${randomUUID().slice(0, 8)}`;
    const machine = await osmates.clone(source, name, { bindToSession: true, ephemeral: !keep });
    try {
        await machine.start({ waitFor: 'agent' });
        const agent = (await machine.info())['agent'];
        const session = typeof agent === 'object' && !Array.isArray(agent) ? agent['session'] : undefined;
        if (typeof session === 'object' && !Array.isArray(session)) {
            if (session['showsLoginScreen'] === true || session['isGraphical'] === false) {
                await osmates.call('vm_sign_in', { vm: machine.name });
            }
        }
        return await run(machine);
    } finally {
        if (!keep) {
            await machine.stop({ force: true }).catch((error: unknown) => {
                if (!(error instanceof OSMatesError)) throw error;
            });
            await machine.delete().catch((error: unknown) => {
                const gone =
                    error instanceof NoSuchMachineError || (error as OSMatesError).code === 'machineBeingDeleted';
                if (!gone) throw error;
            });
        }
    }
}

export async function fileHolds(machine: Machine, argv: string[], expected: string): Promise<boolean> {
    const result = await machine.exec(argv, { timeout: 120 });
    const saved = result.stdoutText.trim();
    console.log(`${argv.at(-1)}: ${JSON.stringify(saved)}`);
    return result.ok && saved === expected;
}
