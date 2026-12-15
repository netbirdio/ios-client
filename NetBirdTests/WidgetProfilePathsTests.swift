//
//  WidgetProfilePathsTests.swift
//  NetBirdTests
//
//  The widget, Control Center and Shortcuts start the tunnel with the profile
//  paths stored in the App Group. A profile switch must replace them, but must
//  not create them: their absence tells the widget the app has never started
//  the tunnel. Runs against a named suite, not the App Group.
//

import XCTest
@testable import NetBird

final class WidgetProfilePathsTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "nb-widget-paths-test-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
    }

    private var storedConfig: String? {
        defaults.string(forKey: GlobalConstants.keyWidgetActiveConfigPath)
    }

    private var storedState: String? {
        defaults.string(forKey: GlobalConstants.keyWidgetActiveStatePath)
    }

    private func store(config: String, state: String) {
        defaults.set(config, forKey: GlobalConstants.keyWidgetActiveConfigPath)
        defaults.set(state, forKey: GlobalConstants.keyWidgetActiveStatePath)
    }

    func testReplacesStoredPaths() {
        store(config: "/group/netbird.cfg", state: "/group/state.json")

        Preferences.updateWidgetProfilePaths(
            configPath: "/group/profiles/work.json",
            statePath: "/group/profiles/work.state.json",
            defaults: defaults
        )

        XCTAssertEqual(storedConfig, "/group/profiles/work.json")
        XCTAssertEqual(storedState, "/group/profiles/work.state.json")
    }

    func testCreatesNothingWhenNoPathsStored() {
        Preferences.updateWidgetProfilePaths(
            configPath: "/group/profiles/work.json",
            statePath: "/group/profiles/work.state.json",
            defaults: defaults
        )

        XCTAssertNil(storedConfig)
        XCTAssertNil(storedState)
    }

    func testKeepsStoredPairWhenConfigPathMissing() {
        store(config: "/group/netbird.cfg", state: "/group/state.json")

        Preferences.updateWidgetProfilePaths(
            configPath: nil,
            statePath: "/group/profiles/work.state.json",
            defaults: defaults
        )

        XCTAssertEqual(storedConfig, "/group/netbird.cfg")
        XCTAssertEqual(storedState, "/group/state.json")
    }

    func testKeepsStoredPairWhenStatePathMissing() {
        store(config: "/group/netbird.cfg", state: "/group/state.json")

        Preferences.updateWidgetProfilePaths(
            configPath: "/group/profiles/work.json",
            statePath: nil,
            defaults: defaults
        )

        XCTAssertEqual(storedConfig, "/group/netbird.cfg")
        XCTAssertEqual(storedState, "/group/state.json")
    }
}
