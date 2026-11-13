import Foundation
import OSMatesApplication
import OSMatesDomain

// The Mac's cameras as a test names them.
public struct FakeMacCameraList: MacCameraList {
    public var list: [MacCameraChoice]

    public init(_ list: [MacCameraChoice] = []) {
        self.list = list
    }

    public func cameras() -> [MacCameraChoice] {
        list
    }
}
