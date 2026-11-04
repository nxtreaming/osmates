import Foundation
import Testing

@testable import OSMatesVmnet

// Unit tests cannot make a vmnet network: the book holds the provider's bookkeeping (ADR-0148).
@Suite struct NetworkLeaseBookTests {
    @Test func releasesANetworkOnceItsLastLeaseEnds() {
        var book = NetworkLeaseBook()
        let lease = UUID()
        book.wait(for: "lab")
        book.lease(lease, name: "lab")
        #expect(book.endWait(for: "lab") == nil)
        #expect(book.name(of: lease) == "lab")

        #expect(book.release(lease) == "lab")
        #expect(!book.holds("lab") && book.name(of: lease) == nil)
        #expect(book.release(lease) == nil)
    }

    @Test func keepsANetworkWhileAnotherLeaseHoldsIt() {
        var book = NetworkLeaseBook()
        let (first, second) = (UUID(), UUID())
        book.lease(first, name: "lab")
        book.lease(second, name: "lab")

        #expect(book.release(first) == nil)
        #expect(book.release(second) == "lab")
    }

    @Test func aRequestWaitingOnTheCreationKeepsTheNetwork() {
        var book = NetworkLeaseBook()
        let (first, second) = (UUID(), UUID())
        book.wait(for: "lab")
        book.wait(for: "lab")
        book.lease(first, name: "lab")
        #expect(book.endWait(for: "lab") == nil)

        #expect(book.release(first) == nil)
        #expect(book.waiting(for: "lab") == 1)

        book.lease(second, name: "lab")
        #expect(book.endWait(for: "lab") == nil)
        #expect(book.release(second) == "lab")
    }

    // A creation that failed leaves nothing holding the name.
    @Test func aWaitThatEndsWithoutALeaseFreesTheName() {
        var book = NetworkLeaseBook()
        book.wait(for: "lab")

        #expect(book.endWait(for: "lab") == "lab")
        #expect(book.waiting(for: "lab") == 0)
    }

    @Test func aReleasedNameIsFreeForTheOtherKind() {
        var book = NetworkLeaseBook()
        let lease = UUID()
        book.lease(lease, name: "lab")
        #expect(book.release(lease) == "lab")

        book.wait(for: "lab")
        let other = UUID()
        book.lease(other, name: "lab")
        #expect(book.endWait(for: "lab") == nil && book.name(of: other) == "lab")
    }
}
