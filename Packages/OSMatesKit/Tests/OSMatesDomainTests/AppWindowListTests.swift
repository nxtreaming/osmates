#if DEBUG
    import Foundation
    import OSMatesDomain
    import Testing

    // ADR-0202: the app window spike cuts an agent's frame to the display the host shows, whatever the
    // guest says it has.
    @Suite struct AppWindowListTests {
        private func list(display: AppWindowList.Display?, windows: [AppWindowList.Window] = []) -> AppWindowList {
            AppWindowList(generation: 1, woke: .now, display: display, foreground: 0, windows: windows, above: [])
        }

        private func window(_ handle: UInt64, kind: AppWindowList.Kind = .main, cloaked: Bool = false)
            -> AppWindowList.Window
        {
            AppWindowList.Window(
                handle: handle, process: 4120, app: "Notepad.exe", title: "", titleCut: false,
                frame: .init(left: 0, top: 0, right: 10, bottom: 10), z: Int(handle), dpi: 192, monitor: .gpu,
                state: .normal, cloaked: cloaked, owner: 0, kind: kind, topmost: false)
        }

        @Test func cutsFramesToTheHostDisplay() {
            let atOrigin = list(display: .init(x: 0, y: 0, width: 2880, height: 1800, dpi: 192))
            #expect(
                atOrigin.placement(
                    of: .init(left: 412, top: 220, right: 2012, bottom: 1420), displayWidth: 2880,
                    displayHeight: 1800)
                    == .onDisplay(DisplayRect(x: 412, y: 220, width: 1600, height: 1200)))
            // The GPU's source need not start at the virtual screen's origin.
            let moved = list(display: .init(x: -1920, y: 100, width: 2880, height: 1800, dpi: 192))
            #expect(
                moved.placement(
                    of: .init(left: -1508, top: 320, right: 92, bottom: 1520), displayWidth: 2880,
                    displayHeight: 1800)
                    == .onDisplay(DisplayRect(x: 412, y: 220, width: 1600, height: 1200)))
            #expect(
                atOrigin.placement(
                    of: .init(left: -100, top: 1700, right: 500, bottom: 1900), displayWidth: 2880,
                    displayHeight: 1800)
                    == .partlyOff(DisplayRect(x: 0, y: 1700, width: 500, height: 100)))
            #expect(
                atOrigin.placement(
                    of: .init(left: -32000, top: -32000, right: -31840, bottom: -31972),
                    displayWidth: 2880, displayHeight: 1800) == .offDisplay)
            #expect(AppWindowPlacement.offDisplay.visible == nil)
        }

        // A guest that names a larger display than the host shows only gets the host's pixels.
        @Test func aLargerDisplayTheGuestNamesIsIgnored() {
            let larger = list(display: .init(x: 0, y: 0, width: 5120, height: 2880, dpi: 192))
            let placement = larger.placement(
                of: .init(left: 2000, top: 1000, right: 4000, bottom: 2500), displayWidth: 2880, displayHeight: 1800)
            #expect(placement == .partlyOff(DisplayRect(x: 2000, y: 1000, width: 880, height: 800)))
            let firmware = list(display: nil)
            #expect(
                firmware.placement(
                    of: .init(left: 10, top: 10, right: 20, bottom: 20), displayWidth: 1280,
                    displayHeight: 800) == .onDisplay(DisplayRect(x: 10, y: 10, width: 10, height: 10)))
        }

        @Test func followsTheTopmostUncloakedMainWindow() {
            let windows = [window(1, kind: .tool), window(2, cloaked: true), window(3), window(4)]
            #expect(list(display: nil, windows: windows).main?.handle == 3)
            #expect(list(display: nil, windows: [window(1, kind: .owned)]).main == nil)
        }

        @Test func appsAreImageNamesOrProcesses() {
            #expect(AppWindowApp.image("Notepad.exe").isValid)
            #expect(!AppWindowApp.image("").isValid)
            #expect(!AppWindowApp.image("C:/Windows/notepad.exe").isValid)
            #expect(!AppWindowApp.image("System32\\notepad.exe").isValid)
            #expect(!AppWindowApp.image(String(repeating: "a", count: 261)).isValid)
            #expect(AppWindowApp.process(4).isValid)
        }

        @Test func aDisplayRectHoldsItsPixels() {
            let rect = DisplayRect(x: 412, y: 220, width: 1600, height: 1200)
            #expect(rect.contains(DisplayPoint(x: 412, y: 220)))
            #expect(rect.contains(DisplayPoint(x: 2011, y: 1419)))
            #expect(!rect.contains(DisplayPoint(x: 2012, y: 1419)))
            #expect(rect.description == "1600 x 1200 at (412, 220)")
        }
    }
#endif
