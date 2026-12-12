import Foundation
import OSMatesApplication
import OSMatesDomain

// Each case's samples, more than one where its words differ by its values; a new case breaks `samples(of:)`.
public enum ServiceErrorSamples {
    public static var all: [ServiceError] { ServiceError.EncodedCase.allCases.flatMap(samples(of:)) }

    // The cases only an agent's session gets, which keep their tool names (ADR-0104 point 2).
    public static func isAgentSessionOnly(_ error: ServiceError) -> Bool {
        switch error {
        case .notPermitted, .approvalPending, .approvalRefused, .approvalExpired, .controlHeld,
            .controlPausedByPerson, .controlEnded, .controlRefusedForMicrophone, .notThisSessionsProcess,
            .notThisSessionsJob:
            true
        default:
            false
        }
    }

    // Free from source and by each lapse, whose words and actions differ (ADR-0164).
    static let editionStandings: [Entitlement] = [
        .free(.builtFromSource),
        .free(.account, lapse: .ended(on: Date(timeIntervalSince1970: 1_796_083_200))),
        .free(.account, lapse: .unconfirmed(since: Date(timeIntervalSince1970: 1_796_083_200))),
        .free(.account, lapse: .releaseAfterUpdates(updatesThrough: Date(timeIntervalSince1970: 1_796_083_200))),
        .free(
            .account,
            lapse: .releaseBetweenUpdates(
                ended: Date(timeIntervalSince1970: 1_796_083_200), renewed: Date(timeIntervalSince1970: 1_797_811_200))),
        .free(.account, lapse: .releaseBeforeListedUpdates(from: Date(timeIntervalSince1970: 1_797_811_200))),
        .free(.account, lapse: .unreadable),
        .free(.account, lapse: .macLimit(holders: ["Build Mac", "Studio", "Ada's MacBook Pro"])),
        .free(.account, lapse: .macLimit(holders: [])),
        .free(.account, lapse: .removedFromAccount(on: Date(timeIntervalSince1970: 1_796_083_200))),
        .free(.account, lapse: .accountLocked),
    ]

