import Foundation
import XCTest

// Activity's toolbar and the Debug trail it can show instead of osmatesd's (ADR-0107 point 7, design 4.7).
extension UITestSupport {
    // The Debug build's trail in `folder`, with `rows` calls today and, with `deleted`, a throwaway clone of that name
    // made, used and deleted two days before (TestActivityTrail).
    @MainActor
    static func launch(trail folder: URL, rows: Int, deleted: String? = nil) -> XCUIApplication {
        let app = application()
        app.launchArguments += [
            "-TestActivityTrail", folder.appending(path: "trail").path, "-TestActivityRows", String(rows),
        ]
        if let deleted {
            app.launchArguments += ["-TestActivityDeleted", deleted]
        }
        app.launch()
        return app
    }

    // The window's toolbar holds them; macOS shows a toolbar's Picker as a pop-up button.
    @MainActor
    static func activityMachine(in window: XCUIElement) -> XCUIElement {
        window.popUpButtons["library.machineFilter"]
    }

    @MainActor
    static func activityRange(in window: XCUIElement) -> XCUIElement {
        window.popUpButtons["agents.activity.range"]
    }

    @MainActor
    static func activityFrom(in window: XCUIElement) -> XCUIElement {
        window.popUpButtons["agents.activity.from"]
    }

    // A pop-up button's item, chosen from its menu.
    @MainActor
    static func choose(_ title: String, in popUp: XCUIElement) {
        XCTAssertTrue(popUp.waitForExistence(timeout: 10))
        popUp.click()
        let item = popUp.menuItems[title]
        XCTAssertTrue(item.waitForExistence(timeout: 10), "\(title) in \(popUp.identifier)")
        item.click()
    }

    // A pop-up button reads its choice as its value.
    @MainActor
    static func chosen(in popUp: XCUIElement) -> String {
        popUp.value as? String ?? ""
    }

    // The search field reads its prompt as its value while it is empty.
    @MainActor
    static func searchText(_ field: XCUIElement) -> String {
        let value = field.value as? String ?? ""
        return value == field.placeholderValue ? "" : value
    }
}
