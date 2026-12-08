from __future__ import annotations

from collections.abc import Mapping, Sequence
from typing import Any

# The `code` values docs/reference/api.json lists; tests/test_errors.py keeps the two the same.
ERROR_CODES: frozenset[str] = frozenset(
    {
        "accountFileRefused",
        "accountKeychainUnavailable",
        "accountMacHeldOffline",
        "accountMacLimit",
        "accountSignInFailed",
        "accountSignInRequired",
        "accountUnavailable",
        "accountUnreachable",
        "agentSandbox",
        "alreadyRunning",
        "ambiguousSnapshot",
        "ambiguousMachine",
        "ambiguousUSBDevice",
        "approvalExpired",
        "approvalPending",
        "approvalRefused",
        "auditUnavailable",
        "cannotSuspend",
        "clipboardChanged",
        "clipboardLeftOut",
        "clipboardNotOnThisGuest",
        "clipboardWithheld",
        "compactingRunningMachine",
        "controlEnded",
        "controlFailed",
        "controlHeld",
        "controlPausedByPerson",
        "controlRefusedForMicrophone",
        "creationExists",
        "credentialExists",
        "credentialHostNotAllowed",
        "credentialKeychainFailed",
        "credentialNeedsAllowlist",
        "credentialNotGranted",
        "credentialTrustUnavailable",
        "credentialsStillGranted",
        "deviceNotAllowed",
        "deviceProtocolMismatch",
        "discHeldByGuest",
        "discNotNow",
        "discUnavailable",
        "diskBeingCompacted",
        "diskBeingGrown",
        "diskGrowsWhileStopped",
        "diskGrowthNeedsClones",
        "diskLayoutNotGrowable",
        "diskNotGrowable",
        "displayNotDrawn",
        "displayUnavailable",
        "editionRequired",
        "egressAllowlistNeedsSpec",
        "exportRefused",
        "firmwareUpdate",
        "fixedAddressRefused",
        "forwardUnavailable",
        "fragmentedDiskWhileRunning",
        "frameOutdated",
        "gitUnavailable",
        "guestAccessibilityNotAllowed",
        "guestAgentBusy",
        "guestAgentNeverAnswered",
        "guestAgentSilent",
        "guestAgentStalled",
        "guestAgentUnavailable",
        "guestConnectFailed",
        "guestFeatureUnavailable",
        "guestInputClosed",
        "guestNotSignedIn",
        "guestOutputDiscarded",
        "guestProcessLost",
        "guestPromptShows",
        "guestRequestFailed",
        "guestScreenLocked",
        "hardwareModelUnsupported",
        "identifierNotKept",
        "imageCacheRefused",
        "imageChanged",
        "imageChecksumRequired",
        "imageTransfer",
        "imageUnavailable",
        "importRefused",
        "inputNotSent",
        "installationEnded",
        "installationFailed",
        "installationFileNeeded",
        "installationMediaRefused",
        "insufficientSpace",
        "invalidCredential",
        "invalidEgressRule",
        "invalidForward",
        "invalidGuestRequest",
        "invalidInput",
        "invalidMachineName",
        "invalidShare",
        "invalidSpecification",
        "jobCancelled",
        "launchFailed",
        "loginScreenKeptKeys",
        "macOSMachineLimit",
        "macOSUpdate",
        "machineBeingDeleted",
        "machineBeingMoved",
        "machineBeingReverted",
        "machineExists",
        "machineIdentifierInUse",
        "machineInUse",
        "machineIsTemplate",
        "machineNotRunning",
        "machineOffline",
        "machinePaused",
        "machineRequestRefused",
        "machineRunning",
        "machineStopping",
        "machineSuspended",
        "managedByOrganization",
        "mediaUnreadable",
        "memoryNotSaved",
        "networkNameTaken",
        "networkUnavailable",
        "noAgentTemplate",
        "noDiscDrive",
        "noEgressLog",
        "noPassword",
        "noSuchCredential",
        "noSuchElementRead",
        "noSuchGuestProcess",
        "noSuchGuestTunnel",
        "noSuchJob",
        "noSuchMachine",
        "noSuchRecording",
        "noSuchSnapshot",
        "noSuchUSBDevice",
        "noWorkspace",
        "notATemplate",
        "notPaused",
        "notPausedByPerson",
        "notPermitted",
        "notThisSessionsJob",
        "notThisSessionsProcess",
        "notTypeable",
        "nothingToStartFrom",
        "openAccessWithCredentials",
        "otherBuild",
        "previousWorkerRunning",
        "recoveryRefused",
        "remoteTokenRefused",
        "remoteUnavailable",
        "remoteViewUnavailable",
        "restoreImageRefused",
        "rosettaNeededBySavedMemory",
        "rosettaNotOnThisMachine",
        "secureBootNeedsSignedLoader",
        "serviceUnreachable",
        "sessionSnapshotChanged",
        "settingNeedsStoppedMachine",
        "settingOutOfRange",
        "shareUnavailable",
        "shortcutsNotOnThisGuest",
        "snapshotFailed",
        "snapshotNameInUse",
        "soundNotOnThisMachine",
        "sshHostKeyChanged",
        "sshHostKeysUnreadable",
        "sshUnavailable",
        "staleElement",
        "storageFailed",
        "suspensionNotRestored",
        "suspensionUnreadable",
        "templateRefused",
        "unknownImage",
        "unknownMachine",
        "unsupportedImage",
        "updatePending",
        "usbDeviceNotAttached",
        "usbDeviceNotRemembered",
        "usbDeviceRefused",
        "usbNotNow",
        "videoRefused",
        "volumeFilled",
        "volumeRefused",
        "workerNotAnswering",
        "workerNotReady",
        "workspaceRefused",
    }
)