    // The user names the agent reported, which only the guest's words carry.
    public static let user = "alice"
    static let machine = "mac3"
    static let id = VirtualMachineID()
    static let job = JobID()
    static let digest = String(repeating: "5e", count: 32)
    public static let firmwareSnapshot = SnapshotReference(
        id: UUID(uuidString: "6F0F1E2D-3C4B-4A59-8877-665544332211") ?? UUID(),
        name: "Before firmware 2025.02-8+deb13u2")
    static let snapshot = UUID()
    static let frame = FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 1287)
    static let silence = GuestSilence(agentSilentFor: .seconds(40), quietFor: .seconds(30), answeredSinceStart: true)
    static let problem = HostNetworkProblem(
        step: .startMachine, cause: .noAnswer(afterMilliseconds: 15000),
        firewall: ["Firewall is disabled. (State = 0)"],
        internet: .through(HostRoute(interface: "en0", isTunnel: false)),
        systemChange: HostSystemChange(
            from: HostSystem(version: "27.0", build: "26A428"), to: HostSystem(version: "27.0.1", build: "26A434")))

    public static func samples(of code: ServiceError.EncodedCase) -> [ServiceError] {
        switch code {
        case .invalidSpecification: [.invalidSpecification("the spec names no disk")]
        case .alreadyRunning: [.alreadyRunning(machine)]
        case .unknownMachine: [.unknownMachine(id)]
        case .workerNotReady: [.workerNotReady(machine)]
        case .machineStopping: [.machineStopping(machine)]
        case .machinePaused:
            [
                .machinePaused(
                    machine, PauseReason.volumeLow(path: "/Volumes/Data", resumesAt: 20 << 30).description,
                    reason: .volumeLow(path: "/Volumes/Data", resumesAt: 20 << 30))
            ]
        case .notPausedByPerson: [.notPausedByPerson(machine, "the volume holding /Volumes/Data is full")]
        case .notPaused: [.notPaused(machine)]
        case .machineSuspended: [.machineSuspended(machine)]
        case .recoveryRefused:
            [
                .recoveryRefused(machine: machine, .notMacOS(system: .linux)),
                .recoveryRefused(machine: machine, .running),
                .recoveryRefused(machine: machine, .suspended), .recoveryRefused(machine: machine, .waitsForAgent),
            ]
        case .cannotSuspend: [.cannotSuspend(machine, reason: "a temporary machine ends when it stops")]
        case .suspensionUnreadable: [.suspensionUnreadable(machine, reason: "its record is not JSON")]
        case .networkUnavailable: [.networkUnavailable(machine: machine, problem)]
        case .previousWorkerRunning: [.previousWorkerRunning(machine, worker: 4242)]
        case .launchFailed: [.launchFailed("the worker application is missing.")]
        case .installationFailed: [.installationFailed("macOS was not installed in time.")]
        case .displayUnavailable: [.displayUnavailable(machine)]
        case .invalidInput: [.invalidInput("a key name is empty.")]
        case .controlFailed: [.controlFailed("the machine did not stop.")]
        case .unknownImage: [.unknownImage("debian-99")]
        case .noSuchMachine: [.noSuchMachine(machine)]
        case .machineExists: [.machineExists(machine)]
        case .invalidMachineName:
            [
                .invalidMachineName(MachineRequestProblem(.name, .name(.separator))),
                .invalidMachineName(MachineRequestProblem(.hostName, .hostNameNotALabel)),
            ]
        case .ambiguousMachine:
            [
                .ambiguousMachine(
                    reference: "dev",
                    matches: [
                        MachineMatch(id: id, name: "dev", fromSpecFile: true),
                        MachineMatch(id: VirtualMachineID(), name: "dev", fromSpecFile: true),
                    ])
            ]
        case .machineRunning: [.machineRunning(machine)]
        case .machineNotRunning: [.machineNotRunning(machine)]
        case .imageUnavailable: [.imageUnavailable("HTTP 404 from cloud.debian.org")]
        case .storageFailed: [.storageFailed("the bundle is read-only.")]
        case .noSuchSnapshot: [.noSuchSnapshot("before-update")]
        case .snapshotFailed: [.snapshotFailed("the volume is full.")]
        case .memoryNotSaved: [.memoryNotSaved(machine, reason: "the guest drives a USB device")]
        case .invalidGuestRequest: [.invalidGuestRequest("the path is relative.")]
        case .guestAgentUnavailable: [.guestAgentUnavailable("it did not answer within 60 seconds")]
        case .guestRequestFailed: [.guestRequestFailed("access denied")]
        case .guestAgentBusy: [.guestAgentBusy("an update is being written")]
        case .noSuchGuestProcess: [.noSuchGuestProcess("17")]
        case .guestInputClosed: [.guestInputClosed]
        case .guestOutputDiscarded: [.guestOutputDiscarded(available: 4096)]
        case .guestFeatureUnavailable: [.guestFeatureUnavailable("no graphical session")]
        case .guestNotSignedIn:
            [
                .guestNotSignedIn(machine: machine, atScreen: nil, reason: "no one is signed in"),
                .guestNotSignedIn(machine: machine, atScreen: user, reason: nil),
                .guestNotSignedIn(
                    machine: machine, atScreen: nil, reason: "no one is signed in at the screen", system: .linux),
                .guestNotSignedIn(
                    machine: machine, atScreen: nil, reason: "the login screen shows", system: .linux, loginScreen: true
                ),
            ]
        case .guestScreenLocked:
            [
                .guestScreenLocked(machine: machine, user: user),
                .guestScreenLocked(machine: machine, user: user, system: .linux),
            ]
        case .guestPromptShows: [.guestPromptShows(machine: machine, user: user)]
        case .loginScreenKeptKeys:
            [
                .loginScreenKeptKeys(machine: machine, focus: .nothing, seconds: 60),
                .loginScreenKeptKeys(machine: machine, focus: .otherControl, seconds: 60),
            ]
        case .guestAccessibilityNotAllowed: [.guestAccessibilityNotAllowed(.accessibility)]
        case .staleElement: [.staleElement(ref: "kqzxw41", reason: "the window closed")]
        case .noSuchElementRead: [.noSuchElementRead("3f9a0c21")]
        case .noSuchJob: [.noSuchJob(job.description)]
        case .jobCancelled: [.jobCancelled(job)]
        case .noSuchRecording: [.noSuchRecording("r-1")]
        case .noPassword: [.noPassword(machine: machine)]
        case .clipboardChanged: [.clipboardChanged]
        case .clipboardLeftOut: [.clipboardLeftOut("The image is over the clipboard's limits.")]
        case .clipboardWithheld: [.clipboardWithheld("text copied on the Mac")]
        case .clipboardNotOnThisGuest:
            [.clipboardNotOnThisGuest("Only Windows, Linux and macOS guests share their clipboard with the Mac.")]
        case .shortcutsNotOnThisGuest: [.shortcutsNotOnThisGuest("macOS machines have no keyboard shortcut style.")]
        case .soundNotOnThisMachine:
            [
                .soundNotOnThisMachine(SoundError.notOnThisMachine.description),
                .soundNotOnThisMachine(SoundError.takenFromSpecFile.description),
            ]
        case .videoRefused: [.videoRefused("This Mac has no hardware HEVC encoder, which a recording's video needs.")]
        case .invalidShare: [.invalidShare("The folder is OSMates' own.")]
        case .shareUnavailable: [.shareUnavailable("the folder is gone")]
        case .insufficientSpace:
            [
                .insufficientSpace(needed: 20 << 30, available: 12 << 30, volume: "Macintosh HD", purpose: .start),
                .insufficientSpace(needed: 20 << 30, available: 12 << 30, volume: "USB Stick", purpose: .export),
            ]
        case .creationExists:
            [
                .creationExists(machine, interrupted: true),
                .creationExists(machine, interrupted: false),
            ]
        case .installationFileNeeded: [.installationFileNeeded(file: "win.iso", creation: "win", kind: .iso)]
        case .mediaUnreadable: [.mediaUnreadable("it is a folder")]
        case .imageChecksumRequired: [.imageChecksumRequired(offered: URL(string: "https://example.org/SHA256SUMS"))]
        case .unsupportedImage: [.unsupportedImage(.vmdk)]
        case .imageChanged: [.imageChanged("disk.qcow2")]
        case .guestAgentNeverAnswered:
            [
                .guestAgentNeverAnswered(machine: machine, system: .linux, imported: false),
                .guestAgentNeverAnswered(machine: machine, system: .windows, imported: true),
                .guestAgentNeverAnswered(machine: machine, system: .linux, imported: true),
                .guestAgentNeverAnswered(machine: machine, system: .macOS, imported: true),
            ]
        case .importRefused:
            [
                .importRefused(.stillOpen(file: "Windows 11.vmx.lck")),
                .importRefused(.suspended),
                .importRefused(.encrypted),
                .importRefused(.outsideFolder(file: "Windows 11-cl1.vmdk")),
                .importRefused(.missingFile("Windows 11-s001.vmdk")),
                .importRefused(.branchingSnapshots),
                .importRefused(.severalMachines),
                .importRefused(.severalSystemDisks),
                .importRefused(.nothingStarts(file: nil)),
                .importRefused(.nothingStarts(file: "Data/disk.qcow2")),
                .importRefused(.x86System(.windows)),
                .importRefused(.x86System(.linux)),
                .importRefused(.linuxBootEntryOnly),
                .importRefused(.macOSFilesMissing),
                .importRefused(.hardwareModelUnsupported),
                .importRefused(.unsupported(.seSparse)),
                .importRefused(.unsupported(.layeredImage)),
                .importRefused(.unsupported(.kernelBoot)),
                .importRefused(.unsupported(.asifAlone)),
                .importRefused(.malformed(.grainTable)),
                .importRefused(.malformed(.macPlatform)),
                .importRefused(.malformed(.auxiliaryStorage)),
                .importRefused(.tooLarge(4 << 40)),
                .importRefused(.changedWhileRead(file: "Windows 11.vmdk")),
                .importRefused(.librarySource),
                .importRefused(.identityInUse(machine: machine)),
                .importRefused(.systemUUIDUnknown),
                .importRefused(.tooManyFiles(1500)),
                .importRefused(.otherMachine),
            ]
        case .machineRequestRefused:
            [
                .machineRequestRefused(MachineRequestProblem(.timeZone, .unknownMacTimeZone("Mars/Base"))),
                .machineRequestRefused(MachineRequestProblem(.language, .localeNotForSystem)),
                .machineRequestRefused(
                    MachineRequestProblem(.language, .unknownLinuxLocale("en_VN", regions: ["GB", "US"]))),
                .machineRequestRefused(MachineRequestProblem(.identity, .identityNotForSystem)),
            ]
        case .exportRefused:
            [
                .exportRefused(.running(machine: machine)),
                .exportRefused(.intoLibrary),
                .exportRefused(.tooLargeForVolume(size: 64 << 30, volume: "USB Stick")),
                .exportRefused(.noDisk(machine: machine, disk: 3, disks: 2)),
            ]
        case .invalidEgressRule:
            [.invalidEgressRule(rule: "*.com", reason: EgressRuleError.wildcardTooWide("*.com").description)]
        case .noEgressLog: [.noEgressLog(machine: machine)]
        case .egressAllowlistNeedsSpec: [.egressAllowlistNeedsSpec(machine: machine)]
        case .networkNameTaken:
            [
                .networkNameTaken(NetworkSpec(name: "lab", mode: .hostOnly), machines: [machine]),
                .networkNameTaken(NetworkSpec(name: "lab", mode: .hostOnly), machines: []),
                .networkNameTaken(NetworkSpec(name: "lab", externalInterface: "utun4"), machines: []),
            ]
        case .fixedAddressRefused:
            [
                .fixedAddressRefused(.needsNamedNetwork),
                .fixedAddressRefused(.notPrivate(IPv4Address(0xC000_020A))),
                .fixedAddressRefused(
                    .outsideSubnet(
                        IPv4Address(0x0A00_0005), network: "lab",
                        subnet: IPv4Subnet(address: IPv4Address(0xC0A8_4600), prefixLength: 24))),
                .fixedAddressRefused(
                    .reservedAddress(
                        IPv4Address(0xC0A8_4601),
                        subnet: IPv4Subnet(address: IPv4Address(0xC0A8_4600), prefixLength: 24))),
                .fixedAddressRefused(
                    .subnetTaken(IPv4Subnet(address: IPv4Address(0xC0A8_4600), prefixLength: 24), network: "web-net")),
                .fixedAddressRefused(
                    .subnetRouted(IPv4Subnet(address: IPv4Address(0xC0A8_0100), prefixLength: 24), interface: "en0")),
                .fixedAddressRefused(.taken(IPv4Address(0xC0A8_460A), network: "lab", machine: machine)),
                .fixedAddressRefused(.networkRuns(network: "lab", machines: [machine])),
                .fixedAddressRefused(.networkRuns(network: "lab", machines: [])),
            ]
        case .discHeldByGuest:
            [
                .discHeldByGuest(
                    machine: machine, disc: "osmdisc1.iso", system: .windows, change: .eject(drive: 1, force: false)),
                .discHeldByGuest(
                    machine: machine, disc: "osmdisc1.iso", system: .linux,
                    change: .insert(URL(filePath: "/Users/me/osmdisc2.iso"), drive: 2, force: false)),
            ]
        case .discUnavailable:
            [
                .discUnavailable(disc: "osmdisc1.iso", reason: .link),
                .discUnavailable(disc: "osmdisc1.iso", reason: .otherVolume),
                .discUnavailable(disc: "osmdisc1.iso", reason: .askingPermission(folder: "Downloads")),
                .discUnavailable(disc: "osmdisc1.iso", reason: .notAllowed(folder: "Samsung T7")),
            ]
        case .discNotNow: DiscNotNow.allCases.map { .discNotNow(machine: machine, $0) }
        case .nothingToStartFrom:
            [
                .nothingToStartFrom(machine: machine, disc: nil, reason: nil),
                .nothingToStartFrom(machine: machine, disc: "ubuntu-26.04.1-desktop-arm64.iso", reason: nil),
                .nothingToStartFrom(machine: machine, disc: "osmdisc1.iso", reason: .missing),
                .nothingToStartFrom(machine: machine, disc: "osmdisc1.iso", reason: .otherVolume),
                .nothingToStartFrom(
                    machine: machine, disc: "osmdisc1.iso", reason: .askingPermission(folder: "Downloads")),
            ]
        case .agentSandbox: SandboxRefusal.allCases.map { .agentSandbox(machine: machine, refused: $0) }
        case .managedByOrganization:
            ManagedKey.allCases.map { .managedByOrganization(ManagedRefusal($0, requiredEgress: .allowlist)) }
                + [.managedByOrganization(ManagedRefusal(.egressRules, egressRules: []))]
        case .machineOffline: [.machineOffline(machine: machine, volume: "Samsung T7")]
        case .volumeRefused:
            [
                .volumeRefused(.running(machine: machine)),
                .volumeRefused(.sameVolume(machine: machine, volume: "Macintosh HD")),
                .volumeRefused(.volume(.notAPFS, volume: "USB Stick", format: "exfat")),
                .volumeRefused(.volume(.readOnly, volume: "Installer", format: "apfs")),
                .volumeRefused(.volume(.notLocal, volume: "Share", format: "smbfs")),
                .volumeRefused(.volume(.notAttached, volume: "Samsung T7", format: nil)),
                .volumeRefused(.noSuchVolume("Backup")),
                .volumeRefused(.sameName("Samsung T7")),
                .volumeRefused(.temporary(machine: machine)),
            ]
        case .machineBeingMoved: [.machineBeingMoved(machine, job: JobID())]
        case .imageCacheRefused:
            [
                .imageCacheRefused(.notAFolder(folder: "/Volumes/Samsung T7/notes.txt")),
                .imageCacheRefused(.volume(.notAPFS, volume: "USB Stick", format: "exfat")),
                .imageCacheRefused(.volume(.readOnly, volume: "Installer", format: "apfs")),
                .imageCacheRefused(.volume(.notLocal, volume: "Share", format: "smbfs")),
                .imageCacheRefused(.volume(.notAttached, volume: "Samsung T7", format: nil)),
                .imageCacheRefused(.holdsOtherFiles(folder: "/Volumes/Samsung T7")),
                .imageCacheRefused(.inICloud(folder: "/Users/me/Documents/Images")),
                .imageCacheRefused(.osmatesFolder(folder: "/Volumes/Samsung T7/OSMates Machines")),
                .imageCacheRefused(.shared(folder: "/Users/me/Shared", machine: machine)),
                .imageCacheRefused(.downloading), .imageCacheRefused(.creating(machine: machine)),
                .imageCacheRefused(.moving),
            ]
        case .machineIsTemplate: [.machineIsTemplate(machine)]
        case .templateRefused: TemplateRefusal.allCases.map { .templateRefused(machine, reason: $0) }
        case .notATemplate: [.notATemplate(machine)]
        case .noAgentTemplate: [.noAgentTemplate]
        case .macOSUpdate:
            [
                .macOSUpdate(machine: machine, .notMacOS), .macOSUpdate(machine: machine, .temporary),
                .macOSUpdate(machine: machine, .noAgent),
                .macOSUpdate(machine: machine, .versionUnknown),
                .macOSUpdate(machine: machine, .listingFailed("softwareupdate exited with 1")),
                .macOSUpdate(machine: machine, .noSuchUpdate(label: "macOS 27.3-26C100")),
                .macOSUpdate(machine: machine, .upgrade(title: "macOS 28", major: 28)),
                .macOSUpdate(machine: machine, .notASystemUpdate("Command Line Tools for Xcode 27.2")),
                .macOSUpdate(machine: machine, .updating), .macOSUpdate(machine: machine, .noAccount),
                .macOSUpdate(machine: machine, .notSaved("The snapshot could not be taken: the volume is full")),
                .macOSUpdate(
                    machine: machine,
                    .installFailed(
                        exitCode: 1, lines: ["Error downloading macOS 27.2"], account: "ana",
                        snapshot: "Before macOS 27.2", snapshotID: snapshot)),
            ]
        case .firmwareUpdate:
            [
                .firmwareUpdate(machine: machine, .notWindowsOnTheEngine),
                .firmwareUpdate(machine: machine, .temporary),
                .firmwareUpdate(machine: machine, .running), .firmwareUpdate(machine: machine, .updating(job: job)),
                .firmwareUpdate(machine: machine, .codeSize(bytes: 2_097_152)),
                .firmwareUpdate(
                    machine: machine, .storeLayout("its variable store is 245760 bytes at 72, not 262072 at 72")),
                .firmwareUpdate(machine: machine, .notSaved("The snapshot could not be taken: the volume is full")),
                .firmwareUpdate(machine: machine, .agentSilent(minutes: 10)),
                .firmwareUpdate(machine: machine, .agentSilent(minutes: 30)),
                .firmwareUpdate(
                    machine: machine, .stopCode(WindowsStopCode(name: "CRITICAL_PROCESS_DIED", code: 0xEF))),
                .firmwareUpdate(machine: machine, .preBootScreen),
                .firmwareUpdate(
                    machine: machine, .notSuspended("Win32_EncryptableVolume.DisableKeyProtectors returned 0x80310030")),
                .firmwareUpdate(machine: machine, .didNotBoot(snapshot: firmwareSnapshot, bitLockerScreen: true)),
                .firmwareUpdate(machine: machine, .didNotBoot(snapshot: firmwareSnapshot, bitLockerScreen: false)),
                .firmwareUpdate(
                    machine: machine, .notResumed("Win32_EncryptableVolume.EnableKeyProtectors returned 0x80310042")),
                .firmwareUpdate(
                    machine: machine,
                    .notFinished(
                        snapshot: firmwareSnapshot, updated: true, suspended: true,
                        reason: "The worker could not be launched: no worker")),
                .firmwareUpdate(
                    machine: machine,
                    .notFinished(
                        snapshot: firmwareSnapshot, updated: false, suspended: false,
                        reason: "the clone of firmware.fd failed")),
            ]
        case .identifierNotKept: IdentifierRefusal.allCases.map { .identifierNotKept(machine, reason: $0) }
        case .machineIdentifierInUse: [.machineIdentifierInUse(machine: machine, running: "mac3-copy")]
        case .imageTransfer:
            [
                .imageTransfer(.unauthorized(registry: "ghcr.io", hadCredential: true)),
                .imageTransfer(.unauthorized(registry: "ghcr.io", hadCredential: false)),
                .imageTransfer(.denied(registry: "ghcr.io", reference: "ghcr.io/acme/ubuntu:24.04")),
                .imageTransfer(.notFound(reference: "ghcr.io/acme/ubuntu:24.04")),
                .imageTransfer(.blobMissing(reference: "ghcr.io/acme/ubuntu:24.04", digest: "sha256:" + digest)),
                .imageTransfer(.tooManyRequests(registry: "docker.io")),
                .imageTransfer(.registryFailed(registry: "ghcr.io", status: 503, message: "")),
                .imageTransfer(
                    .registryFailed(registry: "ghcr.io", status: 400, message: "MANIFEST_INVALID: manifest invalid")),
                .imageTransfer(.unreachable(registry: "registry.example.com", reason: "the host name is unknown")),
                .imageTransfer(.insecure(registry: "registry.example.com", url: "http://auth.example.com/token")),
                .imageTransfer(
                    .notAMachineImage(
                        reference: "docker.io/library/ubuntu:24.04", reason: "it is not an OSMates machine")),
                .imageTransfer(.digestMismatch(reference: "ghcr.io/acme/ubuntu:24.04", digest: "sha256:" + digest)),
                .imageTransfer(.tooLarge(template: machine, bytes: 1 << 40)),
                .imageTransfer(.unsigned(reference: "ghcr.io/acme/templates@sha256:" + digest)),
                .imageTransfer(
                    .badSignature(
                        reference: "ghcr.io/acme/templates@sha256:" + digest,
                        reason: "no signature is by a key your organization names")),
            ]
        case .noDiscDrive:
            [
                .noDiscDrive(machine: machine, drive: 2, required: false),
                .noDiscDrive(machine: machine, drive: 2, required: true),
            ]
        case .usbDeviceRefused:
            [
                .usbDeviceRefused(
                    machine: machine, device: "USB 10/100/1000 LAN",
                    reason: .networkClass(.vendorSpecific, sandbox: false), remembered: false),
                .usbDeviceRefused(
                    machine: machine, device: "AX88179", reason: .networkClass(.communications, sandbox: true),
                    remembered: false),
                .usbDeviceRefused(
                    machine: machine, device: "Card Reader", reason: .interfacesUnknown(sandbox: false),
                    remembered: false),
                .usbDeviceRefused(
                    machine: machine, device: "YubiKey OTP+FIDO+CCID", reason: .noController, remembered: true),
                .usbDeviceRefused(machine: machine, device: "Flash Drive", reason: .notOnThisEngine, remembered: false),
            ]
        case .usbDeviceNotAttached:
            [
                .usbDeviceNotAttached(machine: machine, device: "Flash Drive", reason: .inUse),
                .usbDeviceNotAttached(machine: machine, device: "Flash Drive", reason: .gone),
                .usbDeviceNotAttached(machine: machine, device: "Flash Drive", reason: .notReady),
                .usbDeviceNotAttached(machine: machine, device: "Flash Drive", reason: .alreadyAttached),
                .usbDeviceNotAttached(
                    machine: machine, device: "C920 HD Pro Webcam",
                    reason: .refused("A USB passthrough device with isochronous endpoints is not supported")),
            ]
        case .noSuchUSBDevice:
            [
                .noSuchUSBDevice(device: "0781:5581", given: []),
                .noSuchUSBDevice(device: "0781:5581", given: ["YubiKey OTP+FIDO+CCID (1050:0407)"]),
            ]
        case .usbDeviceNotRemembered:
            [
                .usbDeviceNotRemembered(machine: machine, device: "0781:5581", remembered: []),
                .usbDeviceNotRemembered(machine: machine, device: "0781:5581", remembered: ["YubiKey OTP+FIDO+CCID"]),
            ]
        case .ambiguousUSBDevice: [.ambiguousUSBDevice(device: "0781:5581", serials: ["4C530001", ""])]
        case .usbNotNow:
            [
                .usbNotNow(machine: machine, .notRunning), .usbNotNow(machine: machine, .notNow(.paused)),
                .usbNotNow(machine: machine, .refused(.noController)),
                .usbNotNow(machine: machine, .unavailable("Internal AccessoryAccess error.")),
                .usbNotNow(machine: machine, .needsMacOS(MacOSVersion(27))),
            ]
        case .fragmentedDiskWhileRunning:
            [
                .fragmentedDiskWhileRunning(
                    machine: "win", extents: 812_345, step: .snapshot(name: "before", memory: true)),
                .fragmentedDiskWhileRunning(machine: "win", extents: 812_345, step: .clone(name: "win copy")),
                .fragmentedDiskWhileRunning(machine: "win", extents: 812_345, step: .deleteSnapshot("before")),
            ]
        case .diskBeingCompacted: [.diskBeingCompacted(machine, job: job)]
        case .machineBeingReverted: [.machineBeingReverted(machine)]
        case .machineBeingDeleted: [.machineBeingDeleted(machine)]
        case .compactingRunningMachine: [.compactingRunningMachine(machine)]
        case .diskNotGrowable: [.diskNotGrowable(machine, .notWholeMiB)]
        case .diskGrowsWhileStopped: [.diskGrowsWhileStopped(machine)]
        case .diskBeingGrown: [.diskBeingGrown(machine, job: job)]
        case .diskLayoutNotGrowable: [.diskLayoutNotGrowable(machine, reason: "its last partition is not APFS")]
        case .diskGrowthNeedsClones: [.diskGrowthNeedsClones(machine, volume: "Scratch")]
        case .installationEnded: [.installationEnded("mac3's creation ended")]
        case .sshUnavailable: [.sshUnavailable("mac3 has no SSH host keys.")]
        case .sshHostKeyChanged: [.sshHostKeyChanged(machine)]
        case .sshHostKeysUnreadable: [.sshHostKeysUnreadable(machine: machine, reason: "its file is not JSON")]
        case .settingOutOfRange: [.settingOutOfRange("A machine has 1 to 8 CPUs.")]
        case .settingNeedsStoppedMachine: [.settingNeedsStoppedMachine(machine)]
        case .ambiguousSnapshot: [.ambiguousSnapshot("daily", [UUID(), UUID()])]
        case .snapshotNameInUse: [.snapshotNameInUse("daily")]
        case .sessionSnapshotChanged:
            [.sessionSnapshotChanged(machine: machine, latest: "Before claude-code, 2026-11-06 10:41")]
        case .guestAgentSilent: [.guestAgentSilent(silence)]
        case .guestAgentStalled:
            [
                .guestAgentStalled(machine: machine, program: "make", pid: 812, silence: silence, capped: false)
            ]
        case .guestProcessLost: [.guestProcessLost("the guest restarted")]
        case .displayNotDrawn: [.displayNotDrawn("macOS draws nothing of the window while it is hidden.")]
        case .frameOutdated:
            [
                .frameOutdated(machine: machine, frame: frame, width: 1920, height: 1200, isResizing: false),
                .frameOutdated(machine: machine, frame: frame, width: 1920, height: 1200, isResizing: true),
            ]
        case .workerNotAnswering:
            [
                .workerNotAnswering(
                    machine: machine, call: "the stop", after: .seconds(10), worker: 4242, isInput: false)
            ]
        case .inputNotSent: [.inputNotSent(machine: machine, earlierUnansweredFor: .seconds(40), worker: 4242)]
        case .notPermitted:
            [
                .notPermitted(PermissionDenial(operation: "deleting a machine", reason: .personOnly)),
                .notPermitted(PermissionDenial(operation: "an agent's session", reason: .unidentifiedClient)),
                .notPermitted(PermissionDenial(operation: "seeing mac3", reason: .sessionEnded)),
                .notPermitted(PermissionDenial(operation: "creating machines", reason: .profile(.operator))),
            ]
        case .approvalPending:
            [
                .approvalPending(ApprovalTicket(id: ApprovalID(), summary: "delete mac3", expiresAt: .distantFuture))
            ]
        case .approvalRefused: [.approvalRefused("delete mac3", until: .distantFuture)]
        case .approvalExpired: [.approvalExpired("delete mac3")]
        case .controlHeld: [.controlHeld(by: "claude-code", until: .distantFuture)]
        case .controlPausedByPerson: [.controlPausedByPerson(machine: machine, since: .now, interruptedInput: false)]
        case .controlEnded:
            [
                .controlEnded(machine: machine, interruptedInput: true),
                .controlEnded(machine: machine, interruptedInput: false),
            ]
        case .controlRefusedForMicrophone: [.controlRefusedForMicrophone(machine: machine)]
        case .notThisSessionsProcess: [.notThisSessionsProcess("17")]
        case .notThisSessionsJob: [.notThisSessionsJob(job.description)]
        case .invalidForward: [.invalidForward("Port 0 is not a port.")]
        case .forwardUnavailable: [.forwardUnavailable("127.0.0.1:8080 is in use by another program.")]
        case .guestConnectFailed: [.guestConnectFailed(.refused, "connection refused")]
        case .noSuchGuestTunnel: [.noSuchGuestTunnel("no tunnel 3")]
        case .workspaceRefused: [.workspaceRefused("The folder is not a git work tree's top.")]
        case .noWorkspace: [.noWorkspace(machine)]
        case .gitUnavailable: [.gitUnavailable]
        case .updatePending: [.updatePending("debian-13 and 1 job")]
        case .otherBuild:
            [
                .otherBuild(
                    ServiceIdentity(
                        build: AppBuild(version: "1.1", signature: "a"), application: "/Applications/OSMates.app",
                        processIdentifier: 99, phase: .serving))
            ]
        case .serviceUnreachable: [.serviceUnreachable("Couldn’t communicate with a helper application.")]
        case .machineInUse: [.machineInUse(machine, holder: WorkerLock(pid: 4242, build: "1.0"))]
        case .auditUnavailable: [.auditUnavailable("the volume is full")]
        case .remoteUnavailable: [.remoteUnavailable("Local is off on this Mac")]
        case .remoteTokenRefused: [.remoteTokenRefused]
        case .deviceNotAllowed: [.deviceNotAllowed("this Mac isn't paired with it")]
        case .deviceProtocolMismatch: [.deviceProtocolMismatch(update: "Studio")]
        case .remoteViewUnavailable:
            RemoteViewReason.allCases.map { .remoteViewUnavailable(machine: machine, reason: $0) }
        case .macOSMachineLimit:
            [
                .macOSMachineLimit(machine: machine, running: ["mac1", "mac2"], othersHoldSlots: false, canWait: true),
                .macOSMachineLimit(machine: machine, running: ["mac1"], othersHoldSlots: true, canWait: false),
            ]
        case .accountUnavailable: [.accountUnavailable]
        case .accountSignInFailed:
            [
                .accountSignInFailed(.denied), .accountSignInFailed(.expired), .accountSignInFailed(.cancelled),
                .accountSignInFailed(.notOpen), .accountSignInFailed(.callbackRefused),
                .accountSignInFailed(.refused(code: "invalid_grant")), .accountSignInFailed(.unreachable),
            ]
        case .accountUnreachable: [.accountUnreachable]
        case .accountKeychainUnavailable: [.accountKeychainUnavailable]
        case .accountMacLimit:
            [
                .accountMacLimit(["Build Mac", "Studio", "Ada's MacBook Pro"]), .accountMacLimit(["Studio"]),
                .accountMacLimit([]),
            ]
        case .accountMacHeldOffline:
            [.accountMacHeldOffline(name: "Studio", until: Date(timeIntervalSince1970: 1_827_619_200))]
        case .accountSignInRequired: [.accountSignInRequired]
        case .accountFileRefused:
            [
                .accountFileRefused(.otherMac),
                .accountFileRefused(.expired(on: Date(timeIntervalSince1970: 1_796_083_200))),
                .accountFileRefused(.damaged), .accountFileRefused(.notOSMates),
            ]
        case .editionRequired:
            EditionFeature.allCases.map { .editionRequired($0, .free(.account)) }
                + editionStandings.map { .editionRequired(.watchdog, $0) }
        case .installationMediaRefused:
            [
                .installationMediaRefused(creation: "win", file: "Win11_x64.iso", .setupDidNotStart("Not Found"))
            ]
        case .notTypeable:
            [
                .notTypeable(.character("ê", layout: .windows("040C040C"))),
                .notTypeable(.character("a", layout: .macOS("com.apple.keylayout.Russian"))),
                .notTypeable(.inputMethod("com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese")),
                .notTypeable(.layoutNotOnThisMac("com.example.keylayout.Colemak")),
                .notTypeable(.unknownLayout(installed: .macOS("com.apple.keylayout.Dvorak"))),
                .notTypeable(.loginWindow(installed: "com.apple.keylayout.French")),
                .notTypeable(.loginWindow(installed: "com.apple.keylayout.French"), signingInTo: machine),
                .notTypeable(.linuxLayout("us,fr")),
                .notTypeable(.unknownLayout(installed: .linux("de"))),
            ]
        case .restoreImageRefused:
            [
                .restoreImageRefused(creation: machine, file: "UniversalMac.ipsw", .needsHostUpdate),
                .restoreImageRefused(creation: machine, file: "UniversalMac.ipsw", .needsMacOS(MacOSVersion(26, 6))),
            ]
        case .volumeFilled:
            [
                .volumeFilled(volume: "Macintosh HD", purpose: .creation, creation: "win", file: .iso),
                .volumeFilled(volume: "USB Stick", purpose: .export, creation: nil, file: nil),
            ]
        case .suspensionNotRestored:
            [
                .suspensionNotRestored(
                    machine: machine, engine: .virtualization, savedOn: "27.0.1 (26A434)", runningOn: "27.0.1 (26A434)",
                    reason: "invalid argument"),
                .suspensionNotRestored(
                    machine: machine, engine: .virtualization, savedOn: "27.0 (26A428)", runningOn: "27.0.1 (26A434)",
                    reason: "invalid argument"),
                .suspensionNotRestored(
                    machine: "win", engine: .hypervisor, savedOn: "27.0 (26A428)", runningOn: "27.0.1 (26A434)",
                    reason: "the saved interrupt controller does not match this Mac"),
            ]
        case .hardwareModelUnsupported:
            [
                .hardwareModelUnsupported(machine: machine, installedOn: nil, runningOn: "27.0.1 (26A434)"),
                .hardwareModelUnsupported(machine: machine, installedOn: "27.2 (26C100)", runningOn: "27.0.1 (26A434)"),
                .hardwareModelUnsupported(machine: machine, installedOn: "27.0.1 (26A434)", runningOn: "27.2 (26C100)"),
            ]
        case .rosettaNotOnThisMachine: [.rosettaNotOnThisMachine(RosettaError.notOnThisMachine.description)]
        case .rosettaNeededBySavedMemory: [.rosettaNeededBySavedMemory(machine: "dev", availability: .notInstalled)]
        case .secureBootNeedsSignedLoader:
            [
                .secureBootNeedsSignedLoader(loader: "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1 (EFI system)"),
                .secureBootNeedsSignedLoader(loader: nil),
            ]
        case .noSuchCredential: [.noSuchCredential("github")]
        case .credentialExists: [.credentialExists("github")]
        case .invalidCredential: [.invalidCredential(CredentialError.valueTooShort(5).description)]
        case .credentialNotGranted: [.credentialNotGranted(credential: "github", machine: machine)]
        case .credentialKeychainFailed: [.credentialKeychainFailed("The keychain refused the request (-25308).")]
        case .credentialNeedsAllowlist: [.credentialNeedsAllowlist(machine: "dev")]
        case .credentialHostNotAllowed: [.credentialHostNotAllowed(host: "api.github.com", machine: "dev")]
        case .openAccessWithCredentials:
            [
                .openAccessWithCredentials(machine: "dev", credentials: ["github"]),
                .openAccessWithCredentials(machine: "dev", credentials: ["github", "npm", "openai"]),
            ]
        case .credentialsStillGranted: [.credentialsStillGranted(machine: "dev")]
        case .credentialTrustUnavailable:
            [
                .credentialTrustUnavailable(
                    machine: "dev", reason: "the guest has neither update-ca-certificates nor update-ca-trust")
            ]
        }
    }
}

