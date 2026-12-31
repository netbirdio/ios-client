//
//  RouteRefreshTests.swift
//  NetBirdTests
//
//  An exit node quick action on a cold launch waits for the network map.
//  Other readers can replace that read, and the wait must survive it.
//

import XCTest
@testable import NetBird

@MainActor
final class RouteRefreshTests: XCTestCase {

    private final class FakeAdapter: NetworkExtensionAdapter {
        var reads = 0
        var onRead: ((Int) -> Result<RoutesSelectionDetails, RouteRequestError>)?

        override func getRoutes(completion: @escaping (Result<RoutesSelectionDetails, RouteRequestError>) -> Void) {
            reads += 1
            if let result = onRead?(reads) { completion(result) }
        }
    }

    private let reply = RoutesSelectionDetails(all: false, append: false, routeSelectionInfo: [
        RoutesSelectionInfo(name: "home", network: "0.0.0.0/0", domains: nil, selected: false),
    ])

    func testReturnsOnceTheRoutesAreCached() async {
        let adapter = FakeAdapter()
        adapter.onRead = { _ in .success(self.reply) }
        let routes = RoutesViewModel(networkExtensionAdapter: adapter)
        XCTAssertTrue(routes.exitNodes.isEmpty)

        let read = await routes.refreshRoutes()

        XCTAssertTrue(read)
        XCTAssertEqual(routes.exitNodes.map(\.name), ["home"])
    }

    func testReadsAgainWhenAnotherReadReplacedThisOne() async {
        let adapter = FakeAdapter()
        let routes = RoutesViewModel(networkExtensionAdapter: adapter)
        adapter.onRead = { count in
            // The connection screen appears while the first read is on its way.
            if count == 1 { routes.getRoutes() }
            return .success(self.reply)
        }

        let read = await routes.refreshRoutes()

        XCTAssertTrue(read)
        XCTAssertEqual(adapter.reads, 3)
        XCTAssertEqual(routes.exitNodes.map(\.name), ["home"])
    }

    func testReportsATunnelThatDidNotAnswer() async {
        let adapter = FakeAdapter()
        adapter.onRead = { _ in .failure(.emptyResponse) }
        let routes = RoutesViewModel(networkExtensionAdapter: adapter)

        let read = await routes.refreshRoutes()

        XCTAssertFalse(read)
        XCTAssertEqual(adapter.reads, 1)
    }

    func testGivesUpWhenEveryReadIsReplaced() async {
        let adapter = FakeAdapter()
        let routes = RoutesViewModel(networkExtensionAdapter: adapter)
        adapter.onRead = { _ in
            routes.clearRoutes()
            return .success(self.reply)
        }

        let read = await routes.refreshRoutes()

        XCTAssertFalse(read)
        XCTAssertTrue(routes.routeInfo.isEmpty)
    }
}
