import type { ErrorKind } from '../src/errors.ts';
import { FakeTransport, PNG, failure as failed, screenshot } from '../src/testing.ts';
import type { Image, ToolResult } from '../src/transport.ts';
import type { JSONObject } from '../src/types.ts';

export { FakeTransport };

export const png: Image = { mediaType: 'image/png', data: PNG };

export function result(content: JSONObject, images: Image[] = []): ToolResult {
    return { content, images };
}

export function failure(code: string, kind: ErrorKind = 'failed', message = `${code} happened.`): Error {
    return failed(code, { kind, message });
}

export function capture(fields: JSONObject = {}): ToolResult {
    const shot = screenshot(1280, 800, { frameId: 'frame-1', scale: 2 });
    return { content: { ...shot.content, ...fields }, images: shot.images };
}

export const performed = (status = 'verified'): ToolResult =>
    result({ performed: 1, verification: { status, evidence: 'The screen changed.' } });
