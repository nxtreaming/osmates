import Foundation
import OSMatesDomain

// The Mac's cameras, which Machine Settings offers for a machine's camera (ADR-0198). Listing them asks the person
// nothing.
public protocol MacCameraList: Sendable {
    func cameras() -> [MacCameraChoice]
}
