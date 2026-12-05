import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0236: New Machine and the welcome hand their creations to the library the same way.
extension LibraryModelTests {
    @Test func aHandOffSelectsTheCreationAndAsksToNotifyOnlyForALongInstallation() async throws {
        let model = makeModel()
        let running = try await run(model)
        var asks = 0
        model.asksToNotify = { asks += 1 }

        let debian = try #require(model.makeCreator(defaultUser: "me", availableKeys: []))
        debian.choose(id: "debian-13")
        await debian.estimateNow()
        await model.handOff(try #require(await debian.create()), from: debian)
        try await eventually(timeout: .seconds(3)) { model.selectedItem?.name == "debian" }
        #expect(asks == 0)

        let freeBSD = try #require(model.makeCreator(defaultUser: "me", availableKeys: []))
        freeBSD.choose(id: GuestImage.freeBSDID)
        await freeBSD.estimateNow()
        await model.handOff(try #require(await freeBSD.create()), from: freeBSD, selecting: false)
        try await eventually(timeout: .seconds(3)) { asks == 1 }
        try await eventually(timeout: .seconds(3)) { item(model, freeBSD.name) != nil }
        #expect(model.selectedItem?.name == "debian", "a second creation leaves the selection")
        running.cancel()
    }
}
