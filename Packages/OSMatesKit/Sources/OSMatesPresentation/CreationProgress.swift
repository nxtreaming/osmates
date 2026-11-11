import Foundation
import OSMatesDomain

// What a creation's progress view shows of its step: the phase, how far, and the bytes behind it. The app words it.
public struct CreationProgress: Hashable, Sendable {
    public enum Phase: Hashable, Sendable {
        case preparing, downloading, verifying, unpacking, copying, waitingForMacOS, waitingForMachine, installing
        case installingDesktop, settingUpTemplate
        case startingMacOS, installingGuestAgent, copyingXcode, settingUpXcode, downloadingSimulator
        case readingMachine, converting, finishing, stopping
        case installingLinux(LinuxInstaller)
    }

    public var phase: Phase
    // Nil when the step cannot tell, as Windows Setup cannot.
    public var fraction: Double?
    public var completed: UInt64?
    public var total: UInt64?

    public init(_ step: CreationStep) {
        fraction = step.fraction
        switch step {
        case .preparing:
            phase = .preparing
        case .downloading(let received, let total):
            phase = .downloading
            completed = received
            self.total = total
        case .verifying:
            phase = .verifying
        case .unpacking:
            phase = .unpacking
        case .copyingInstallationFile(let copied, let total):
            phase = .copying
            completed = copied
            self.total = total
        case .waitingForMacOS:
            phase = .waitingForMacOS
        case .waitingForMachine:
            phase = .waitingForMachine
        case .installingMacOS, .installingWindows:
            phase = .installing
        case .installingDesktop:
            phase = .installingDesktop
        case .installingLinux(let installer):
            phase = .installingLinux(installer)
        case .settingUpTemplate:
            phase = .settingUpTemplate
        case .startingMacOS:
            phase = .startingMacOS
        case .installingGuestAgent:
            phase = .installingGuestAgent
        case .copyingXcode:
            phase = .copyingXcode
        case .settingUpXcode:
            phase = .settingUpXcode
        case .downloadingSimulator:
            phase = .downloadingSimulator
        case .readingMachine:
            phase = .readingMachine
        case .convertingDisk(let written, let total):
            phase = .converting
            completed = written
            self.total = total
        case .finishing:
            phase = .finishing
        case .stopping:
            phase = .stopping
        }
    }
}
