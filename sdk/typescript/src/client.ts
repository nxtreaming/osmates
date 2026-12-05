import { ApprovalPendingError, OSMatesError, type ErrorAction } from './errors.ts';
import { CommandLine, type CommandLineOptions, type ToolResult, type Transport } from './transport.ts';
import {
    ExecResult,
    RunResult,
    Screenshot,
    type ActionsResult,
    type Cancellable,
    type JSONObject,
    type JSONValue,
    type MachineStatus,
    type Snapshot,
    type StopResult,
    type Template,
    type TypingResult,
    type Verification,
} from './types.ts';

export type Point = [number, number];
// Pairs of paths: [host, guest] to copy in, [guest, host] to copy out.
export type Paths = Array<[string, string]>;

// A long tool answers within wait_seconds, at most 30, or with its job; job_status waits as long for it.
export const LONG_WAIT = 30;
// What a question on the Mac waits for before it expires (https://osmates.com/docs/sdk), in seconds.
export const APPROVAL_TIMEOUT = 600;
// The longest timeout_seconds vm_exec takes.
export const EXEC_TIMEOUT_LIMIT = 3600;
export const OUTPUT_PAGE = 32768;

// OSMates is asking the person on the Mac whether this program's session may do what a call needs.
export interface Question {
    tool: string;
    message: string;
    actions: ErrorAction[];
}

export interface OSMatesOptions extends CommandLineOptions {
    // By default, `osmates agent call` on this Mac.
    transport?: Transport | undefined;
    // Seconds a call waits for the person's answer before ApprovalPendingError; 0 does not wait.
    approvalTimeout?: number | undefined;
    // Called each time a call waits for the person's answer.
    onQuestion?: ((question: Question) => void) | undefined;
    // The pause between two asks; each ask already waits about 20 seconds in OSMates.
    retryDelayMs?: number | undefined;
}

export interface CallOptions extends Cancellable {
    // Follow a job the tool answers with until its result; default true.
    follow?: boolean | undefined;
}

export interface CreateOptions extends Cancellable {
    // A catalog image such as debian-13, debian-13-desktop, macos or windows, or an arm64 Linux disk image's URL or path.
    image?: string | undefined;
    // A template to clone instead of an image.
    template?: string | undefined;
    // Any other vm_create argument, by its MCP name: cpus, memory_gib, password, installation_media...
    options?: JSONObject | undefined;
}

export interface CloneOptions extends Cancellable {
    snapshot?: string | undefined;
    ephemeral?: boolean | undefined;
    bindToSession?: boolean | undefined;
    preset?: string | undefined;
    egressMode?: string | undefined;
}

export interface ProgramOptions extends Cancellable {
    cwd?: string | undefined;
    env?: Record<string, string> | undefined;
    user?: string | undefined;
    desktop?: boolean | undefined;
}

export interface RunOptions extends ProgramOptions {
    source?: string | undefined;
    snapshot?: string | undefined;
    copyIn?: Paths | undefined;
    copyOut?: Paths | undefined;
    workspace?: Record<string, string> | undefined;
    // Seconds before the program is killed; OSMates' default is 600.
    timeout?: number | undefined;
    queue?: boolean | undefined;
}

export interface ExecOptions extends ProgramOptions {
    stdin?: string | undefined;
    // Seconds before the program is killed, default 600; null runs it with no limit.
    timeout?: number | null | undefined;
    architecture?: string | undefined;
}

function isPendingJob(content: JSONObject): boolean {
    return content['state'] === 'running' && Object.keys(content).every((key) => key === 'job' || key === 'state');
}

function payload(fields: JSONValue | undefined): Uint8Array {
    if (!isObject(fields)) return new Uint8Array();
    const value = typeof fields['guestData'] === 'string' ? fields['guestData'] : '';
    return new Uint8Array(fields['encoding'] === 'base64' ? Buffer.from(value, 'base64') : Buffer.from(value, 'utf8'));
}

function shown(fields: JSONValue | undefined): [number, number] {
    if (!isObject(fields)) return [0, 0];
    return [Number(fields['shown'] ?? 0), Number(fields['bytes'] ?? 0)];
}

