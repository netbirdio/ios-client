//
//  ExitNodeSelectionTests.swift
//  NetBirdTests
//
//  The plan SetExitNodeIntent sends to the tunnel: deselect every other exit
//  node, then select the new one, and never touch non-exit routes.
//

import XCTest
@testable import NetBird

final class ExitNodeSelectionTests: XCTestCase {

    private func route(_ name: String, _ network: String, selected: Bool = false) -> RoutesSelectionInfo {
        RoutesSelectionInfo(name: name, network: network, domains: nil, selected: selected)
    }

    private lazy var routes: [RoutesSelectionInfo] = [
        route("home", "0.0.0.0/0", selected: true),
        route("office", "0.0.0.0/0,::/0"),
        route("lan", "192.168.1.0/24", selected: true),
    ]

    func testExitNodesSkipOtherRoutes() {
        XCTAssertEqual(ExitNodeSelection.exitNodes(in: routes).map(\.name), ["home", "office"])
    }

    func testSelectedIsTheExitNodeInUse() {
        XCTAssertEqual(ExitNodeSelection.selected(in: routes)?.name, "home")
    }

    func testSwitchDeselectsTheOldNodeFirst() throws {
        XCTAssertEqual(
            try ExitNodeSelection.plan(routes: routes, target: "office"),
            .init(deselect: ["home"], select: "office")
        )
    }

    func testNoneDeselectsOnlyExitNodes() throws {
        XCTAssertEqual(try ExitNodeSelection.plan(routes: routes, target: nil), .init(deselect: ["home"]))
    }

    func testChoosingTheNodeInUseIsEmpty() throws {
        XCTAssertTrue(try ExitNodeSelection.plan(routes: routes, target: "home").isEmpty)
    }

    func testNoneWithoutExitNodeIsEmpty() throws {
        let plain = [route("lan", "192.168.1.0/24", selected: true)]
        XCTAssertTrue(try ExitNodeSelection.plan(routes: plain, target: nil).isEmpty)
    }

    func testNonExitRouteIsNotAnExitNode() {
        XCTAssertThrowsError(try ExitNodeSelection.plan(routes: routes, target: "lan")) { error in
            XCTAssertEqual(error as? ExitNodeSelection.Failure, .notFound("lan"))
        }
    }

    func testUnknownNodeFails() {
        XCTAssertThrowsError(try ExitNodeSelection.plan(routes: routes, target: "gone")) { error in
            XCTAssertEqual(error as? ExitNodeSelection.Failure, .notFound("gone"))
        }
    }

    func testSeveralSelectedNodesAreAllDeselected() throws {
        let both = [route("a", "0.0.0.0/0", selected: true), route("b", "::/0", selected: true), route("c", "0.0.0.0/0")]
        XCTAssertEqual(try ExitNodeSelection.plan(routes: both, target: "c"), .init(deselect: ["a", "b"], select: "c"))
    }

    // MARK: - Tunnel reply

    /// PacketTunnelProvider answers "GetRoutes" with a property list.
    func testProviderReplyIsReadAsPropertyList() throws {
        let reply = try PropertyListEncoder().encode(
            RoutesSelectionDetails(all: false, append: false, routeSelectionInfo: routes)
        )

        XCTAssertEqual(try RoutesSelectionDetails(providerReply: reply).routeSelectionInfo, routes)
    }

    // MARK: - Shortcuts choice

    func testChoiceIdentifiersRoundTrip() {
        // Routes named like an identifier of "None" stay routes.
        for name in [nil, "home", "", "none", "route:home", "io.netbird.exitNode.none"] {
            let choice = ExitNodeChoice(routeName: name)
            XCTAssertEqual(ExitNodeChoice(identifier: choice.identifier), choice)
        }
    }

    func testNoRouteNameSharesTheIdentifierOfNone() {
        let none = ExitNodeChoice(routeName: nil).identifier
        XCTAssertNotEqual(ExitNodeChoice(routeName: none).identifier, none)
    }

    func testUnknownChoiceIdentifierIsRejected() {
        XCTAssertNil(ExitNodeChoice(identifier: "home"))
    }
}