// One sample of each action, for the tests that run each through a surface (ADR-0104).
public enum RecoveryActionSamples {
    public static var all: [RecoveryAction] { RecoveryAction.Kind.allCases.map(sample(of:)) }

    public static func sample(of kind: RecoveryAction.Kind) -> RecoveryAction {
        switch kind {
        case .start: .start(machine: "mac3", withoutNetwork: false, queue: true)
        case .startFromDisk: .startFromDisk(machine: "mac3")
        case .shutDown: .shutDown(machine: "mac3")
        case .resumeCreation: .resumeCreation(name: "win", file: .iso)
        case .delete: .delete(name: "win")
        case .signIn: .signIn(machine: "mac", locked: true)
        case .setPassword: .setPassword(machine: "win")
        case .renewHostKey: .renewHostKey(machine: "debian")
        case .snapshotWithoutMemory: .snapshotWithoutMemory(machine: "mac3")
        case .pushWorkspace: .pushWorkspace(machine: "debian")
        case .listImages: .listImages
        case .openPage: .openPage(.windowsArm64Download)
        case .openLoginItems: .openLoginItems
        case .captureScreen: .captureScreen(machine: "debian")
        case .changeDiscAnyway: .changeDiscAnyway(machine: "win", .eject(drive: 1, force: true))
        case .insertDisc: .insertDisc(machine: "debian")
        case .accountSettings: .accountSettings
        case .updateFirmwareWithoutAgent: .updateFirmwareWithoutAgent(machine: "win")
        case .revert: .revert(machine: "win", snapshot: ServiceErrorSamples.firmwareSnapshot)
        case .compactDisk: .compactDisk(machine: "win")
        case .goAheadWhileRunning: .goAheadWhileRunning(machine: "win", .snapshot(name: "before", memory: true))
        }
    }

    // The other forms of the actions whose arguments vary.
    public static let variants: [RecoveryAction] = [
        .signIn(machine: "win", locked: false),
        .start(machine: "mac3", withoutNetwork: false, queue: false),
        .start(machine: "dev", withoutNetwork: true, queue: false),
        .start(machine: "mac3", withoutNetwork: false, queue: true),
        .startFromDisk(machine: "mac3", inRecovery: true),
        .changeDiscAnyway(machine: "debian", .insert(URL(filePath: "/Users/me/osmdisc2.iso"), drive: 2, force: true)),
        .openPage(.plans),
        .goAheadWhileRunning(machine: "win", .snapshot(name: nil, memory: false)),
        .goAheadWhileRunning(machine: "win", .clone(name: "win copy")),
        .goAheadWhileRunning(machine: "win", .deleteSnapshot("before")),
    ]
}
