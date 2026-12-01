import Foundation
import Testing

@testable import OSMatesReports

@Suite(.timeLimit(.minutes(1))) struct MetricKitHangsTests {
    @Test func findsTheImagesThisProcessLoads() {
        let images = MetricKitHangs.loadedImages()
        #expect(images.values.contains { $0.hasPrefix("/usr/lib/") })
        #expect(images.values.contains { $0.hasPrefix("/System/Library/Frameworks/") })
    }
}
