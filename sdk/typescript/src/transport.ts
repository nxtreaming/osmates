import { spawn } from 'node:child_process';
import { accessSync, constants } from 'node:fs';
import { readFile, unlink } from 'node:fs/promises';
import { homedir } from 'node:os';
import { delimiter, join } from 'node:path';

import { CommandLineError, InterruptedCallError, OSMatesNotFoundError, ProtocolError, errorFrom } from './errors.ts';
import type { Cancellable, JSONObject, JSONValue, MediaType } from './types.ts';

export const IMAGE_PREFIX = 'image: ';

export interface Image {
    data: Uint8Array;
    mediaType: MediaType;
}

// What one OSMates tool returned: its structured content and the images of its result, in order.
export interface ToolResult {
    content: JSONObject;
    images: Image[];
}

// How the SDK reaches OSMates: one call runs one tool and throws an OSMatesError built from its error object.
export interface Transport {
    call(tool: string, args: JSONObject, options?: Cancellable): Promise<ToolResult>;
}

function executable(path: string): boolean {
    try {
        accessSync(path, constants.X_OK);
        return true;
    } catch {
        return false;
    }
}

export function findExecutable(): string | undefined {
    const searched = (process.env['PATH'] ?? '')
        .split(delimiter)
        .filter(Boolean)
        .map((folder) => join(folder, 'osmates'));
    const known = [join(homedir(), '.local/bin/osmates'), '/Applications/OSMates.app/Contents/Helpers/osmates'];
    return [...searched, ...known].find(executable);
}

export interface CommandLineOptions {
    // The osmates command; by default the one on PATH, in ~/.local/bin or in the app.
    executable?: string | undefined;
    // Seconds before a call is interrupted; none by default.
    timeout?: number | undefined;
    // Leave the image files osmates wrote; it deletes them after a day anyway.
    keepImages?: boolean | undefined;
}

// The session of `osmates agent` is this Node process, found above the command (https://osmates.com/docs/agent-cli).
export class CommandLine implements Transport {
    readonly timeout: number | undefined;
    readonly keepImages: boolean;
    #executable: string | undefined;

    constructor(options: CommandLineOptions = {}) {
        this.#executable = options.executable;
        this.timeout = options.timeout;
        this.keepImages = options.keepImages ?? false;
    }

    get executable(): string {
        this.#executable ??= findExecutable();
        if (this.#executable === undefined) {
            throw new OSMatesNotFoundError(
                'The osmates command was not found. Turn on osmates in Terminal in OSMates > Settings… > ' +
                    'Command Line, or pass its path.',
            );
        }
        return this.#executable;
    }

    argv(tool: string): string[] {
        return [this.executable, 'agent', 'call', tool, '-', '--json'];
    }

    async call(tool: string, args: JSONObject, options: Cancellable = {}): Promise<ToolResult> {
        const { signal } = options;
        signal?.throwIfAborted();
        const [command, ...rest] = this.argv(tool);
        const finished = await run(command!, rest, JSON.stringify(args), tool, this.timeout, signal);
        signal?.throwIfAborted();
        return parseOutput(tool, finished.status, finished.stdout, finished.stderr, { keepImages: this.keepImages });
    }
}

interface Finished {
    // A signal's end is 128 plus its number, as a shell gives it.
    status: number;
    stdout: string;
    stderr: string;
}

const signals: Record<string, number> = { SIGHUP: 1, SIGINT: 2, SIGKILL: 9, SIGTERM: 15 };

function run(
    command: string,
    args: string[],
    input: string,
    tool: string,
    timeout: number | undefined,
    signal: AbortSignal | undefined,
): Promise<Finished> {
    return new Promise((resolve, reject) => {
        const child = spawn(command, args, { stdio: ['pipe', 'pipe', 'pipe'] });
        const stdout: Buffer[] = [];
        const stderr: Buffer[] = [];
        let timedOut = false;
        // SIGINT cancels the call: keys it holds go up, and nothing it has not sent yet is sent.
        const cancel = (): void => {
            child.kill('SIGINT');
        };
        const timer =
            timeout === undefined
                ? undefined
                : setTimeout(() => {
                      timedOut = true;
                      cancel();
                  }, timeout * 1000);
        const settle = (): void => {
            if (timer !== undefined) clearTimeout(timer);
            signal?.removeEventListener('abort', cancel);
        };
        signal?.addEventListener('abort', cancel, { once: true });
        child.stdout.on('data', (chunk: Buffer) => stdout.push(chunk));
        child.stderr.on('data', (chunk: Buffer) => stderr.push(chunk));
        // A command that ends before reading its arguments closes the pipe; its status says why.
        child.stdin.on('error', () => undefined);
        child.on('error', (error: NodeJS.ErrnoException) => {
            settle();
            reject(new OSMatesNotFoundError(`The osmates command could not run: ${error.message}.`, { tool }));
        });
        child.on('close', (status, ending) => {
            settle();
            if (timedOut) {
                reject(new InterruptedCallError(`${tool} did not finish within ${timeout} seconds.`, { tool }));
                return;
            }
            resolve({
                status: status ?? 128 + (ending === null ? 0 : (signals[ending] ?? 0)),
                stdout: Buffer.concat(stdout).toString('utf8'),
                stderr: Buffer.concat(stderr).toString('utf8'),
            });
        });
        child.stdin.end(input);
    });
}

function jsonLine(text: string): JSONObject | undefined {
    let value: JSONValue;
    try {
        value = JSON.parse(text) as JSONValue;
    } catch {
        return undefined;
    }
    return typeof value === 'object' && value !== null && !Array.isArray(value) ? value : undefined;
}

async function readImages(lines: string[], keep: boolean): Promise<Image[]> {
    const images: Image[] = [];
    for (const line of lines) {
        if (!line.startsWith(IMAGE_PREFIX)) continue;
        const path = line.slice(IMAGE_PREFIX.length);
        images.push({
            data: new Uint8Array(await readFile(path)),
            mediaType: path.endsWith('.png') ? 'image/png' : 'image/jpeg',
        });
        if (!keep) await unlink(path).catch(() => undefined);
    }
    return images;
}

export async function parseOutput(
    tool: string,
    status: number,
    stdout: string,
    stderr: string,
    options: { keepImages?: boolean | undefined } = {},
): Promise<ToolResult> {
    const lines = stderr.split('\n').filter((line) => line.trim() !== '');
    if (status === 0) {
        const content = jsonLine(stdout.trim());
        if (content === undefined) {
            throw new ProtocolError(`${tool} printed no JSON object.`, { tool, exitStatus: status });
        }
        return { content, images: await readImages(lines, options.keepImages ?? false) };
    }
    if (status === 64) {
        throw new CommandLineError(stderr.trim() || `osmates refused the command line for ${tool}.`, {
            kind: 'wrongInput',
            tool,
            exitStatus: status,
        });
    }
    if (status >= 128 || status < 0) {
        throw new InterruptedCallError(`${tool} was ended by a signal.`, { tool, exitStatus: status });
    }
    const last = lines.at(-1);
    const payload = last === undefined ? undefined : jsonLine(last);
    if (payload === undefined) {
        throw new ProtocolError(`${tool} exited ${status} without an error object: ${stderr.trim().slice(0, 500)}`, {
            tool,
            exitStatus: status,
        });
    }
    const result = stdout.trim() === '' ? undefined : jsonLine(stdout.trim());
    throw errorFrom(payload, { tool, result, exitStatus: status });
}
