//
//  WidgetURLActionTests.swift
//  NetBirdTests
//

import XCTest
@testable import NetBird

final class WidgetURLActionTests: XCTestCase {

    private let login = URL(string: "netbird://login")!
    private let connect = URL(string: "netbird://connect")!
    private let disconnect = URL(string: "netbird://disconnect")!

    func testLoginLinkConnectsOnlyAStoppedTunnel() {
        XCTAssertEqual(WidgetURLAction.resolve(login, state: .disconnected), .connect)
        XCTAssertEqual(WidgetURLAction.resolve(login, state: .connected), .none)
        XCTAssertEqual(WidgetURLAction.resolve(login, state: .connecting), .none)
        XCTAssertEqual(WidgetURLAction.resolve(login, state: .disconnecting), .none)
    }

    func testConnectLinkConnectsOnlyAStoppedTunnel() {
        XCTAssertEqual(WidgetURLAction.resolve(connect, state: .disconnected), .connect)
        XCTAssertEqual(WidgetURLAction.resolve(connect, state: .connected), .none)
        XCTAssertEqual(WidgetURLAction.resolve(connect, state: .connecting), .none)
        XCTAssertEqual(WidgetURLAction.resolve(connect, state: .disconnecting), .none)
    }

    func testDisconnectLinkDisconnectsOnlyAConnectedTunnel() {
        XCTAssertEqual(WidgetURLAction.resolve(disconnect, state: .connected), .disconnect)
        XCTAssertEqual(WidgetURLAction.resolve(disconnect, state: .disconnected), .none)
        XCTAssertEqual(WidgetURLAction.resolve(disconnect, state: .connecting), .none)
        XCTAssertEqual(WidgetURLAction.resolve(disconnect, state: .disconnecting), .none)
    }

    func testLoginAndConnectLinksLeaveAnOpenSignInAlone() {
        XCTAssertEqual(WidgetURLAction.resolve(login, state: .disconnected, loginInProgress: true), .none)
        XCTAssertEqual(WidgetURLAction.resolve(connect, state: .disconnected, loginInProgress: true), .none)
    }

    func testOtherLinksDoNothing() {
        XCTAssertEqual(WidgetURLAction.resolve(URL(string: "netbird://unknown")!, state: .disconnected), .none)
        XCTAssertEqual(WidgetURLAction.resolve(URL(string: "https://login")!, state: .disconnected), .none)
    }
}