ERROR_KINDS: tuple[str, ...] = ("failed", "temporary", "wrongInput")


class Action:
    def __init__(self, fields: Mapping[str, Any]) -> None:
        self.purpose: str = str(fields.get("purpose", ""))
        self.destructive: bool = bool(fields.get("destructive", False))
        self.calls: tuple[dict[str, Any], ...] = tuple(dict(call) for call in fields.get("calls", ()) or ())
        self.needs: tuple[str, ...] = tuple(fields.get("needs", ()) or ())
        self.url: str | None = fields.get("url")

    def __repr__(self) -> str:
        return f"Action(purpose={self.purpose!r}, destructive={self.destructive})"


class OSMatesError(Exception):
    def __init__(
        self,
        message: str,
        *,
        code: str | None = None,
        kind: str = "failed",
        actions: Sequence[Mapping[str, Any]] = (),
        tool: str | None = None,
        job: str | None = None,
        state: str | None = None,
        result: Mapping[str, Any] | None = None,
        exit_status: int | None = None,
    ) -> None:
        super().__init__(message)
        self.message = message
        self.code = code
        self.kind = kind
        self.actions: tuple[Action, ...] = tuple(Action(action) for action in actions)
        self.tool = tool
        self.job = job
        self.state = state
        self.result: dict[str, Any] | None = dict(result) if result is not None else None
        self.exit_status = exit_status

    @property
    def temporary(self) -> bool:
        return self.kind == "temporary"

    @property
    def wrong_input(self) -> bool:
        return self.kind == "wrongInput"


class CommandLineError(OSMatesError):
    pass


class OSMatesNotFoundError(OSMatesError):
    pass


class ProtocolError(OSMatesError):
    pass


class InterruptedCallError(OSMatesError):
    pass


class CheckFailedError(OSMatesError):
    pass


class ApprovalPendingError(OSMatesError):
    pass


class ApprovalRefusedError(OSMatesError):
    pass


class ApprovalExpiredError(OSMatesError):
    pass


class NotPermittedError(OSMatesError):
    pass


class ControlHeldError(OSMatesError):
    pass


class ControlPausedError(OSMatesError):
    pass


class ControlEndedError(OSMatesError):
    pass


class NoSuchMachineError(OSMatesError):
    pass


class NoSuchSnapshotError(OSMatesError):
    pass


class NoSuchJobError(OSMatesError):
    pass


class MachineExistsError(OSMatesError):
    pass


class MachineNotRunningError(OSMatesError):
    pass


class MachineRunningError(OSMatesError):
    pass


class FrameOutdatedError(OSMatesError):
    pass


class GuestAgentUnavailableError(OSMatesError):
    pass


class GuestScreenLockedError(OSMatesError):
    pass


class EditionError(OSMatesError):
    pass


class MachineLimitError(OSMatesError):
    pass


class InvalidInputError(OSMatesError):
    pass


class JobCancelledError(OSMatesError):
    pass


class OtherBuildError(OSMatesError):
    pass


CODE_ERRORS: dict[str, type[OSMatesError]] = {
    "approvalPending": ApprovalPendingError,
    "approvalRefused": ApprovalRefusedError,
    "approvalExpired": ApprovalExpiredError,
    "notPermitted": NotPermittedError,
    "controlHeld": ControlHeldError,
    "controlPausedByPerson": ControlPausedError,
    "controlEnded": ControlEndedError,
    "noSuchMachine": NoSuchMachineError,
    "unknownMachine": NoSuchMachineError,
    "noSuchSnapshot": NoSuchSnapshotError,
    "noSuchJob": NoSuchJobError,
    "machineExists": MachineExistsError,
    "machineNotRunning": MachineNotRunningError,
    "machineRunning": MachineRunningError,
    "alreadyRunning": MachineRunningError,
    "frameOutdated": FrameOutdatedError,
    "guestAgentUnavailable": GuestAgentUnavailableError,
    "guestAgentNeverAnswered": GuestAgentUnavailableError,
    "guestAgentSilent": GuestAgentUnavailableError,
    "guestAgentStalled": GuestAgentUnavailableError,
    "guestScreenLocked": GuestScreenLockedError,
    "editionRequired": EditionError,
    "macOSMachineLimit": MachineLimitError,
    "invalidInput": InvalidInputError,
    "jobCancelled": JobCancelledError,
    "otherBuild": OtherBuildError,
}


def error_from(
    payload: Mapping[str, Any],
    *,
    tool: str | None = None,
    result: Mapping[str, Any] | None = None,
    exit_status: int | None = None,
) -> OSMatesError:
    error = payload.get("error")
    if not isinstance(error, Mapping):
        return ProtocolError(f"{tool or 'osmates'} failed without an error object.", tool=tool, exit_status=exit_status)
    code = error.get("code") if isinstance(error.get("code"), str) else None
    kind = str(error["kind"]) if error.get("kind") in ERROR_KINDS else "failed"
    message = str(error.get("message") or "OSMates could not do it.")
    cls: type[OSMatesError] = CODE_ERRORS.get(code or "", OSMatesError)
    if result is not None and cls is OSMatesError:
        cls = CheckFailedError
    return cls(
        message,
        code=code,
        kind=kind,
        actions=[action for action in error.get("actions", ()) or () if isinstance(action, Mapping)],
        tool=tool,
        job=payload.get("job") if isinstance(payload.get("job"), str) else None,
        state=payload.get("state") if isinstance(payload.get("state"), str) else None,
        result=result,
        exit_status=exit_status,
    )
