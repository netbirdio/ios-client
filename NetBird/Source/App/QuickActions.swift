//
//  QuickActions.swift
//  NetBird
//
//  Home Screen quick actions (touch and hold the app icon). The app sets them
//  from its state whenever the connection, the exit nodes, the profile or the
//  MDM policy change. A tap takes the activation path the widget's deep links
//  take: Connect and Disconnect are the widget's own netbird:// links, the
//  others are AppActions, which no other app can trigger.
//

import Foundation

enum QuickAction: Equatable {
    case connect
    case disconnect
    case useExitNode(String)
    case stopExitNode
    case switchProfile(id: String, name: String)
    case showPeers

    /// The app state the list is built from.
    struct State {
        var vpnState: VPNDisplayState = .disconnected
        var exitNodes: [String] = []
        var selectedExitNode: String?
        var lastExitNode: String?
        var profiles: [Profile] = []
        var lastOtherProfileID: String?
        var networksManaged = false
        var profilesManaged = false
    }

    /// At most four actions, which is what the Home Screen shows: the
    /// connection, the exit node, the profile and the peer list, each only
    /// when it applies. Actions MDM manages are left out.
    static func actions(for state: State) -> [QuickAction] {
        var actions: [QuickAction] = []

        // Mid-transition the deep links do nothing, so nothing is offered.
        switch state.vpnState {
        case .disconnected: actions.append(.connect)
        case .connected: actions.append(.disconnect)
        case .connecting, .disconnecting: break
        }

        // Exit nodes exist only in the network map of a running tunnel.
        if !state.networksManaged, state.vpnState == .connected, !state.exitNodes.isEmpty {
            if state.selectedExitNode != nil {
                actions.append(.stopExitNode)
            } else if let last = state.lastExitNode, state.exitNodes.contains(last) {
                actions.append(.useExitNode(last))
            } else if state.exitNodes.count == 1 {
                actions.append(.useExitNode(state.exitNodes[0]))
            }
        }

        if !state.profilesManaged {
            let others = state.profiles.filter { !$0.isActive }
            if let last = others.first(where: { $0.id == state.lastOtherProfileID }) {
                actions.append(.switchProfile(id: last.id, name: last.name))
            } else if others.count == 1 {
                actions.append(.switchProfile(id: others[0].id, name: others[0].name))
            }
        }

        actions.append(.showPeers)
        return actions
    }

    // MARK: - Shortcut item encoding

    static let typePrefix = "io.netbird.quickAction."
    private static let keyExitNode = "exitNode"
    private static let keyProfileID = "profileID"
    private static let keyProfileName = "profileName"

    var type: String {
        let name: String
        switch self {
        case .connect: name = "connect"
        case .disconnect: name = "disconnect"
        case .useExitNode: name = "useExitNode"
        case .stopExitNode: name = "stopExitNode"
        case .switchProfile: name = "switchProfile"
        case .showPeers: name = "showPeers"
        }
        return Self.typePrefix + name
    }

    /// Kept even when names are hidden: the system stores it with the item
    /// but never shows it.
    var userInfo: [String: String] {
        switch self {
        case .useExitNode(let name): return [Self.keyExitNode: name]
        case .switchProfile(let id, let name): return [Self.keyProfileID: id, Self.keyProfileName: name]
        default: return [:]
        }
    }

    init?(type: String, userInfo: [String: Any]?) {
        guard type.hasPrefix(Self.typePrefix) else { return nil }
        let info = userInfo ?? [:]
        switch type.dropFirst(Self.typePrefix.count) {
        case "connect": self = .connect
        case "disconnect": self = .disconnect
        case "useExitNode":
            guard let name = info[Self.keyExitNode] as? String else { return nil }
            self = .useExitNode(name)
        case "stopExitNode": self = .stopExitNode
        case "switchProfile":
            guard let id = info[Self.keyProfileID] as? String else { return nil }
            self = .switchProfile(id: id, name: info[Self.keyProfileName] as? String ?? id)
        case "showPeers": self = .showPeers
        default: return nil
        }
    }

