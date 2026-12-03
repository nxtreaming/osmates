import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

// ADR-0221: what a Mac before macOS 27 lacks reads as nested virtualization's note does, in the interface's words.
struct PreviousMacOSWordsTests {
    @Test func settingsSayWhatTheMacLacksAndHowTheMachineStarts() {
        #expect(
            MachineSettingsWords.secureBoot(.off)
                == "This Mac doesn’t offer Secure Boot on Apple Virtualization, which needs macOS 27 or later.")
        #expect(
            MachineSettingsWords.secureBoot(.on)
                == "This Mac doesn’t offer Secure Boot on Apple Virtualization, which needs macOS 27 or later. Turn it "
                + "off to start the machine.")
        #expect(
            MachineSettingsWords.acceleratedGraphics(.off)
                == "This Mac doesn’t offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later.")
        #expect(
            MachineSettingsWords.acceleratedGraphics(.on)
                == "This Mac doesn’t offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later, so "
                + "the machine starts on the 2D display.")
    }

    @Test func newMachineSaysTheSameAndNamesTheEngineThatHas3D() {
        #expect(
            CreatorWords.acceleratedGraphicsNeedsMacOS(otherEngineHasIt: false)
                == MachineSettingsWords.acceleratedGraphics(.off))
        #expect(
            CreatorWords.acceleratedGraphicsNeedsMacOS(otherEngineHasIt: true)
                == "This Mac doesn’t offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later. The "
                + "OSMates engine has it.")
        #expect(CreatorWords.needsMacOS(.linuxSecureBootOnVirtualization) == MachineSettingsWords.secureBoot(.off))
        #expect(
            CreatorWords.needsMacOS(.macGuestProvisioning)
                == "This Mac doesn’t offer unattended macOS setup, which needs macOS 27 or later.")
    }

    // The interface's words are the domain's, with the typographic apostrophe.
    @Test func eachVisibleFeatureReadsAsTheDomainSaysIt() {
        for feature in MacOSFeature.allCases where feature.spoken != nil || feature == .macOS27Guests {
            #expect(
                CreatorWords.needsMacOS(feature)
                    == HostMacOS.unavailable(feature).replacingOccurrences(of: "'", with: "’"), "\(feature)")
        }
    }
}
