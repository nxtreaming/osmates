import type { JSONObject, JSONValue } from './types.ts';

// The `code` values docs/reference/api.json lists; test/errors.test.ts keeps the two the same.
export const ERROR_CODES: ReadonlySet<string> = new Set([
    'accountFileRefused',
    'accountKeychainUnavailable',
    'accountMacHeldOffline',
    'accountMacLimit',
    'accountSignInFailed',
    'accountSignInRequired',
    'accountUnavailable',
    'accountUnreachable',
    'agentSandbox',
    'alreadyRunning',
    'ambiguousSnapshot',
    'ambiguousMachine',
    'ambiguousUSBDevice',
    'approvalExpired',
    'approvalPending',
    'approvalRefused',
    'auditUnavailable',
    'cannotSuspend',
    'clipboardChanged',
    'clipboardLeftOut',
    'clipboardNotOnThisGuest',
    'clipboardWithheld',
    'compactingRunningMachine',
    'controlEnded',
    'controlFailed',
    'controlHeld',
    'controlPausedByPerson',
    'controlRefusedForMicrophone',
    'creationExists',
    'credentialExists',
    'credentialHostNotAllowed',
    'credentialKeychainFailed',
    'credentialNeedsAllowlist',
    'credentialNotGranted',
    'credentialTrustUnavailable',
    'credentialsStillGranted',
    'deviceNotAllowed',
    'deviceProtocolMismatch',
    'discHeldByGuest',
    'discNotNow',
    'discUnavailable',
    'diskBeingCompacted',
    'diskBeingGrown',
    'diskGrowsWhileStopped',
    'diskGrowthNeedsClones',
    'diskLayoutNotGrowable',
    'diskNotGrowable',
    'displayNotDrawn',
    'displayUnavailable',
    'editionRequired',
    'egressAllowlistNeedsSpec',
    'exportRefused',
    'firmwareUpdate',
    'fixedAddressRefused',
    'forwardUnavailable',
    'fragmentedDiskWhileRunning',
    'frameOutdated',
    'gitUnavailable',
    'guestAccessibilityNotAllowed',
    'guestAgentBusy',
    'guestAgentNeverAnswered',
    'guestAgentSilent',
    'guestAgentStalled',
    'guestAgentUnavailable',
    'guestConnectFailed',
    'guestFeatureUnavailable',
    'guestInputClosed',
    'guestNotSignedIn',
    'guestOutputDiscarded',
    'guestProcessLost',
    'guestPromptShows',
    'guestRequestFailed',
    'guestScreenLocked',
    'hardwareModelUnsupported',
    'identifierNotKept',
    'imageCacheRefused',
    'imageChanged',
    'imageChecksumRequired',
    'imageTransfer',
    'imageUnavailable',
    'importRefused',
    'inputNotSent',
    'installationEnded',
    'installationFailed',
    'installationFileNeeded',
    'installationMediaRefused',
    'insufficientSpace',
    'invalidCredential',
    'invalidEgressRule',
    'invalidForward',
    'invalidGuestRequest',
    'invalidInput',
    'invalidMachineName',
    'invalidShare',
    'invalidSpecification',
    'jobCancelled',
    'launchFailed',
    'loginScreenKeptKeys',
    'macOSMachineLimit',
    'macOSUpdate',
    'machineBeingDeleted',
    'machineBeingMoved',
    'machineBeingReverted',
    'machineExists',
    'machineIdentifierInUse',
    'machineInUse',
    'machineIsTemplate',
    'machineNotRunning',
    'machineOffline',
    'machinePaused',
    'machineRequestRefused',
    'machineRunning',
    'machineStopping',
    'machineSuspended',
    'managedByOrganization',
    'mediaUnreadable',
    'memoryNotSaved',
    'networkNameTaken',
    'networkUnavailable',
    'noAgentTemplate',
    'noDiscDrive',
    'noEgressLog',
    'noPassword',
    'noSuchCredential',
    'noSuchElementRead',
    'noSuchGuestProcess',
    'noSuchGuestTunnel',
    'noSuchJob',
    'noSuchMachine',
    'noSuchRecording',
    'noSuchSnapshot',
    'noSuchUSBDevice',
    'noWorkspace',
    'notATemplate',
    'notPaused',
    'notPausedByPerson',
    'notPermitted',
    'notThisSessionsJob',
    'notThisSessionsProcess',
    'notTypeable',
    'nothingToStartFrom',
    'openAccessWithCredentials',
    'otherBuild',
    'previousWorkerRunning',
    'recoveryRefused',
    'remoteTokenRefused',
    'remoteUnavailable',
    'remoteViewUnavailable',
    'restoreImageRefused',
    'rosettaNeededBySavedMemory',
    'rosettaNotOnThisMachine',
    'secureBootNeedsSignedLoader',
    'serviceUnreachable',
    'sessionSnapshotChanged',
    'settingNeedsStoppedMachine',
    'settingOutOfRange',
    'shareUnavailable',
    'shortcutsNotOnThisGuest',
    'snapshotFailed',
    'snapshotNameInUse',
    'soundNotOnThisMachine',
    'sshHostKeyChanged',
    'sshHostKeysUnreadable',
    'sshUnavailable',
    'staleElement',
    'storageFailed',
    'suspensionNotRestored',
    'suspensionUnreadable',
    'templateRefused',
    'unknownImage',
    'unknownMachine',
    'unsupportedImage',
    'updatePending',
    'usbDeviceNotAttached',
    'usbDeviceNotRemembered',
    'usbDeviceRefused',
    'usbNotNow',
    'videoRefused',
    'volumeFilled',
    'volumeRefused',
    'workerNotAnswering',
    'workerNotReady',
    'workspaceRefused',
]);

