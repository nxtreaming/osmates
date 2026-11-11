import Foundation
import OSMatesDomain

// An Xcode of the Mac's, read by osmatesd when the template for Xcode work begins and again before its copy
// (ADR-0179).
public protocol HostXcode: Sendable {
    // Throws MachineRequestProblem.Reason: no app there, or not Xcode as Apple signed it.
    func xcode(at path: String) async throws -> XcodeApp
}
