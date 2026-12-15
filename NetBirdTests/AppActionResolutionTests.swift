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

    // MARK: - Exit node

    private let routes = [
        RoutesSelectionInfo(name: "home", network: "0.0.0.0/0", domains: nil, selected: true),
        RoutesSelectionInfo(name: "office", network: "::/0", domains: nil, selected: false),
    ]

    private func resolveExitNode(_ name: String?, connected: Bool = true, managed: Bool = false) -> AppActionResolution {
        AppActionResolution.resolve(
            .setExitNode(name: name),
            in: AppActionContext(isConnected: connected, routes: routes, networksManaged: managed)
        )
    }

    func testExitNodeSwitchIsResolved() {
        XCTAssertEqual(resolveExitNode("office"), .setExitNode(name: "office"))
        XCTAssertEqual(resolveExitNode(nil), .setExitNode(name: nil))
    }

    func testExitNodeInUseIsRefused() {
        XCTAssertEqual(resolveExitNode("home"), .refused("home is already the exit node."))
    }

    func testGoneExitNodeIsRefused() {
        XCTAssertEqual(resolveExitNode("gone"), .refused("Exit node gone is not available."))
    }

    func testExitNodeNeedsATunnel() {
        XCTAssertEqual(resolveExitNode("office", connected: false),
                       .refused("Connect NetBird VPN to change the exit node."))
    }

    func testManagedNetworksWinOverTheTunnelState() {
        XCTAssertEqual(resolveExitNode("office", connected: false, managed: true),
                       .refused("Exit nodes are managed by your organization."))
    }

    func testShowPeersIsAlwaysResolved() {
        XCTAssertEqual(AppActionResolution.resolve(.showPeers, in: AppActionContext()), .showPeers)
    }
}
