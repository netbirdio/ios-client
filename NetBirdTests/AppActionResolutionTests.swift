//
//  AppActionResolutionTests.swift
//  NetBirdTests
//
//  What a profile switch from Shortcuts does in each state.
//

import XCTest
@testable import NetBird

final class AppActionResolutionTests: XCTestCase {

    private let profiles = [
        Profile(id: "default", name: "default", email: "", isActive: true),
        Profile(id: "work", name: "Work", email: "", isActive: false),
    ]

    private func resolve(_ id: String, managed: Bool = false, login: Bool = false) -> AppActionResolution {
        AppActionResolution.resolve(
            .switchProfile(id: id),
            in: AppActionContext(profiles: profiles, profilesManaged: managed, loginInProgress: login)
        )
    }

    func testSwitchesToAnInactiveProfile() {
        XCTAssertEqual(resolve("work"), .switchProfile(id: "work"))
    }

    func testActiveProfileIsRefused() {
        XCTAssertEqual(resolve("default"), .refused("default is already the active profile."))
    }

    func testUnknownProfileIsRefused() {
        XCTAssertEqual(resolve("gone"), .refused("The profile no longer exists."))
    }

    func testManagedProfilesWinOverEverything() {
        XCTAssertEqual(resolve("gone", managed: true, login: true),
                       .refused("Profile management is disabled by your organization."))
    }

    func testOpenSignInIsLeftAlone() {
        XCTAssertEqual(resolve("work", login: true), .refused("Finish signing in first."))
    }
}
