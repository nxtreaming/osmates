import {
    BetaAbstractComputerToolset20260801,
    ToolError,
    type BetaComputerConfirmCallable,
    type BetaComputerCursorPositionResult,
    type BetaComputerMemberResult,
    type BetaScreenshotResult,
    type BetaToolConfigs,
    type BetaToolsetCallContext,
} from '@anthropic-ai/sdk/helpers/beta/toolsets';
import type {
    BetaComputerMemberInput,
    BetaComputerMemberName,
    BetaComputerToolsetConfigs,
} from '@anthropic-ai/sdk/resources/beta';

import { OSMates, type Machine } from './client.ts';
import { Computer, ComputerError, HostApproval, present } from './computer.ts';
import type { Screenshot } from './types.ts';

// @anthropic-ai/sdk 1.8.0, src/helpers/beta/toolsets/computer.ts: confirm runs before each member, execute serves all.

export interface OSMatesComputerOptions {
    client?: OSMates | undefined;
    maxLongEdge?: number | undefined;
    imageFormat?: 'png' | 'jpeg' | undefined;
    // Give the machine's lease back when the toolset closes, if this session drove it.
    releaseOnClose?: boolean | undefined;
    configs?: BetaComputerToolsetConfigs | undefined;
    toolConfigs?: BetaToolConfigs | undefined;
    // Your own check, run before OSMates'; anything but true declines the call without reaching OSMates.
    confirm?: BetaComputerConfirmCallable | undefined;
}

function image(shot: Screenshot): BetaScreenshotResult {
    return { data: shot.base64(), mediaType: shot.mediaType };
}

async function result(
    computer: Computer,
    name: BetaComputerMemberName,
    input: BetaComputerMemberInput,
    signal: AbortSignal | undefined,
): Promise<BetaComputerMemberResult> {
    const fields = present(input);
    switch (name) {
        case 'screenshot':
            return image(await computer.screenshot(signal));
        case 'zoom': {
            const region = fields['region'];
            return image(await computer.zoom(Array.isArray(region) ? region.map(Number) : [], signal));
        }
        case 'cursor_position': {
            const [x, y] = await computer.cursorPosition(signal);
            return { x, y } satisfies BetaComputerCursorPositionResult;
        }
        case 'type':
            return (await computer.type(String(fields['text'] ?? ''), signal)) || undefined;
        case 'wait':
            await computer.wait(Number(fields['duration'] ?? 0), signal);
            return undefined;
        default:
            return (
                Computer.line((await computer.perform({ ...fields, action: name }, signal)).verification) || undefined
            );
    }
}

// confirm sends each member call to OSMates, which asks the person on the Mac when the session may not yet do it.
export class OSMatesComputer extends BetaAbstractComputerToolset20260801 {
    readonly computer: Computer;
    readonly releaseOnClose: boolean;
    readonly #approval: HostApproval<object, BetaComputerMemberResult>;

    constructor(machine: Machine | string, options: OSMatesComputerOptions = {}) {
        const target = typeof machine === 'string' ? (options.client ?? new OSMates()).machine(machine) : machine;
        const computer = new Computer(target, { maxLongEdge: options.maxLongEdge, imageFormat: options.imageFormat });
        // The SDK hands confirm and execute the same input object of one call.
        const approval = new HostApproval<object, BetaComputerMemberResult>((a, b) => a === b);
        const check = options.confirm;
        super({
            configs: options.configs,
            toolConfigs: options.toolConfigs,
            confirm: async (ctx) => {
                if (check !== undefined && (await check(ctx)) !== true) return false;
                const signal = ctx.signal ?? undefined;
                const refusal = await approval.ask(
                    ctx.input,
                    () => result(computer, ctx.member, ctx.input, signal),
                    signal,
                );
                if (refusal !== undefined) throw new ToolError(refusal.phrase);
                return true;
            },
        });
        this.computer = computer;
        this.releaseOnClose = options.releaseOnClose ?? true;
        this.#approval = approval;
    }

    protected override async execute(
        ctx: BetaToolsetCallContext,
        name: BetaComputerMemberName,
        input: BetaComputerMemberInput,
    ): Promise<BetaComputerMemberResult> {
        try {
            return await this.#approval.take(input, () => result(this.computer, name, input, ctx.signal ?? undefined));
        } catch (error) {
            if (error instanceof ComputerError) throw new ToolError(error.phrase);
            throw error;
        }
    }

    override async close(): Promise<void> {
        await super.close();
        if (this.releaseOnClose && this.computer.driving) {
            await this.computer.machine.releaseControl().catch(() => undefined);
        }
    }
}
