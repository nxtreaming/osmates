import type { Machine } from './client.ts';
import {
    ApprovalExpiredError,
    ApprovalPendingError,
    ApprovalRefusedError,
    ControlEndedError,
    ControlHeldError,
    ControlPausedError,
    NotPermittedError,
    OSMatesError,
} from './errors.ts';
import type { ActionsResult, JSONObject, JSONValue, Screenshot, Verification } from './types.ts';

// Fixed words for a model: OSMates' own messages can quote the guest, which a model must not take as instructions.
export const PHRASES: Readonly<Record<string, string>> = {
    frameOutdated: 'The display changed since the last screenshot. Take a screenshot first.',
    controlPausedByPerson: 'The person on the Mac took control of the machine. Take a screenshot later.',
    controlHeld: "Another agent's session drives this machine.",
    controlEnded: "The person ended this agent's session on the machine.",
    approvalRefused: 'The person on the Mac did not allow it.',
    approvalExpired: "Nobody answered OSMates' question on the Mac.",
    approvalPending: "Nobody answered OSMates' question on the Mac.",
    notPermitted: 'OSMates does not allow this agent to do that.',
    machineNotRunning: 'The machine is not running.',
    machinePaused: 'The machine is paused.',
    machineSuspended: 'The machine is suspended.',
    guestScreenLocked: "The machine's screen is locked.",
    guestNotSignedIn: "Nobody is signed in at the machine's screen.",
    displayNotDrawn: "The machine's display shows nothing yet.",
    displayUnavailable: 'The machine has no display.',
    notTypeable: "The guest's keyboard layout cannot type that text.",
    inputNotSent: 'The input did not reach the machine.',
    guestAgentUnavailable: "The machine's guest agent is not answering.",
    invalidInput: "OSMates refused the action's input.",
};

// Anthropic's members and OpenAI's actions that input_actions takes as they are (https://osmates.com/docs/agent-tools).
export const POINTER_AND_KEYS: ReadonlySet<string> = new Set([
    'key',
    'hold_key',
    'mouse_move',
    'left_mouse_down',
    'left_mouse_up',
    'left_click',
    'left_click_drag',
    'right_click',
    'middle_click',
    'double_click',
    'triple_click',
    'scroll',
    'click',
    'drag',
    'keypress',
    'move',
]);
// Actions that only read the screen or wait.
export const READS: ReadonlySet<string> = new Set(['screenshot', 'zoom', 'cursor_position', 'wait']);
export const MAX_WAIT = 300;

const leaseErrors = [ControlPausedError, ControlHeldError, ControlEndedError, ApprovalRefusedError, NotPermittedError];
const refusals = [ApprovalRefusedError, ApprovalExpiredError, ApprovalPendingError, NotPermittedError];

export class ComputerError extends Error {
    readonly phrase: string;
    readonly error: OSMatesError | undefined;

    constructor(phraseText: string, error?: OSMatesError) {
        super(phraseText);
        this.name = 'ComputerError';
        this.phrase = phraseText;
        this.error = error;
    }

    // OSMates did not let the call through: the person refused, nobody answered, or the session may not do it.
    get refused(): boolean {
        return refusals.some((type) => this.error instanceof type);
    }
}

export function phrase(error: OSMatesError): string {
    if (error.code !== undefined && Object.hasOwn(PHRASES, error.code)) return PHRASES[error.code]!;
    if (error.code !== undefined) return `OSMates could not do it (${error.code}).`;
    return 'OSMates could not do it.';
}

type Outcome<Value> = { value: Value } | { error: unknown };

// OSMates approves a call by receiving it, so the vendor hook sends the action and the driver method returns its result.
export class HostApproval<Key = unknown, Value = unknown> {
    readonly #same: (a: Key, b: Key) => boolean;
    #held: { key: Key; outcome: Outcome<Value> } | undefined;

    constructor(same: (a: Key, b: Key) => boolean) {
        this.#same = same;
    }

    // OSMates' refusal, or undefined once OSMates let the call through, whether or not the action then worked.
    async ask(
        key: Key,
        perform: () => Promise<Value>,
        signal?: AbortSignal | undefined,
    ): Promise<ComputerError | undefined> {
        this.#held = undefined;
        let outcome: Outcome<Value>;
        try {
            outcome = { value: await perform() };
        } catch (error) {
            signal?.throwIfAborted();
            if (error instanceof ComputerError && error.refused) return error;
            outcome = { error };
        }
        this.#held = { key, outcome };
        return undefined;
    }

    // What the approved call did; an action no hook asked about is sent now, and OSMates gates it the same way.
    async take(key: Key, perform: () => Promise<Value>): Promise<Value> {
        const held = this.#held;
        this.#held = undefined;
        if (held === undefined || !this.#same(held.key, key)) return perform();
        if ('error' in held.outcome) throw held.outcome.error;
        return held.outcome.value;
    }
}

export interface ComputerOptions {
    maxLongEdge?: number | undefined;
    imageFormat?: 'png' | 'jpeg' | undefined;
}

function sleep(milliseconds: number, signal: AbortSignal | undefined): Promise<void> {
    signal?.throwIfAborted();
    return new Promise((resolve, reject) => {
        const aborted = (): void => {
            clearTimeout(timer);
            reject(signal?.reason);
        };
        const timer = setTimeout(() => {
            signal?.removeEventListener('abort', aborted);
            resolve();
        }, milliseconds);
        signal?.addEventListener('abort', aborted, { once: true });
    });
}

// Coordinates are pixels of the last full screenshot, which OSMates scales to the display.
export class Computer {
    readonly machine: Machine;
    readonly maxLongEdge: number;
    readonly imageFormat: 'png' | 'jpeg';
    last: Screenshot | undefined;
    #driving = false;