function isObject(value: JSONValue | undefined): value is JSONObject {
    return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function list(value: JSONValue | undefined): JSONObject[] {
    return Array.isArray(value) ? value.filter(isObject) : [];
}

function text(value: JSONValue | undefined): string {
    if (typeof value === 'string') return value;
    // A name a guest gave, such as a snapshot's, comes marked as its data.
    if (isObject(value) && typeof value['guestData'] === 'string') return value['guestData'];
    return value === undefined ? '' : String(value);
}

// The tools take no null: an option left out is a key left out.
export function dropUndefined(values: Record<string, JSONValue | null | undefined>): JSONObject {
    const result: JSONObject = {};
    for (const [key, value] of Object.entries(values)) {
        if (value !== undefined && value !== null) result[key] = value;
    }
    return result;
}

function environment(env: Record<string, string> | undefined): string[] | undefined {
    const entries = Object.entries(env ?? {}).map(([key, value]) => `${key}=${value}`);
    return entries.length > 0 ? entries : undefined;
}

export function machineStatus(fields: JSONObject): MachineStatus {
    return { name: text(fields['name']), id: text(fields['id']), state: text(fields['state']), raw: fields };
}

export function template(fields: JSONObject): Template {
    return {
        name: text(fields['name']),
        id: text(fields['id']),
        operatingSystem: text(fields['operatingSystem']),
        raw: fields,
    };
}

export function snapshot(fields: JSONObject): Snapshot {
    return {
        name: text(fields['name']),
        id: text(fields['id']),
        includesMemory: fields['includesMemory'] === true,
        createdAt: text(fields['createdAt']),
        raw: fields,
    };
}

export function verification(fields: JSONValue | undefined): Verification | undefined {
    if (!isObject(fields)) return undefined;
    return { status: text(fields['status']), evidence: text(fields['evidence']) };
}

function pause(milliseconds: number, signal: AbortSignal | undefined): Promise<void> {
    signal?.throwIfAborted();
    if (milliseconds <= 0) return Promise.resolve();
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

export class OSMates {
    readonly transport: Transport;
    readonly approvalTimeout: number;
    readonly #onQuestion: ((question: Question) => void) | undefined;
    readonly #retryDelay: number;

    constructor(options: OSMatesOptions = {}) {
        this.transport = options.transport ?? new CommandLine(options);
        this.approvalTimeout = options.approvalTimeout ?? APPROVAL_TIMEOUT;
        this.#onQuestion = options.onQuestion;
        this.#retryDelay = options.retryDelayMs ?? 1000;
    }

    // The same call again finds the open question on the Mac and waits for the person's answer.
    async callResult(tool: string, args: JSONObject = {}, options: CallOptions = {}): Promise<ToolResult> {
        const { signal } = options;
        const deadline = Date.now() + this.approvalTimeout * 1000;
        let result: ToolResult;
        for (;;) {
            try {
                result = await this.transport.call(tool, args, { signal });
                break;
            } catch (error) {
                if (!(error instanceof ApprovalPendingError) || Date.now() >= deadline) throw error;
                this.#onQuestion?.({ tool, message: error.message, actions: error.actions });
                await pause(this.#retryDelay, signal);
            }
        }
        while ((options.follow ?? true) && isPendingJob(result.content)) {
            const job = String(result.content['job']);
            try {
                result = await this.callResult(
                    'job_status',
                    { job, wait_seconds: LONG_WAIT },
                    { follow: false, signal },
                );
            } catch (error) {
                if (signal?.aborted) await this.transport.call('job_cancel', { job }).catch(() => undefined);
                throw error;
            }
        }
        return result;
    }

    async call(tool: string, args: JSONObject = {}, options: CallOptions = {}): Promise<JSONObject> {
        return (await this.callResult(tool, args, options)).content;
    }

    async machines(options: Cancellable & { includeStopped?: boolean | undefined } = {}): Promise<MachineStatus[]> {
        const content = await this.call('vm_list', { include_stopped: options.includeStopped ?? true }, options);
        return list(content['machines']).map(machineStatus);
    }

    async templates(options: Cancellable = {}): Promise<Template[]> {
        const content = await this.call('vm_list', { include_stopped: true }, options);
        return list(content['templates']).map(template);
    }

    machine(name: string): Machine {
        return new Machine(this, name);
    }

    async create(name: string, options: CreateOptions = {}): Promise<Machine> {
        if (options.template !== undefined) {
            if (options.image !== undefined) throw new TypeError('Give an image or a template, not both.');
            return this.clone(options.template, name, { signal: options.signal });
        }
        const content = await this.call(
            'vm_create',
            dropUndefined({ wait_seconds: LONG_WAIT, name, image: options.image, ...options.options }),
            options,
        );
        return new Machine(this, text(content['name'] ?? name));
    }

    // A source left out clones the template for agents.
    async clone(source: string | undefined, name: string, options: CloneOptions = {}): Promise<Machine> {
        const content = await this.call(
            'vm_clone',
            dropUndefined({
                source,
                name,
                snapshot: options.snapshot,
                ephemeral: options.ephemeral,
                bind_to_session: options.bindToSession,
                preset: options.preset,
                egress_mode: options.egressMode,
            }),
            options,
        );
        return new Machine(this, text(content['name'] ?? name));
    }

    // Runs a program in a throwaway clone that OSMates deletes whatever happens.
    async run(argv: string[], options: RunOptions = {}): Promise<RunResult> {
        const content = await this.call(
            'vm_run',
            dropUndefined({
                argv,
                source: options.source,
                snapshot: options.snapshot,
                copy_in: options.copyIn?.map(([host, guest]) => ({ host_path: host, guest_path: guest })),
                copy_out: options.copyOut?.map(([guest, host]) => ({ guest_path: guest, host_path: host })),
                workspace: options.workspace,
                cwd: options.cwd,
                env: environment(options.env),
                user: options.user,
                desktop: options.desktop,
                timeout_seconds: options.timeout,
                queue: options.queue,
                wait_seconds: LONG_WAIT,
            }),
            options,
        );
        const [stdout, stderr] = await this.fullOutput(content, options);
        return new RunResult(content, stdout, stderr);
    }

    async jobStatus(
        job: string,
        options: Cancellable & { waitSeconds?: number | undefined } = {},
    ): Promise<JSONObject> {
        return this.call('job_status', { job, wait_seconds: options.waitSeconds ?? 0 }, { ...options, follow: false });
    }

    async cancelJob(job: string, options: Cancellable = {}): Promise<JSONObject> {
        return this.call('job_cancel', { job }, options);
    }

    async fullOutput(content: JSONObject, options: Cancellable = {}): Promise<[Uint8Array, Uint8Array]> {
        return [await this.#stream(content, 'stdout', options), await this.#stream(content, 'stderr', options)];
    }

    // A result shows at most 16 KiB of a stream, and none after a cancel; job_output reads the rest.
    async #stream(content: JSONObject, stream: 'stdout' | 'stderr', options: Cancellable): Promise<Uint8Array> {
        const fields = content[stream];
        const chunks = [payload(fields)];
        let [offset, total] = shown(fields);
        const known = isObject(fields);
        const job = content['job'];
        while (typeof job === 'string' && job !== '' && (offset < total || !known)) {
            const page = await this.call(
                'job_output',
                { job, stream, offset, max_bytes: OUTPUT_PAGE },
                { ...options, follow: false },
            );
            chunks.push(payload(page['data']));
            const following = typeof page['nextOffset'] === 'number' ? page['nextOffset'] : offset;
            if (following <= offset || page['end'] === true) break;
            offset = following;
        }
        return new Uint8Array(Buffer.concat(chunks));
    }
}

export interface ScreenshotOptions extends Cancellable {
    maxLongEdge?: number | undefined;
    format?: 'png' | 'jpeg' | undefined;
    region?: [number, number, number, number] | undefined;
    coordinateSpace?: string | undefined;
    screenshotWidth?: number | undefined;
}

export interface ActionsOptions extends Cancellable {
    frameId?: string | undefined;
    coordinateSpace?: string | undefined;
    screenshotWidth?: number | undefined;
    screenshotAfter?: boolean | undefined;
    maxLongEdge?: number | undefined;
    format?: 'png' | 'jpeg' | undefined;
}

export interface ClickOptions extends ActionsOptions {
    button?: string | undefined;
    count?: number | undefined;
    // Modifiers held during the click, as 'shift+ctrl' or ['shift', 'ctrl'].
    holding?: string | string[] | undefined;
}

function modifiers(holding: string | string[] | undefined): string[] | undefined {
    if (holding === undefined || holding.length === 0) return undefined;
    return typeof holding === 'string' ? holding.split('+') : [...holding];
}

const clicks: Record<number, string> = { 1: 'click', 2: 'double_click', 3: 'triple_click' };

// One machine, by its name or identifier. Nothing is read until a method runs.
export class Machine {
    readonly client: OSMates;
    readonly name: string;

    constructor(client: OSMates, name: string) {
        this.client = client;
        this.name = name;
    }

    #call(
        tool: string,
        args: Record<string, JSONValue | null | undefined> = {},
        options: CallOptions = {},
    ): Promise<JSONObject> {
        return this.client.call(tool, { vm: this.name, ...dropUndefined(args) }, options);
    }

    info(options: Cancellable = {}): Promise<JSONObject> {
        return this.#call('vm_info', {}, options);
    }

    async status(options: Cancellable = {}): Promise<MachineStatus> {
        const status = (await this.info(options))['status'];
        return machineStatus(isObject(status) ? status : {});
    }

    async start(
        options: Cancellable & {
            openWindow?: boolean | undefined;
            waitFor?: 'running' | 'agent' | undefined;
            queue?: boolean | undefined;
            network?: boolean | undefined;
            recovery?: boolean | undefined;
        } = {},
    ): Promise<MachineStatus> {
        const content = await this.client.call(
            'vm_start',
            dropUndefined({
                name: this.name,
                open_window: options.openWindow,
                wait_for: options.waitFor,
                queue: options.queue,
                network: options.network,
                recovery: options.recovery,
                wait_seconds: LONG_WAIT,
            }),
            options,
        );
        return machineStatus(content);
    }

    // Asks the guest to shut down and returns at once; a guest still running 30 seconds later is turned off.
    async stop(
        options: Cancellable & { force?: boolean | undefined; discardMemory?: boolean | undefined } = {},
    ): Promise<StopResult> {
        const content = await this.#call(
            'vm_stop',
            { force: options.force, discard_memory: options.discardMemory },
            options,
        );
        return {
            outcome: text(content['outcome']),
            detail: typeof content['detail'] === 'string' ? content['detail'] : undefined,
        };
    }

    // Deletes the machine with its disk and snapshots. This cannot be undone.
    async delete(options: Cancellable = {}): Promise<void> {
        await this.#call('vm_delete', { wait_seconds: LONG_WAIT }, options);
    }

    async snapshot(
        name?: string,
        options: Cancellable & { includeMemory?: boolean | undefined } = {},
    ): Promise<Snapshot> {
        const content = await this.#call(
            'vm_snapshot',
            { name, include_memory: options.includeMemory, wait_seconds: LONG_WAIT },
            options,
        );
        return snapshot(content);
    }

    async snapshots(options: Cancellable = {}): Promise<Snapshot[]> {
        const content = await this.#call('vm_snapshots', {}, options);
        return list(content['snapshots']).map((item) => snapshot(isObject(item['record']) ? item['record'] : {}));
    }

    // Everything the machine wrote since the snapshot is lost.
    revert(snapshotName: string, options: Cancellable = {}): Promise<JSONObject> {
        return this.#call('vm_revert', { snapshot: snapshotName, wait_seconds: LONG_WAIT }, options);
    }

    clone(name: string, options: CloneOptions = {}): Promise<Machine> {
        return this.client.clone(this.name, name, options);
    }

    // Runs a program in the running machine and returns its status and whole output. No shell reads argv.
    async exec(argv: string[], options: ExecOptions = {}): Promise<ExecResult> {
        const timeout = options.timeout === undefined ? 600 : options.timeout;
        // Without a limit, or past what vm_exec takes, the program runs as a background job that this call follows.
        const limited = timeout !== null && timeout <= EXEC_TIMEOUT_LIMIT;
        const args = {
            argv,
            cwd: options.cwd,
            env: environment(options.env),
            user: options.user,
            stdin: options.stdin,
            desktop: options.desktop,
            architecture: options.architecture,
            timeout_seconds: limited ? Math.max(1, Math.ceil(timeout)) : undefined,
        };
        let content: JSONObject;
        if (limited) {
            content = await this.#call('vm_exec', { ...args, wait_seconds: LONG_WAIT }, options);
        } else {
            const started = await this.#call('vm_exec', { ...args, background: true }, { ...options, follow: false });
            content = await this.#follow(String(started['job']), timeout, options);
        }
        const [stdout, stderr] = await this.client.fullOutput(content, options);
        return new ExecResult(content, stdout, stderr);
    }

    async #follow(job: string, timeout: number | null, options: Cancellable): Promise<JSONObject> {
        const deadline = timeout === null ? undefined : Date.now() + timeout * 1000;
        for (;;) {
            let content: JSONObject;
            try {
                content = await this.client.jobStatus(job, { waitSeconds: LONG_WAIT, signal: options.signal });
            } catch (error) {
                if (options.signal?.aborted) await this.client.cancelJob(job).catch(() => undefined);
                throw error;
            }
            if (!isPendingJob(content)) return content;
            if (deadline !== undefined && Date.now() >= deadline) {
                await this.client.cancelJob(job);
                try {
                    content = await this.client.jobStatus(job, { waitSeconds: LONG_WAIT });
                } catch (error) {
                    if (!(error instanceof OSMatesError)) throw error;
                    content = { job };
                }
                return { ...content, timedOut: true };
            }
        }
    }

    async screenshot(options: ScreenshotOptions = {}): Promise<Screenshot> {
        const result = await this.client.callResult(
            'screen_capture',
            dropUndefined({
                vm: this.name,
                max_long_edge: options.maxLongEdge,
                format: options.format,
                region: options.region,
                coordinate_space: options.coordinateSpace,
                screenshot_width: options.screenshotWidth,
            }),
            options,
        );
        const image = result.images[0];
        if (image === undefined)
            throw new OSMatesError('screen_capture returned no image.', { tool: 'screen_capture' });
        return new Screenshot(result.content, image);
    }

    waitScreen(
        options: Cancellable & {
            until?: 'changed' | 'stable' | undefined;
            timeout?: number | undefined;
            quietMs?: number | undefined;
            sinceFrame?: string | undefined;
        } = {},
    ): Promise<JSONObject> {
        return this.#call(
            'screen_wait',
            {
                until: options.until,
                timeout_seconds: options.timeout,
                quiet_ms: options.quietMs,
                since_frame: options.sinceFrame,
                screenshot: false,
            },
            options,
        );
    }

    // Takes Anthropic's, OpenAI's and Gemini's computer action names and arguments as they are.
    async actions(actions: JSONObject[], options: ActionsOptions = {}): Promise<ActionsResult> {
        const result = await this.client.callResult(
            'input_actions',
            dropUndefined({
                vm: this.name,
                actions,
                frame_id: options.frameId,
                coordinate_space: options.coordinateSpace,
                screenshot_width: options.screenshotWidth,
                screenshot_after: options.screenshotAfter,
                max_long_edge: options.maxLongEdge,
                format: options.format,
            }),
            options,
        );
        const { content, images } = result;
        const cursor = content['cursor'];
        const shots = list(content['screenshots']);
        return {
            performed: typeof content['performed'] === 'number' ? content['performed'] : 0,
            verification: verification(content['verification']),
            cursor: isObject(cursor) ? [Number(cursor['x']), Number(cursor['y'])] : undefined,
            screenshots: images.flatMap((image, index) => {
                const fields = shots[index];
                return fields === undefined ? [] : [new Screenshot(fields, image)];
            }),
            raw: content,
        };
    }

    click(x: number, y: number, options: ClickOptions = {}): Promise<ActionsResult> {
        const { button, count = 1, holding, ...rest } = options;
        const name = clicks[count];
        if (name === undefined) throw new RangeError('count is 1, 2 or 3.');
        return this.actions(
            [dropUndefined({ action: name, coordinate: [x, y], button, keys: modifiers(holding) })],
            rest,
        );
    }

    move(x: number, y: number, options: ActionsOptions = {}): Promise<ActionsResult> {
        return this.actions([{ action: 'mouse_move', coordinate: [x, y] }], options);
    }

    drag(
        points: Point[],
        options: ActionsOptions & { holding?: string | string[] | undefined } = {},
    ): Promise<ActionsResult> {
        const { holding, ...rest } = options;
        if (points.length < 2) throw new RangeError('A drag needs at least two points.');
        const path = points.map(([x, y]) => ({ x, y }));
        return this.actions([dropUndefined({ action: 'left_click_drag', path, keys: modifiers(holding) })], rest);
    }

    // dx and dy count wheel notches, as `osmates agent scroll` does; input_actions takes 100 pixels a notch.
    scroll(
        x: number,
        y: number,
        options: ActionsOptions & { dx?: number | undefined; dy?: number | undefined } = {},
    ): Promise<ActionsResult> {
        const { dx = 0, dy = 0, ...rest } = options;
        return this.actions([{ action: 'scroll', coordinate: [x, y], scroll_x: dx * 100, scroll_y: dy * 100 }], rest);
    }

    // Each key in order, a combination joined by +: key('ctrl+s'), key(['ctrl+a', 'Delete']).
    key(
        keys: string | string[],
        options: ActionsOptions & { repeat?: number | undefined } = {},
    ): Promise<ActionsResult> {
        const { repeat = 1, ...rest } = options;
        const names = typeof keys === 'string' ? [keys] : keys;
        if (names.length === 0) throw new RangeError('Name at least one key, such as ctrl+c.');
        return this.actions(
            names.map((key) => dropUndefined({ action: 'key', text: key, repeat: repeat === 1 ? undefined : repeat })),
            rest,
        );
    }

    async typeText(
        textToType: string,
        options: Cancellable & { submit?: boolean | undefined; method?: 'auto' | 'keys' | 'paste' | undefined } = {},
    ): Promise<TypingResult> {
        const content = await this.#call(
            'type_text',
            { text: textToType, submit: options.submit, method: options.method },
            options,
        );
        return { method: text(content['method']), verification: verification(content['verification']) };
    }

    resize(
        width: number,
        height: number,
        options: Cancellable & { scale?: number | undefined } = {},
    ): Promise<JSONObject> {
        return this.#call('vm_resize', { width, height, scale: options.scale }, options);
    }

    push(
        hostPath: string,
        guestPath: string,
        options: Cancellable & { owner?: string | undefined } = {},
    ): Promise<JSONObject> {
        return this.#call(
            'vm_push',
            { host_path: hostPath, guest_path: guestPath, owner: options.owner, wait_seconds: LONG_WAIT },
            options,
        );
    }

    pull(guestPath: string, hostPath: string, options: Cancellable = {}): Promise<JSONObject> {
        return this.#call('vm_pull', { guest_path: guestPath, host_path: hostPath, wait_seconds: LONG_WAIT }, options);
    }

    egress(args: JSONObject, options: Cancellable = {}): Promise<JSONObject> {
        return this.#call('vm_egress', args, options);
    }

    acquireControl(
        options: Cancellable & { minutes?: number | undefined; waitSeconds?: number | undefined } = {},
    ): Promise<JSONObject> {
        return this.#call('control_acquire', { minutes: options.minutes, wait_seconds: options.waitSeconds }, options);
    }

    releaseControl(options: Cancellable = {}): Promise<JSONObject> {
        return this.#call('control_release', {}, options);
    }
}
