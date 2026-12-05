import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

// ADR-0232: a creation's progress as the library's creation detail and the welcome's status line both say it.
@Suite struct CreationWordsTests {
    let locale = Locale(identifier: "en_US")

    func phase(
        _ step: CreationStep, _ system: GuestOperatingSystem? = .linux, timeLeft: Duration? = nil,
        isStalled: Bool = false, started: Date? = nil
    ) -> String {
        CreationWords.phase(
            CreationProgress(step), system: system, timeLeft: timeLeft, isStalled: isStalled, started: started,
            locale: locale)
    }

    func size(_ bytes: UInt64) -> String {
        Formats.fileSize(bytes, locale: locale)
    }

    @Test func aDownloadNamesItsBytesAndTheTimeLeft() {
        let download = CreationStep.downloading(received: 210_000_000, total: 634_000_000)
        #expect(phase(download) == "Downloading \(size(210_000_000)) of \(size(634_000_000))")
        #expect(
            phase(download, timeLeft: .seconds(170))
                == "Downloading \(size(210_000_000)) of \(size(634_000_000)), about 3 minutes left")
        #expect(phase(.downloading(received: 210_000_000, total: nil)) == "Downloading \(size(210_000_000))")
        #expect(phase(download, isStalled: true) == "Waiting for the network")
    }

    @Test func aStepWithAFractionSaysItsPercent() {
        #expect(phase(.installingDesktop(fraction: 0.4)) == "Installing the desktop, 40%")
        #expect(phase(.installingMacOS(fraction: 0.25), .macOS) == "Installing macOS, 25%")
        #expect(
            phase(.copyingInstallationFile(copied: 1_200_000_000, total: 5_600_000_000), .windows)
                == "Copying the installation file, \(size(1_200_000_000)) of \(size(5_600_000_000))")
        #expect(phase(.installingDesktop(fraction: 0.4), isStalled: true) == "Installing the desktop, 40%")
    }

    @Test func aStepThatCantTellSaysWhenItStarted() {
        let started = Date.now.addingTimeInterval(-240)
        #expect(
            phase(.installingWindows, .windows, started: started)
                == "Installing Windows, started \(Formats.relative(started, locale: locale))")
        #expect(phase(.installingWindows, .windows, timeLeft: .seconds(600)) == "Installing Windows")
        #expect(phase(.settingUpTemplate) == "Setting up the template")
        #expect(phase(.unpacking) == "Expanding the image")
        #expect(phase(.installingGuestAgent, .macOS) == "Installing OSMates Agent")
    }

    @Test func timeLeftRoundsToTheMinuteOrTheHour() {
        #expect(CreationWords.timeLeft(.seconds(20), locale: locale) == "less than a minute left")
        #expect(CreationWords.timeLeft(.seconds(89), locale: locale) == "about 1 minute left")
        #expect(CreationWords.timeLeft(.seconds(3 * 3600 + 1000), locale: locale) == "about 3 hours left")
    }

    @Test func theStatusLineNamesTheMachine() {
        #expect(CreationWords.line("ubuntu", "Installing the desktop, 40%") == "“ubuntu”: Installing the desktop, 40%")
        #expect(CreationWords.ready("ubuntu") == "“ubuntu” is ready.")
        #expect(CreationWords.failed("ubuntu") == "“ubuntu” couldn’t be created.")
        #expect(CreationWords.creating("ubuntu") == "Creating “ubuntu”")
    }

    // The library's row and its creation detail side by side: the row's shorter word starts the detail's sentence.
    @Test func theRowsWordStartsTheDetailsSentence() {
        var steps: [(CreationStep, GuestOperatingSystem)] = [
            (.preparing, .linux), (.downloading(received: 1, total: nil), .linux), (.verifying, .linux),
            (.unpacking, .linux), (.copyingInstallationFile(copied: 1, total: 2), .windows), (.waitingForMacOS, .macOS),
            (.waitingForMachine, .linux), (.installingMacOS(fraction: 0.5), .macOS), (.installingWindows, .windows),
            (.installingDesktop(fraction: nil), .linux), (.settingUpTemplate, .linux), (.startingMacOS, .macOS),
            (.installingGuestAgent, .macOS), (.copyingXcode, .macOS), (.settingUpXcode, .macOS),
            (.downloadingSimulator, .macOS), (.readingMachine, .linux), (.convertingDisk(written: 1, total: 2), .linux),
            (.finishing, .linux), (.stopping, .linux),
        ]
        steps += LinuxInstaller.allCases.map { (.installingLinux(installer: $0), .linux) }
        for (step, system) in steps {
            let progress = CreationProgress(step)
            let row = MachineStatus.Phase.creating(progress).title(system: system)
            let word = progress.fraction == nil ? row : String(row[..<(row.lastIndex(of: " ") ?? row.endIndex)])
            let sentence = CreationWords.phase(progress, system: system, locale: locale)
            #expect(sentence.lowercased().hasPrefix(word.lowercased()), "\(row) beside \(sentence)")
        }
    }

    @Test func noPhaseHasADashOrAMiddleDot() {
        for phase in MachineStatusWordsTests.phases {
            guard case .creating(let progress) = phase else { continue }
            let words = CreationWords.phase(progress, system: .windows, locale: locale)
            #expect(!words.isEmpty && !words.contains("\u{2014}") && !words.contains("\u{00B7}"), "\(words)")
        }
    }
}
