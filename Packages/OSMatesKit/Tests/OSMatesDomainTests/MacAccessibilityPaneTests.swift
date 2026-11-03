import OSMatesDomain
import Testing

// ADR-0081: macOS 27 lists the apps allowed to control the Mac under Device Control and Data Access.
struct MacAccessibilityPaneTests {
    @Test func followsTheVersionTheAgentNames() {
        #expect(MacAccessibilityPane(operatingSystem: "macOS 27.2") == .deviceControlAndDataAccess)
        #expect(MacAccessibilityPane(operatingSystem: "macOS 27.0.1") == .deviceControlAndDataAccess)
        #expect(MacAccessibilityPane(operatingSystem: "macOS 28") == .deviceControlAndDataAccess)
        #expect(MacAccessibilityPane(operatingSystem: "macOS 26.4") == .accessibility)
        #expect(MacAccessibilityPane(operatingSystem: "macOS 15.7.1") == .accessibility)
    }

    @Test func noVersionNamesNoPane() {
        for system in [
            "macOS", "macOS ", "macOS beta", "Debian GNU/Linux 13 (trixie)", "Windows 11", "27.2", "macOS +27.2",
            "macOS -0",
        ] {
            #expect(MacAccessibilityPane(operatingSystem: system) == nil, "\(system)")
        }
    }

    @Test func namesThePathInSystemSettings() {
        #expect(
            MacAccessibilityPane.path(of: .deviceControlAndDataAccess)
                == "System Settings > Privacy & Security > Device Control and Data Access")
        #expect(MacAccessibilityPane.path(of: .accessibility) == "System Settings > Privacy & Security > Accessibility")
        #expect(
            MacAccessibilityPane.path(of: nil)
                == "System Settings > Privacy & Security > Device Control and Data Access (Accessibility before macOS "
                + "27)")
    }
}
