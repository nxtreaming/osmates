export type JSONValue = string | number | boolean | JSONValue[] | JSONObject;
export type JSONObject = { [key: string]: JSONValue };

export interface Cancellable {
    signal?: AbortSignal | undefined;
}

export type MediaType = 'image/png' | 'image/jpeg';

// Each result keeps what OSMates returned as `raw`: objects gain fields between releases.
export interface MachineStatus {
    name: string;
    id: string;
    state: string;
    raw: JSONObject;
}

export interface Template {
    name: string;
    id: string;
    operatingSystem: string;
    raw: JSONObject;
}

export interface Snapshot {
    name: string;
    id: string;
    includesMemory: boolean;
    createdAt: string;
    raw: JSONObject;
}

export interface Verification {
    status: string;
    evidence: string;
}

export interface ActionsResult {
    performed: number;
    verification: Verification | undefined;
    cursor: [number, number] | undefined;
    screenshots: Screenshot[];
    raw: JSONObject;
}

export interface TypingResult {
    method: string;
    verification: Verification | undefined;
}

export interface StopResult {
    outcome: string;
    detail: string | undefined;
}

export class Screenshot {
    readonly data: Uint8Array;
    readonly mediaType: MediaType;
    readonly width: number;
    readonly height: number;
    readonly frameId: string | undefined;
    readonly displayWidth: number;
    readonly displayHeight: number;
    // Display pixels per image pixel.
    readonly scale: number;
    readonly region: [number, number, number, number] | undefined;

    constructor(fields: JSONObject, image: { data: Uint8Array; mediaType: MediaType }) {
        const number = (key: string, otherwise: number): number => {
            const value = fields[key];
            return typeof value === 'number' ? value : otherwise;
        };
        const frameId = fields['frameId'];
        const region = fields['region'];
        this.data = image.data;
        this.mediaType = image.mediaType;
        this.width = number('width', 0);
        this.height = number('height', 0);
        this.frameId = typeof frameId === 'string' ? frameId : undefined;
        this.displayWidth = number('displayWidth', 0);
        this.displayHeight = number('displayHeight', 0);
        this.scale = number('scale', 1);
        this.region =
            Array.isArray(region) && region.length === 4 && region.every((value) => typeof value === 'number')
                ? (region as [number, number, number, number])
                : undefined;
    }

    base64(): string {
        return Buffer.from(this.data).toString('base64');
    }

    dataURL(): string {
        return `data:${this.mediaType};base64,${this.base64()}`;
    }
}

export class ExecResult {
    // Undefined when a signal ended the program, or it was cancelled.
    readonly exitCode: number | undefined;
    readonly stdout: Uint8Array;
    readonly stderr: Uint8Array;
    readonly timedOut: boolean;
    readonly signal: number | undefined;
    readonly job: string;
    readonly raw: JSONObject;

    constructor(content: JSONObject, stdout: Uint8Array, stderr: Uint8Array) {
        const exitCode = content['exitCode'];
        const signal = content['signal'];
        this.exitCode = typeof exitCode === 'number' ? exitCode : undefined;
        this.stdout = stdout;
        this.stderr = stderr;
        this.timedOut = content['timedOut'] === true;
        this.signal = typeof signal === 'number' ? signal : undefined;
        this.job = typeof content['job'] === 'string' ? content['job'] : '';
        this.raw = content;
    }

    get ok(): boolean {
        return this.exitCode === 0 && !this.timedOut && this.signal === undefined;
    }

    get stdoutText(): string {
        return new TextDecoder().decode(this.stdout);
    }

    get stderrText(): string {
        return new TextDecoder().decode(this.stderr);
    }
}

export class RunResult extends ExecResult {
    // The throwaway clone, deleted by the time this returns, and the machine it was cloned from.
    readonly clone: string;
    readonly machine: string;

    constructor(content: JSONObject, stdout: Uint8Array, stderr: Uint8Array) {
        super(content, stdout, stderr);
        this.clone = typeof content['clone'] === 'string' ? content['clone'] : '';
        this.machine = typeof content['machine'] === 'string' ? content['machine'] : '';
    }
}
