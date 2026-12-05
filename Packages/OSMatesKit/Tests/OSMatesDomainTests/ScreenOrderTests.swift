import Testing

@testable import OSMatesDomain

// Display 1 goes on the menu bar screen, then the other screens left to right and top to bottom, up to 4 (ADR-0226).
@Suite struct ScreenOrderTests {
    static func screen(_ id: String, _ x: Double, _ y: Double, _ width: Double, _ height: Double) -> MacScreen {
        MacScreen(id: id, frame: MacRect(x: x, y: y, width: width, height: height))
    }

    @Test func putsTheMenuBarScreenFirstWhereverItIs() {
        let screens = [
            Self.screen("menu", 0, 0, 1512, 982), Self.screen("left", -2560, 0, 2560, 1440),
        ]
        #expect(ScreenOrder.order(screens).map(\.id) == ["menu", "left"])
    }

    @Test func ordersTheOthersLeftToRightThenTopToBottom() {
        let screens = [
            Self.screen("menu", 0, 0, 1512, 982), Self.screen("right", 1512, 0, 2560, 1440),
            Self.screen("below", 1512, -1080, 1920, 1080), Self.screen("left", -1080, -500, 1080, 1920),
        ]
        #expect(ScreenOrder.order(screens).map(\.id) == ["menu", "left", "right", "below"])
    }

    @Test func leavesTheScreensPastFourToTheMac() {
        let screens = (0..<6).map { Self.screen("s\($0)", Double(6 - $0) * 1000, 0, 1000, 800) }
        #expect(ScreenOrder.order(screens).map(\.id) == ["s0", "s5", "s4", "s3"])
        #expect(ScreenOrder.order([]).isEmpty)
    }

    @Test func readsADebugWorkersTestScreens() {
        let screens = MacScreen.parse(test: "0,0,1512x982@2 1512,0,2560x1440@1  -1080,-500,1080x1920")
        #expect(
            screens?.map(\.frame) == [
                MacRect(x: 0, y: 0, width: 1512, height: 982), MacRect(x: 1512, y: 0, width: 2560, height: 1440),
                MacRect(x: -1080, y: -500, width: 1080, height: 1920),
            ])
        #expect(screens?.map(\.scale) == [2, 1, 1])
        #expect(Set(screens?.map(\.id) ?? []).count == 3)
        let fewer = MacScreen.parse(test: "0,0,1512x982@2 -1080,-500,1080x1920")
        #expect(fewer?.last?.id == screens?.last?.id, "a screen left in the list keeps its id")
        for wrong in ["", "0,0", "0,0,1512x982@3", "0,0,0x982", "a,0,10x10", "0,0,10x10@2@2"] {
            #expect(MacScreen.parse(test: wrong) == nil, "\(wrong)")
        }
    }
}
