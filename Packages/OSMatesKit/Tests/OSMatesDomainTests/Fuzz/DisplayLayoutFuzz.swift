import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// The guest agent's report of its desktop's layout as the host reads it: a report it uses names each connected port
// once, display 0 among them, within the bounds; every point of a display in it lands on the tablet, and a desktop
// point under a display goes back to a pixel of it (ADR-0103, ADR-0226).
enum DisplayLayoutFuzz {
    static let target = FuzzTarget(
        name: "display-layout", maximumSize: 4096,
        words: [0, 1, 3, 4, 32767, 65535, 65536],
        tokens: [
            "\"generation\":", "\"desktop\":", "\"units\":", "\"logical\"", "\"pixels\"", "\"displays\":",
            "\"display\":", "\"connector\":", "\"x\":", "\"y\":", "\"width\":", "\"height\":", "\"scale\":",
            "\"transform\":", "\"primary\":", "\"others\":", "Virtual-1", "-65535", "1e308",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let connected = Set((0..<4).filter { _ in input.flag() }).union([0])
        guard let layout = try? JSONDecoder().decode(DesktopLayout.self, from: Data(input.rest())),
            let checked = try? layout.checked(connected: connected)
        else { return }
        var seen = Set<Int>()
        for display in checked.displays {
            guard seen.insert(display.display).inserted, connected.contains(display.display) else {
                fatalError("display-layout: a port twice, or one without a monitor")
            }
            guard display.width > 0, display.height > 0,
                DesktopLayout.coordinateRange.contains(display.x),
                DesktopLayout.coordinateRange.contains(display.right)
            else { fatalError("display-layout: a display past the bounds") }
        }
        guard seen.contains(0) else { fatalError("display-layout: a report without display 0") }
        let pixels: (Int) -> (width: Int, height: Int)? = { _ in (1920, 1200) }
        for display in checked.displays {
            for point in [DisplayPoint(x: 0, y: 0), DisplayPoint(x: 1919, y: 1199)] {
                guard let place = checked.tabletPoint(of: point.on(display.display), pixels: (1920, 1200)),
                    DesktopLayout.tabletRange.contains(place.x), DesktopLayout.tabletRange.contains(place.y)
                else { fatalError("display-layout: a point off the tablet") }
            }
            let centre = (Double(display.x) + Double(display.width) / 2, Double(display.y) + Double(display.height) / 2)
            if let back = checked.displayPoint(atDesktop: centre.0, centre.1, pixels: pixels) {
                guard (0..<1920).contains(back.x), (0..<1200).contains(back.y) else {
                    fatalError("display-layout: a desktop point back off its display")
                }
            }
        }
    }

    static func seed(_ name: String, ports: [UInt8], _ json: String) -> FuzzSeed {
        FuzzSeed(name, ports + Array(json.utf8))
    }

    static let seeds: [FuzzSeed] = [
        seed(
            "x11-row", ports: [1, 0, 0, 0],
            #"{"generation":2,"desktop":"x11","units":"pixels","displays":[{"display":0,"connector":"Virtual-1","x":0,"y":0,"width":1920,"height":1200,"scale":1,"transform":0,"primary":true},{"display":1,"connector":"Virtual-2","x":1920,"y":0,"width":1280,"height":800,"scale":1,"transform":0,"primary":false}]}"#
        ),
        seed(
            "gnome-mixed", ports: [1, 1, 0, 0],
            #"{"generation":5,"desktop":"gnome","units":"logical","displays":[{"display":0,"connector":"Virtual-1","x":0,"y":0,"width":1280,"height":800,"scale":2,"transform":0,"primary":true},{"display":2,"connector":"Virtual-3","x":1280,"y":-200,"width":1080,"height":1920,"scale":1,"transform":1,"primary":false}]}"#
        ),
        seed(
            "hyprland-firmware", ports: [1, 1, 0, 0],
            #"{"generation":3,"desktop":"hyprland","units":"logical","displays":[{"display":0,"connector":"Virtual-1","x":0,"y":0,"width":1440,"height":900,"scale":2,"transform":0,"primary":false},{"display":1,"connector":"Virtual-2","x":1440,"y":0,"width":1440,"height":900,"scale":2,"transform":0,"primary":false}],"others":[{"x":2880,"y":0,"width":800,"height":600}]}"#
        ),
        seed(
            "mirrored", ports: [1, 0, 0, 0],
            #"{"generation":1,"desktop":"x11","units":"pixels","displays":[{"display":0,"connector":"Virtual-1","x":0,"y":0,"width":1024,"height":768,"scale":1,"transform":0,"primary":true},{"display":1,"connector":"Virtual-2","x":0,"y":0,"width":1024,"height":768,"scale":1,"transform":0,"primary":false}]}"#
        ),
    ]
}