export const ERROR_KINDS = ['failed', 'temporary', 'wrongInput'] as const;
export type ErrorKind = (typeof ERROR_KINDS)[number];

export interface ErrorCall {
    tool: string;
    arguments: JSONObject;
}

// A step that may fix the failure. A call runs as `osmates agent call <tool> '<arguments>'`.
export class ErrorAction {
    readonly purpose: string;
    readonly destructive: boolean;
    readonly calls: ErrorCall[];
    readonly needs: string[];
    readonly url: string | undefined;

    constructor(fields: JSONObject) {
        this.purpose = typeof fields['purpose'] === 'string' ? fields['purpose'] : '';
        this.destructive = fields['destructive'] === true;
        this.calls = Array.isArray(fields['calls']) ? (fields['calls'] as unknown as ErrorCall[]) : [];
        this.needs = Array.isArray(fields['needs']) ? fields['needs'].filter((need) => typeof need === 'string') : [];
        this.url = typeof fields['url'] === 'string' ? fields['url'] : undefined;
    }
}

export interface ErrorOptions {
    code?: string | undefined;
    kind?: ErrorKind | undefined;
    actions?: JSONObject[] | undefined;
    tool?: string | undefined;
    job?: string | undefined;
    state?: string | undefined;
    // What a failed check printed beside its error.
    result?: JSONObject | undefined;
    exitStatus?: number | undefined;
}

export class OSMatesError extends Error {
    readonly code: string | undefined;
    readonly kind: ErrorKind;
    readonly actions: ErrorAction[];
    readonly tool: string | undefined;
    readonly job: string | undefined;
    readonly state: string | undefined;
    readonly result: JSONObject | undefined;
    readonly exitStatus: number | undefined;

    constructor(message: string, options: ErrorOptions = {}) {
        super(message);
        this.name = new.target.name;
        this.code = options.code;
        this.kind = options.kind ?? 'failed';
        this.actions = (options.actions ?? []).map((action) => new ErrorAction(action));
        this.tool = options.tool;
        this.job = options.job;
        this.state = options.state;
        this.result = options.result;
        this.exitStatus = options.exitStatus;
    }

    // The same call may work later.
    get temporary(): boolean {
        return this.kind === 'temporary';
    }

    get wrongInput(): boolean {
        return this.kind === 'wrongInput';
    }
}

