//
//  ExitNodeSelection.swift
//  NetbirdKit
//
//  The exit node rules shared by the app and the Shortcuts actions in the
//  widget extension: which routes are exit nodes, which one is in use, and
//  which select/deselect messages turn one choice into another. Pure, so the
//  rules can be unit tested without a tunnel.
//

import Foundation

enum ExitNodeSelection {

    enum Failure: Error, Equatable {
        /// The requested exit node is not in the current network map.
        case notFound(String)
    }

    /// The messages that apply a choice, in order: every deselect first, then
    /// the select. Exit nodes are mutually exclusive, and the core can drop a
    /// node that is selected while a sibling's deselect is still in flight.
    struct Plan: Equatable {
        var deselect: [String] = []
        var select: String?

        /// True when the choice is already in force.
        var isEmpty: Bool { deselect.isEmpty && select == nil }
    }

    static func exitNodes(in routes: [RoutesSelectionInfo]) -> [RoutesSelectionInfo] {
        routes.filter { $0.isExitNode }
    }

    /// The exit node in use. The core allows only one, but if it ever reports
    /// more, the first one wins, as in the app's selector.
    static func selected(in routes: [RoutesSelectionInfo]) -> RoutesSelectionInfo? {
        exitNodes(in: routes).first { $0.selected }
    }

    /// Plans the switch to `target`, a route name, or to no exit node when
    /// `target` is nil. Non-exit routes are never touched.
    static func plan(routes: [RoutesSelectionInfo], target: String?) throws -> Plan {
        let nodes = exitNodes(in: routes)
        guard let target else {
            return Plan(deselect: nodes.filter { $0.selected }.map(\.name))
        }
        guard let node = nodes.first(where: { $0.name == target }) else {
            throw Failure.notFound(target)
        }
        let others = nodes.filter { $0.selected && $0.name != target }.map(\.name)
        return Plan(deselect: others, select: node.selected ? nil : node.name)
    }
}

/// What the Shortcuts picker offers: an exit node, or none. Its identifier is
/// saved in the user's shortcuts. A route can have any name, so the two kinds
/// carry different prefixes and no route name can be read as "None".
struct ExitNodeChoice: Equatable {
    private static let noneIdentifier = "none"
    private static let routePrefix = "route:"

    /// The route's name, or nil for no exit node.
    let routeName: String?

    init(routeName: String?) {
        self.routeName = routeName
    }

    init?(identifier: String) {
        if identifier == Self.noneIdentifier {
            routeName = nil
        } else if identifier.hasPrefix(Self.routePrefix) {
            routeName = String(identifier.dropFirst(Self.routePrefix.count))
        } else {
            return nil
        }
    }

    var identifier: String {
        routeName.map { Self.routePrefix + $0 } ?? Self.noneIdentifier
    }
}
