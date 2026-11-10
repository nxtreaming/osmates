import AppKit
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesVirtualization

// The pixel of a macOS guest's display under a drop or the person's pointer: the view's bounds show the whole display
// and its y grows upwards; off the view, the nearest pixel at the edge (ADR-0043).
@MainActor
@Suite struct FileDragMachineViewTests {
    let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @Test func takesThePixelUnderAPoint() {
        let pixel = { (x: Double, y: Double) in
            FileDragMachineView.pixel(at: CGPoint(x: x, y: y), in: bounds, width: 2880, height: 1800)
        }
        #expect(pixel(0, 899.9) == DisplayPoint(x: 0, y: 0))
        #expect(pixel(720, 450) == DisplayPoint(x: 1440, y: 900))
        #expect(pixel(1439.9, 0.1) == DisplayPoint(x: 2879, y: 1799))
        #expect(pixel(-1, 450) == nil)
        #expect(pixel(720, 901) == nil)
    }

    @Test func aPointOffTheViewIsTheNearestPixelAtItsEdge() {
        let nearest = { (x: Double, y: Double) in
            FileDragMachineView.nearestPixel(at: CGPoint(x: x, y: y), in: bounds, width: 2880, height: 1800)
        }
        #expect(nearest(1600, 450) == DisplayPoint(x: 2879, y: 900))
        #expect(nearest(-300, -20) == DisplayPoint(x: 0, y: 1799))
        #expect(nearest(720, 2000) == DisplayPoint(x: 1440, y: 0))
        #expect(FileDragMachineView.nearestPixel(at: .zero, in: .zero, width: 2880, height: 1800) == nil)
    }

    // The centre of a pixel lies in it, so a nudge's step and its way back land on the pixels meant.
    @Test func thePixelsCentreMapsBack() {
        let edge = DisplayPoint(x: 2879, y: 300)
        for pixel in [DisplayPoint(x: 0, y: 0), edge, FileDragOut.aside(of: edge)] {
            let location = FileDragMachineView.location(of: pixel, in: bounds, width: 2880, height: 1800)
            #expect(FileDragMachineView.pixel(at: location, in: bounds, width: 2880, height: 1800) == pixel)
        }
        #expect(FileDragOut.aside(of: DisplayPoint(x: 2879, y: 300)) == DisplayPoint(x: 2875, y: 300))
        #expect(FileDragOut.aside(of: DisplayPoint(x: 0, y: 300)) == DisplayPoint(x: 4, y: 300))
    }

    // Only a view given a drop handler takes files dragged onto it.
    @Test func registersForFileURLsOnlyWithADropHandler() {
        let taking = FileDragMachineView(
            dropFiles: { _, _ in }, dragOut: FileDragOut(take: { _, _ in [] }, copy: { _, _ in }))
        #expect(taking.registeredDraggedTypes == [.fileURL])
        let plain = FileDragMachineView(dropFiles: nil, dragOut: nil)
        #expect(plain.registeredDraggedTypes.isEmpty)
    }
}