// The command line was wrong (exit status 64): this SDK and the installed osmates disagree.
export class CommandLineError extends OSMatesError {}
export class OSMatesNotFoundError extends OSMatesError {}
// osmates answered in a way this SDK cannot read.
export class ProtocolError extends OSMatesError {}
// A signal or the call's timeout ended the command.
export class InterruptedCallError extends OSMatesError {}
// A check that failed after printing its result, which `result` holds.
export class CheckFailedError extends OSMatesError {}
// OSMates is asking the person on the Mac; the same call goes ahead once they allow it.
export class ApprovalPendingError extends OSMatesError {}
export class ApprovalRefusedError extends OSMatesError {}
export class ApprovalExpiredError extends OSMatesError {}
export class NotPermittedError extends OSMatesError {}
export class ControlHeldError extends OSMatesError {}
export class ControlPausedError extends OSMatesError {}
export class ControlEndedError extends OSMatesError {}
export class NoSuchMachineError extends OSMatesError {}
export class NoSuchSnapshotError extends OSMatesError {}
export class NoSuchJobError extends OSMatesError {}
export class MachineExistsError extends OSMatesError {}
export class MachineNotRunningError extends OSMatesError {}
export class MachineRunningError extends OSMatesError {}
export class FrameOutdatedError extends OSMatesError {}
export class GuestAgentUnavailableError extends OSMatesError {}
export class GuestScreenLockedError extends OSMatesError {}
export class EditionError extends OSMatesError {}
export class MachineLimitError extends OSMatesError {}
export class InvalidInputError extends OSMatesError {}
export class JobCancelledError extends OSMatesError {}
export class OtherBuildError extends OSMatesError {}

export const CODE_ERRORS: Readonly<Record<string, typeof OSMatesError>> = {
    approvalPending: ApprovalPendingError,
    approvalRefused: ApprovalRefusedError,
    approvalExpired: ApprovalExpiredError,
    notPermitted: NotPermittedError,
    controlHeld: ControlHeldError,
    controlPausedByPerson: ControlPausedError,
    controlEnded: ControlEndedError,
    noSuchMachine: NoSuchMachineError,
    unknownMachine: NoSuchMachineError,
    noSuchSnapshot: NoSuchSnapshotError,
    noSuchJob: NoSuchJobError,
    machineExists: MachineExistsError,
    machineNotRunning: MachineNotRunningError,
    machineRunning: MachineRunningError,
    alreadyRunning: MachineRunningError,
    frameOutdated: FrameOutdatedError,
    guestAgentUnavailable: GuestAgentUnavailableError,
    guestAgentNeverAnswered: GuestAgentUnavailableError,
    guestAgentSilent: GuestAgentUnavailableError,
    guestAgentStalled: GuestAgentUnavailableError,
    guestScreenLocked: GuestScreenLockedError,
    editionRequired: EditionError,
    macOSMachineLimit: MachineLimitError,
    invalidInput: InvalidInputError,
    jobCancelled: JobCancelledError,
    otherBuild: OtherBuildError,
};

function isObject(value: JSONValue | undefined): value is JSONObject {
    return typeof value === 'object' && value !== null && !Array.isArray(value);
}

// The error a failed tool printed: `{"error": {code, kind, message, actions}}`, with `job` and `state` for a job's.
export function errorFrom(
    payload: JSONObject,
    options: { tool?: string | undefined; result?: JSONObject | undefined; exitStatus?: number | undefined } = {},
): OSMatesError {
    const { tool, result, exitStatus } = options;
    const error = payload['error'];
    if (!isObject(error)) {
        return new ProtocolError(`${tool ?? 'osmates'} failed without an error object.`, { tool, exitStatus });
    }
    const code = typeof error['code'] === 'string' ? error['code'] : undefined;
    const kind = (ERROR_KINDS as readonly JSONValue[]).includes(error['kind'] ?? '')
        ? (error['kind'] as ErrorKind)
        : 'failed';
    const message =
        typeof error['message'] === 'string' && error['message'] ? error['message'] : 'OSMates could not do it.';
    let type = (code !== undefined && Object.hasOwn(CODE_ERRORS, code) ? CODE_ERRORS[code] : undefined) ?? OSMatesError;
    if (result !== undefined && type === OSMatesError) type = CheckFailedError;
    const actions = Array.isArray(error['actions']) ? error['actions'].filter(isObject) : [];
    const job = payload['job'];
    const state = payload['state'];
    return new type(message, {
        code,
        kind,
        actions,
        tool,
        job: typeof job === 'string' ? job : undefined,
        state: typeof state === 'string' ? state : undefined,
        result,
        exitStatus,
    });
}
