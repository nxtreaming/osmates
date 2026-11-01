import Foundation
import OSMatesDomain

// An adapter's error that stands for a ServiceError, so every surface gives that case's code and words (ADR-0130).
public protocol ServiceErrorConvertible: Error {
    var serviceError: ServiceError? { get }
}

extension Explanation {
    // Any error a client shows: a service error's own words, a job's failure as it came, or the error's text, whose
    // words are the guest's when nothing says they are OSMates' (ADR-0102).
    public init(_ error: any Error) {
        switch error {
        case let error as ServiceError: self = error.explanation
        case let failure as ServiceFailure: self = failure.explanation
        case let convertible as any ServiceErrorConvertible:
            self = convertible.serviceError?.explanation ?? Explanation(problem: ServiceError.text(of: error))
        default: self.init(problem: ServiceError.text(of: error))
        }
    }
}
