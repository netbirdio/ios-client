//
//  GlobalConstantsTests.swift
//  NetBirdTests
//

import XCTest
@testable import NetBird

final class GlobalConstantsTests: XCTestCase {

    func testForceRelayConnectionKey() {
        XCTAssertEqual(GlobalConstants.keyForceRelayConnection, "isConnectionForceRelayed")
    }

    func testLoginRequiredKey() {
        XCTAssertEqual(GlobalConstants.keyLoginRequired, "netbird.loginRequired")
    }

    func testWidgetLoginRequiredKeyIsSeparate() {
        XCTAssertEqual(GlobalConstants.keyWidgetLoginRequired, "netbird.widget.loginRequired")
        XCTAssertNotEqual(GlobalConstants.keyWidgetLoginRequired, GlobalConstants.keyLoginRequired)
    }

    func testUserPreferencesSuiteName() {
        XCTAssertEqual(GlobalConstants.userPreferencesSuiteName, "group.io.netbird.app")
    }
}
