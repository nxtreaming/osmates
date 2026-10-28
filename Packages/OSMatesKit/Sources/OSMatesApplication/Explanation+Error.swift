import Foundation
import OSMatesDomain

extension Explanation {
    // Any error a client shows: a service error's own words, a job's failure as it came, or the error's text, whose
    // words are the guest's when nothing says they are OSMates' (ADR-0102).
    public init(_ error: any Error) {
        switch error {
        case let error as ServiceError: self = error.explanation
        case let failure as ServiceFailure: self = failure.explanation
        default: self.init(problem: ServiceError.text(of: error))
        }
    }
}
