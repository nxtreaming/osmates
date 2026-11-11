import { parseArgs } from 'node:util';

import type { Machine } from '../src/index.ts';
import { fileHolds } from './clone.ts';

export const FILE = 'C:\\Users\\Public\\osmates-example.txt';
export const LINE = 'Hello from OSMates';
export const TASK =
    `On this Windows desktop, open Notepad, type the line '${LINE}' and save the file as ${FILE}. ` +
    'Close Notepad when the file is saved.';

export function windowsArguments(
    usage: string,
    model: string | undefined,
): { source: string; model: string; keep: boolean } {
    const { values, positionals } = parseArgs({
        allowPositionals: true,
        options: { model: { type: 'string' }, keep: { type: 'boolean', default: false } },
    });
    const source = positionals[0];
    const chosen = values.model ?? model;
    if (source === undefined || chosen === undefined) {
        console.error(usage);
        process.exit(64);
    }
    return { source, model: chosen, keep: values.keep };
}

export function check(machine: Machine): Promise<boolean> {
    return fileHolds(machine, ['powershell.exe', '-NoProfile', '-Command', `Get-Content -Raw '${FILE}'`], LINE);
}