    constructor(machine: Machine, options: ComputerOptions = {}) {
        this.machine = machine;
        this.maxLongEdge = options.maxLongEdge ?? 1280;
        this.imageFormat = options.imageFormat ?? 'png';
    }

    // Whether this session changed the machine and holds its lease, as far as the last calls showed.
    get driving(): boolean {
        return this.#driving;
    }

    async #guard<T>(action: string, run: () => Promise<T>): Promise<T> {
        let value: T;
        try {
            value = await run();
        } catch (error) {
            if (!(error instanceof OSMatesError)) throw error;
            if (leaseErrors.some((type) => error instanceof type)) this.#driving = false;
            throw new ComputerError(phrase(error), error);
        }
        if (!READS.has(action)) this.#driving = true;
        return value;
    }

    async screenshot(signal?: AbortSignal | undefined): Promise<Screenshot> {
        const shot = await this.#guard('screenshot', () =>
            this.machine.screenshot({ maxLongEdge: this.maxLongEdge, format: this.imageFormat, signal }),
        );
        this.last = shot;
        return shot;
    }

    async #space(signal: AbortSignal | undefined): Promise<Screenshot> {
        return this.last ?? this.screenshot(signal);
    }

    // A zoom's region is in the last screenshot's pixels, and the next actions' coordinates still are.
    async zoom(region: number[], signal?: AbortSignal | undefined): Promise<Screenshot> {
        const shown = await this.#space(signal);
        const corners = Computer.#region(region, shown);
        return this.#guard('zoom', () =>
            this.machine.screenshot({
                maxLongEdge: this.maxLongEdge,
                format: this.imageFormat,
                region: corners,
                coordinateSpace: 'screenshot',
                screenshotWidth: shown.width,
                signal,
            }),
        );
    }

    async perform(action: JSONObject, signal?: AbortSignal | undefined): Promise<ActionsResult> {
        const name = String(action['action'] ?? '');
        if (!POINTER_AND_KEYS.has(name)) throw new ComputerError(`OSMates' driver does not take the action '${name}'.`);
        const shown = await this.#space(signal);
        Computer.#points(action, shown);
        return this.#guard(name, () =>
            this.machine.actions([action], {
                frameId: shown.frameId,
                coordinateSpace: 'screenshot',
                screenshotWidth: shown.width,
                signal,
            }),
        );
    }

    async type(text: string, signal?: AbortSignal | undefined): Promise<string> {
        const result = await this.#guard('type', () => this.machine.typeText(text, { signal }));
        return Computer.line(result.verification);
    }

    async cursorPosition(signal?: AbortSignal | undefined): Promise<[number, number]> {
        const shown = await this.#space(signal);
        const result = await this.#guard('cursor_position', () =>
            this.machine.actions([{ action: 'cursor_position' }], {
                coordinateSpace: 'screenshot',
                screenshotWidth: shown.width,
                signal,
            }),
        );
        if (result.cursor === undefined) throw new ComputerError('The pointer has not been placed yet.');
        return result.cursor;
    }

    async wait(seconds: number, signal?: AbortSignal | undefined): Promise<void> {
        if (!(seconds >= 0 && seconds <= MAX_WAIT)) throw new ComputerError(`A wait lasts 0 to ${MAX_WAIT} seconds.`);
        await sleep(seconds * 1000, signal);
    }

    async settle(timeout = 3, signal?: AbortSignal | undefined): Promise<void> {
        await this.#guard('wait', () => this.machine.waitScreen({ until: 'stable', timeout, signal }));
    }

    static line(verification: Verification | undefined): string {
        if (verification?.status === 'unverified')
            return 'The screen did not change within a second; check a new screenshot.';
        return '';
    }

    static #points(action: JSONObject, shown: Screenshot): void {
        const points: Array<[JSONValue | undefined, JSONValue | undefined]> = [];
        for (const key of ['coordinate', 'start_coordinate']) {
            const value = action[key];
            if (Array.isArray(value) && value.length === 2) points.push([value[0], value[1]]);
        }
        if ('x' in action && 'y' in action) points.push([action['x'], action['y']]);
        const path = action['path'];
        for (const point of Array.isArray(path) ? path : []) {
            if (typeof point === 'object' && point !== null && !Array.isArray(point))
                points.push([point['x'], point['y']]);
        }
        for (const [x, y] of points) {
            if (typeof x !== 'number' || typeof y !== 'number')
                throw new ComputerError('A coordinate is not a number.');
            if (!(x >= 0 && x < shown.width && y >= 0 && y < shown.height)) {
                throw new ComputerError(`(${x}, ${y}) is outside the ${shown.width}x${shown.height} screenshot.`);
            }
        }
    }

    static #region(region: number[], shown: Screenshot): [number, number, number, number] {
        const [x0, y0, x1, y1] = region;
        if (region.length !== 4 || x0 === undefined || y0 === undefined || x1 === undefined || y1 === undefined) {
            throw new ComputerError('A region is [x0, y0, x1, y1].');
        }
        if (!(x0 >= 0 && x0 < x1 && x1 <= shown.width && y0 >= 0 && y0 < y1 && y1 <= shown.height)) {
            throw new ComputerError(`The region is outside the ${shown.width}x${shown.height} screenshot.`);
        }
        return [x0, y0, x1, y1];
    }
}

// The model's input as input_actions takes it: no key holds null.
export function present(input: object): JSONObject {
    const result: JSONObject = {};
    for (const [key, value] of Object.entries(input) as Array<[string, JSONValue | null | undefined]>) {
        if (value !== null && value !== undefined) result[key] = value;
    }
    return result;
}