    /// Title and subtitle on the Home Screen. Exit node and profile names are
    /// shown without unlocking the app, so they can be hidden in Settings.
    func labels(showNames: Bool) -> (title: String, subtitle: String?) {
        switch self {
        case .connect: return (String(localized: "Connect"), nil)
        case .disconnect: return (String(localized: "Disconnect"), nil)
        case .useExitNode(let name): return (String(localized: "Use Exit Node"), showNames ? name : nil)
        case .stopExitNode: return (String(localized: "Stop Using Exit Node"), nil)
        case .switchProfile(_, let name): return (String(localized: "Switch Profile"), showNames ? name : nil)
        case .showPeers: return (String(localized: "Show Peers"), nil)
        }
    }

    var systemImageName: String {
        switch self {
        case .connect: return "lock.shield"
        case .disconnect: return "lock.slash"
        case .useExitNode: return "arrow.triangle.branch"
        case .stopExitNode: return "xmark.circle"
        case .switchProfile: return "person.2"
        case .showPeers: return "person.3"
        }
    }

    // MARK: - Routing

    enum Route: Equatable {
        /// One of the widget's deep links, handled by `WidgetURLAction`.
        case url(URL)
        case action(AppAction)
    }

    var route: Route {
        switch self {
        case .connect: return .url(URL(string: "netbird://connect")!)
        case .disconnect: return .url(URL(string: "netbird://disconnect")!)
        case .useExitNode(let name): return .action(.setExitNode(name: name))
        case .stopExitNode: return .action(.setExitNode(name: nil))
        case .switchProfile(let id, _): return .action(.switchProfile(id: id))
        case .showPeers: return .action(.showPeers)
        }
    }
}

#if os(iOS)
import UIKit

extension QuickAction {
    static let keyShowNames = "netbird.quickActions.showNames"
    static let keyLastExitNode = "netbird.quickActions.lastExitNode"
    static let keyLastOtherProfile = "netbird.quickActions.lastOtherProfile"

    static var showNames: Bool {
        UserDefaults.standard.object(forKey: keyShowNames) as? Bool ?? true
    }

    func shortcutItem(showNames: Bool) -> UIApplicationShortcutItem {
        let labels = labels(showNames: showNames)
        return UIApplicationShortcutItem(
            type: type,
            localizedTitle: labels.title,
            localizedSubtitle: labels.subtitle,
            icon: UIApplicationShortcutIcon(systemImageName: systemImageName),
            userInfo: userInfo as [String: NSSecureCoding]
        )
    }

    init?(_ item: UIApplicationShortcutItem) {
        self.init(type: item.type, userInfo: item.userInfo)
    }
}

/// Takes a tapped quick action to the activation path in `NetBirdApp`.
@MainActor
enum QuickActionRouter {
    private static var pendingURL: URL?

    static func receive(_ item: UIApplicationShortcutItem) {
        guard let action = QuickAction(item) else { return }
        switch action.route {
        case .url(let url):
            pendingURL = url
            NotificationCenter.default.post(name: AppActionInbox.didSubmit, object: nil)
        case .action(let appAction):
            Task { @MainActor in
                // A cold launch loads the view model first; allow for that.
                if case .failure(let error) = await AppActionInbox.shared.submit(appAction, timeout: 60) {
                    AppLogger.shared.log("Quick action \(action.type) not run: \(error.message)")
                }
            }
        }
    }

    static func takePendingURL() -> URL? {
        defer { pendingURL = nil }
        return pendingURL
    }
}

/// Receives quick actions tapped while the app is running. A cold launch
/// delivers its item in `AppDelegate.application(_:configurationForConnecting:options:)`.
final class QuickActionSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene,
                     performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        let known = QuickAction(shortcutItem) != nil
        Task { @MainActor in QuickActionRouter.receive(shortcutItem) }
        completionHandler(known)
    }
}
#endif
