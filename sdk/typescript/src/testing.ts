import { OSMatesError, errorFrom, type ErrorKind } from './errors.ts';
import type { ToolResult, Transport } from './transport.ts';
import type { Cancellable, JSONObject, JSONValue } from './types.ts';

export type Answer =
    | ToolResult
    | JSONObject
    | Error
    | ((args: JSONObject, options: Cancellable) => ToolResult | JSONObject | Error | Promise<ToolResult | JSONObject>);

export const PNG = new Uint8Array(
    Buffer.from(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4DwAAAQEABRjYTgAAAABJRU5ErkJggg==',
        'base64',
    ),
);

export function failure(
    code: string,
    options: { kind?: ErrorKind; message?: string; fields?: JSONObject } = {},
): OSMatesError {
    const error = { code, kind: options.kind ?? 'failed', message: options.message ?? code, actions: [] };
    return errorFrom({ error, ...options.fields });
}

export function screenshot(
    width = 1280,
    height = 800,
    options: { frameId?: string; scale?: number; format?: 'png' | 'jpeg' } = {},
): ToolResult {
    const scale = options.scale ?? 1.5;
    return {
        content: {
            frameId: options.frameId ?? 'e1-1',
            width,
            height,
            displayWidth: Math.trunc(width * scale),
            displayHeight: Math.trunc(height * scale),
            scale,
            format: options.format ?? 'png',
        },
        images: [{ data: PNG, mediaType: options.format === 'jpeg' ? 'image/jpeg' : 'image/png' }],
    };
}

export function execResult(
    stdout: string = '',
    stderr: string = '',
    options: { exitCode?: number; job?: string } = {},
): JSONObject {
    const stream = (value: string): JSONObject => {
        const bytes = Buffer.byteLength(value);
        return { guestData: value, bytes, shown: bytes };
    };
    return {
        job: options.job ?? 'job-1',
        exitCode: options.exitCode ?? 0,
        stdout: stream(stdout),
        stderr: stream(stderr),
        timedOut: false,
        verification: { status: 'verified', evidence: 'exit' },
    };
}

function isToolResult(value: unknown): value is ToolResult {
    return typeof value === 'object' && value !== null && 'content' in value && 'images' in value;
}

// Answers each tool from a queue the test fills, or from a default per tool, and keeps every call it got.
export class FakeTransport implements Transport {
    readonly calls: Array<[string, JSONObject]> = [];
    readonly #queues = new Map<string, Answer[]>();
    readonly #defaults = new Map<string, Answer>();

    constructor(defaults: Record<string, Answer> = {}) {
        for (const [tool, answer] of Object.entries(defaults)) this.#defaults.set(tool, answer);
    }

    answer(tool: string, ...answers: Answer[]): this {
        this.#queues.set(tool, [...(this.#queues.get(tool) ?? []), ...answers]);
        return this;
    }

    default(tool: string, answer: Answer): this {
        this.#defaults.set(tool, answer);
        return this;
    }

    tools(): string[] {
        return this.calls.map(([tool]) => tool);
    }

    arguments(tool: string): JSONObject[] {
        return this.calls.filter(([name]) => name === tool).map(([, args]) => args);
    }

    pending(): Record<string, number> {
        return Object.fromEntries(
            [...this.#queues].filter(([, queue]) => queue.length > 0).map(([tool, queue]) => [tool, queue.length]),
        );
    }

    async call(tool: string, args: JSONObject, options: Cancellable = {}): Promise<ToolResult> {
        options.signal?.throwIfAborted();
        const given = structuredClone(args) as JSONObject;
        this.calls.push([tool, given]);
        const answer = this.#queues.get(tool)?.shift() ?? this.#defaults.get(tool);
        if (answer === undefined) throw new Error(`FakeTransport has no answer for ${tool} ${JSON.stringify(given)}`);
        const value = typeof answer === 'function' ? await answer(given, options) : answer;
        if (value instanceof Error) throw value;
        return isToolResult(value) ? value : { content: value as { [key: string]: JSONValue }, images: [] };
    }
}
