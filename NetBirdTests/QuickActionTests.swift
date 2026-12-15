//
//  QuickActionTests.swift
//  NetBirdTests
//
//  Which Home Screen quick actions the app offers in each state, and that a
//  tapped item comes back as the action it was built from.
//

import XCTest
@testable import NetBird

final class QuickActionTests: XCTestCase {

    private let home = Profile(id: "default", name: "default", email: "", isActive: true)
    private let work = Profile(id: "work", name: "Work", email: "", isActive: false)
    private let lab = Profile(id: "lab", name: "Lab", email: "", isActive: false)

    private func actions(_ configure: (inout QuickAction.State) -> Void = { _ in }) -> [QuickAction] {
        var state = QuickAction.State()
        configure(&state)
        return QuickAction.actions(for: state)
    }

    func testDisconnectedOffersConnectAndPeers() {
        XCTAssertEqual(actions(), [.connect, .showPeers])
    }

    func testTransitionOffersNoConnectionAction() {
        XCTAssertEqual(actions { $0.vpnState = .connecting }, [.showPeers])
        XCTAssertEqual(actions { $0.vpnState = .disconnecting }, [.showPeers])
    }

    func testConnectedWithExitNodeInUseOffersStop() {
        let result = actions {
            $0.vpnState = .connected
            $0.exitNodes = ["home", "office"]
            $0.selectedExitNode = "office"
            $0.lastExitNode = "home"
        }
        XCTAssertEqual(result, [.disconnect, .stopExitNode, .showPeers])
    }

    func testConnectedOffersTheLastExitNode() {
        let result = actions {
            $0.vpnState = .connected
            $0.exitNodes = ["home", "office"]
            $0.lastExitNode = "office"
        }
        XCTAssertEqual(result, [.disconnect, .useExitNode("office"), .showPeers])
    }

    func testLastExitNodeThatIsGoneFallsBackToTheOnlyOne() {
        let result = actions {
            $0.vpnState = .connected
            $0.exitNodes = ["home"]
            $0.lastExitNode = "gone"
        }
        XCTAssertEqual(result, [.disconnect, .useExitNode("home"), .showPeers])
    }

    func testSeveralExitNodesWithoutHistoryOfferNone() {
        let result = actions {
            $0.vpnState = .connected
            $0.exitNodes = ["home", "office"]
        }
        XCTAssertEqual(result, [.disconnect, .showPeers])
    }

    func testExitNodesNeedARunningTunnel() {
        let result = actions {
            $0.exitNodes = ["home"]
            $0.lastExitNode = "home"
        }
        XCTAssertEqual(result, [.connect, .showPeers])
    }

    func testManagedNetworksHideExitNodeActions() {
        let result = actions {
            $0.vpnState = .connected
            $0.exitNodes = ["home"]
            $0.selectedExitNode = "home"
            $0.networksManaged = true
        }
        XCTAssertEqual(result, [.disconnect, .showPeers])
    }

    func testSingleOtherProfileIsOffered() {
        XCTAssertEqual(actions { $0.profiles = [home, work] },
                       [.connect, .switchProfile(id: "work", name: "Work"), .showPeers])
    }

    func testLastOtherProfileWinsAmongSeveral() {
        let result = actions {
            $0.profiles = [home, work, lab]
            $0.lastOtherProfileID = "lab"
        }
        XCTAssertEqual(result, [.connect, .switchProfile(id: "lab", name: "Lab"), .showPeers])
    }

    func testSeveralProfilesWithoutHistoryOfferNone() {
        XCTAssertEqual(actions { $0.profiles = [home, work, lab] }, [.connect, .showPeers])
    }

    func testLastProfileThatIsNowActiveIsNotOffered() {
        let result = actions {
            $0.profiles = [home, work, lab]
            $0.lastOtherProfileID = "default"
        }
        XCTAssertEqual(result, [.connect, .showPeers])
    }

    func testManagedProfilesHideTheProfileAction() {
        let result = actions {
            $0.profiles = [home, work]
            $0.profilesManaged = true
        }
        XCTAssertEqual(result, [.connect, .showPeers])
    }

    func testAllFourAtOnce() {
        let result = actions {
            $0.vpnState = .connected
            $0.exitNodes = ["home"]
            $0.profiles = [home, work]
        }
        XCTAssertEqual(result, [.disconnect, .useExitNode("home"), .switchProfile(id: "work", name: "Work"), .showPeers])
    }

    func testItemsDecodeToTheSameAction() {
        let all: [QuickAction] = [.connect, .disconnect, .useExitNode("home"), .stopExitNode,
                                  .switchProfile(id: "work", name: "Work"), .showPeers]
        for action in all {
            XCTAssertEqual(QuickAction(type: action.type, userInfo: action.userInfo), action)
        }
    }

    func testForeignOrIncompleteItemsAreIgnored() {
        XCTAssertNil(QuickAction(type: "com.example.connect", userInfo: nil))
        XCTAssertNil(QuickAction(type: QuickAction.typePrefix + "useExitNode", userInfo: nil))
        XCTAssertNil(QuickAction(type: QuickAction.typePrefix + "unknown", userInfo: nil))
    }

    func testHiddenNamesLeaveGenericTitles() {
        XCTAssertEqual(QuickAction.useExitNode("home").labels(showNames: false).subtitle, nil)
        XCTAssertEqual(QuickAction.switchProfile(id: "work", name: "Work").labels(showNames: false).subtitle, nil)
        XCTAssertEqual(QuickAction.useExitNode("home").labels(showNames: true).subtitle, "home")
    }

    func testConnectionActionsReuseTheWidgetLinks() {
        XCTAssertEqual(QuickAction.connect.route, .url(URL(string: "netbird://connect")!))
        XCTAssertEqual(QuickAction.disconnect.route, .url(URL(string: "netbird://disconnect")!))
        XCTAssertEqual(QuickAction.stopExitNode.route, .action(.setExitNode(name: nil)))
        XCTAssertEqual(QuickAction.switchProfile(id: "work", name: "Work").route, .action(.switchProfile(id: "work")))
    }
}
