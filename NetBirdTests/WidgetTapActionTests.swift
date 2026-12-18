//
//  WidgetTapActionTests.swift
//  NetBirdTests
//

import XCTest

// WidgetTapAction.swift is built into this target too: widget extension code
// is not part of the app module.
final class WidgetTapActionTests: XCTestCase {

    private func resolve(
        isConnected: Bool = false,
        isTransitioning: Bool = false,
        needsAppSetup: Bool = false,
        loginRequired: Bool = false,
        onDemandEnabled: Bool = false
    ) -> WidgetTapAction {
        WidgetTapAction.resolve(
            isConnected: isConnected,
            isTransitioning: isTransitioning,
            needsAppSetup: needsAppSetup,
            loginRequired: loginRequired,
            onDemandEnabled: onDemandEnabled
        )
    }

    func testConnectedWithOnDemandOpensAppToDisconnect() {
        XCTAssertEqual(resolve(isConnected: true, onDemandEnabled: true), .openDisconnect)
    }

    func testConnectedWithoutOnDemandDisconnectsInPlace() {
        XCTAssertEqual(resolve(isConnected: true), .toggle(connect: false))
    }

    func testDisconnectedWithOnDemandConnectsInPlace() {
        XCTAssertEqual(resolve(onDemandEnabled: true), .toggle(connect: true))
    }

    func testDisconnectedWithoutOnDemandConnectsInPlace() {
        XCTAssertEqual(resolve(), .toggle(connect: true))
    }

    func testLoginRequiredWinsOverOnDemand() {
        XCTAssertEqual(resolve(needsAppSetup: true, loginRequired: true, onDemandEnabled: true), .openLogin)
    }

    func testLoginRequiredWinsOverTransition() {
        XCTAssertEqual(resolve(isTransitioning: true, loginRequired: true), .openLogin)
    }

    func testTransitionShowsProgressWithOnDemand() {
        XCTAssertEqual(resolve(isTransitioning: true, onDemandEnabled: true), .progress)
    }

    func testSetupNeededOpensAppToConnect() {
        XCTAssertEqual(resolve(needsAppSetup: true, onDemandEnabled: true), .openConnect)
    }

    func testConnectedWithStaleLoginFlagAndOnDemandOpensAppToDisconnect() {
        XCTAssertEqual(
            resolve(isConnected: true, needsAppSetup: true, loginRequired: true, onDemandEnabled: true),
            .openDisconnect
        )
    }
}
