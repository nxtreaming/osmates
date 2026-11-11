import { ComputerToolset, type ComputerDriver } from 'openai';
import type {
    ComputerAction,
    ResponseComputerToolCall,
    ResponseComputerToolCallOutputScreenshot,
} from 'openai/resources/responses/responses';

import { OSMates, type Machine } from './client.ts';
import { Computer, ComputerError, HostApproval, present } from './computer.ts';
import type { JSONValue, Screenshot } from './types.ts';

// openai 7.55.0, src/helpers/computer.ts: beforeAction runs before each action and the closing screenshot.

// What stops the run when OSMates did not let an action through or could not do it; `cause` is OSMates' error.
export class ActionRefused extends Error {
    constructor(message: string, options?: { cause?: unknown }) {
        super(message, options);
        this.name = 'ActionRefused';
    }
}

export interface OSMatesComputerDriverOptions {
    client?: OSMates | undefined;
    maxLongEdge?: number | undefined;
    imageFormat?: 'png' | 'jpeg' | undefined;
    // Seconds a wait action lets the screen settle.
    waitTimeout?: number | undefined;
}

type Options = { signal: AbortSignal | undefined };
type Outcome = void | Screenshot;

function refused(error: unknown): never {
    if (error instanceof ComputerError) throw new ActionRefused(error.phrase, { cause: error.error });
    throw error;
}

// One action's arguments, whichever copy of it a hook gets.
function key(action: ComputerAction): string {
    const sorted = (value: JSONValue): JSONValue => {
        if (Array.isArray(value)) return value.map(sorted);
        if (typeof value !== 'object' || value === null) return value;
        return Object.fromEntries(
            Object.keys(value)
                .sort()
                .flatMap((name) => (value[name] === undefined ? [] : [[name, sorted(value[name])]])),
        );
    };
    return JSON.stringify(sorted(action as unknown as JSONValue));
}

// beforeAction sends each action to OSMates, which asks the person on the Mac when the session may not yet do it.
export class OSMatesComputerDriver implements ComputerDriver {
    readonly computer: Computer;
    readonly waitTimeout: number;
    // ComputerToolset hands beforeAction and the driver method separate copies of one action.
    readonly #approval = new HostApproval<string, Outcome>((a, b) => a === b);

    constructor(machine: Machine | string, options: OSMatesComputerDriverOptions = {}) {
        const target = typeof machine === 'string' ? (options.client ?? new OSMates()).machine(machine) : machine;
        this.computer = new Computer(target, { maxLongEdge: options.maxLongEdge, imageFormat: options.imageFormat });
        this.waitTimeout = options.waitTimeout ?? 3;
    }

    // A property, since ComputerToolset calls it apart from the driver.
    readonly beforeAction = async (
        action: ComputerAction,
        _call: ResponseComputerToolCall,
        context: Options,
    ): Promise<boolean> => {
        const refusal = await this.#approval.ask(
            key(action),
            () => this.#perform(action, context.signal),
            context.signal,
        );
        if (refusal !== undefined) throw new ActionRefused(refusal.phrase, { cause: refusal.error });
        return true;
    };

    async #perform(action: ComputerAction, signal: AbortSignal | undefined): Promise<Outcome> {
        switch (action.type) {
            case 'screenshot':
                return this.computer.screenshot(signal);
            case 'type':
                await this.computer.type(action.text, signal);
                return;
            case 'wait':
                await this.computer.settle(this.waitTimeout, signal);
                return;
            default: {
                const { type, ...fields } = present(action);
                await this.computer.perform({ ...fields, action: String(type) }, signal);
                return;
            }
        }
    }

    async #take(action: ComputerAction, options: Options): Promise<Outcome> {
        try {
            return await this.#approval.take(key(action), () => this.#perform(action, options.signal));
        } catch (error) {
            refused(error);
        }
    }

    async click(action: ComputerAction.Click, options: Options): Promise<void> {
        await this.#take(action, options);
    }

    async double_click(action: ComputerAction.DoubleClick, options: Options): Promise<void> {
        await this.#take(action, options);
    }

    async drag(action: ComputerAction.Drag, options: Options): Promise<void> {
        await this.#take(action, options);
    }

    async keypress(action: ComputerAction.Keypress, options: Options): Promise<void> {
        await this.#take(action, options);
    }

    async move(action: ComputerAction.Move, options: Options): Promise<void> {
        await this.#take(action, options);
    }

    async scroll(action: ComputerAction.Scroll, options: Options): Promise<void> {
        await this.#take(action, options);
    }

    async type(action: ComputerAction.Type, options: Options): Promise<void> {
        await this.#take(action, options);
    }

    async wait(action: ComputerAction.Wait, options: Options): Promise<void> {
        await this.#take(action, options);
    }

    async screenshot(options: Options): Promise<ResponseComputerToolCallOutputScreenshot> {
        const shot = await this.#take({ type: 'screenshot' }, options);
        if (shot === undefined) throw new ActionRefused('The screenshot returned no image.');
        return { type: 'computer_screenshot', image_url: shot.dataURL() };
    }

    // Gives the machine's lease back, if this session drove it.
    async release(): Promise<void> {
        if (this.computer.driving) await this.computer.machine.releaseControl().catch(() => undefined);
    }

    toolset(): ComputerToolset {
        return new ComputerToolset(this);
    }
}
