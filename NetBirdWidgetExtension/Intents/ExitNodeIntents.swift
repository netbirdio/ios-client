import AppIntents
import NetworkExtension

/// An exit node as the Shortcuts app shows it: a route of the network map that
/// covers all traffic, or "None" for no exit node. The route's name is the
/// identifier the tunnel's Select/Deselect messages take; `ExitNodeChoice`
/// turns it into the id Shortcuts saves.
@available(iOS 16.0, *)
struct ExitNodeEntity: AppEntity {
    static let none = ExitNodeEntity(routeName: nil)

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Exit Node"
    static var defaultQuery = ExitNodeQuery()

    let choice: ExitNodeChoice

    var id: String { choice.identifier }
    /// Nil for "None".
    var routeName: String? { choice.routeName }

    init(routeName: String?) {
        choice = ExitNodeChoice(routeName: routeName)
    }

    init?(id: String) {
        guard let choice = ExitNodeChoice(identifier: id) else { return nil }
        self.choice = choice
    }

    var displayRepresentation: DisplayRepresentation {
        routeName.map { DisplayRepresentation(title: "\($0)") } ?? "None"
    }
}

@available(iOS 16.0, *)
struct ExitNodeQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ExitNodeEntity] {
        // A saved shortcut must keep resolving while the tunnel is down, so the
        // name is taken as is; SetExitNodeIntent checks it against the live map.
        identifiers.compactMap(ExitNodeEntity.init(id:))
    }

    func suggestedEntities() async throws -> [ExitNodeEntity] {
        var names = VPNIntentHelpers.defaults?.stringArray(forKey: WidgetConstants.keyExitNodes) ?? []
        if let manager = try? await VPNIntentHelpers.loadManager(),
           manager.connection.status == .connected,
           let routes = try? await VPNIntentHelpers.routes(manager: manager) {
            names = ExitNodeSelection.exitNodes(in: routes).map(\.name)
        }
        return [.none] + names.map { ExitNodeEntity(routeName: $0) }
    }
}

@available(iOS 16.0, *)
struct SetExitNodeIntent: AppIntent {
    static var title: LocalizedStringResource = "Set NetBird Exit Node"
    static var description: IntentDescription = "Route all traffic through an exit node, or stop using one."
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Exit Node")
    var exitNode: ExitNodeEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Use \(\.$exitNode) as NetBird exit node")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard !VPNIntentHelpers.networksManaged else {
            return .result(dialog: "Exit nodes are managed by your organization.")
        }
        guard let manager = try await VPNIntentHelpers.loadManager() else {
            return .result(dialog: "NetBird VPN is not configured.")
        }
        // The network map, and with it the exit nodes, exists only while the
        // tunnel runs.
        guard manager.connection.status == .connected else {
            return .result(dialog: "Connect NetBird VPN to change the exit node.")
        }

        let target = exitNode.routeName
        let routes = try await VPNIntentHelpers.routes(manager: manager)
        let plan: ExitNodeSelection.Plan
        do {
            plan = try ExitNodeSelection.plan(routes: routes, target: target)
        } catch ExitNodeSelection.Failure.notFound(let name) {
            return .result(dialog: "Exit node \(name) is not available.")
        }
        guard !plan.isEmpty else {
            return .result(dialog: target.map { "\($0) is already the exit node." } ?? "No exit node is in use.")
        }

        for name in plan.deselect {
            _ = try await VPNIntentHelpers.sendMessage("Deselect-\(name)", manager: manager)
        }
        if let name = plan.select {
            _ = try await VPNIntentHelpers.sendMessage("Select-\(name)", manager: manager)
        }

        // The extension acknowledges every select with "true", so only a fresh
        // read tells whether the core applied it.
        let applied = ExitNodeSelection.selected(in: try await VPNIntentHelpers.routes(manager: manager))
        switch (target, applied?.name) {
        case (nil, nil):
            return .result(dialog: "Stopped using an exit node.")
        case let (wanted?, current?) where wanted == current:
            return .result(dialog: "Using \(wanted) as exit node.")
        default:
            return .result(dialog: "NetBird did not apply the exit node change.")
        }
    }
}

@available(iOS 16.0, *)
struct GetExitNodeIntent: AppIntent {
    static var title: LocalizedStringResource = "Get NetBird Exit Node"
    static var description: IntentDescription = "Return the exit node in use, or None."
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ReturnsValue<ExitNodeEntity> & ProvidesDialog {
        guard let manager = try await VPNIntentHelpers.loadManager(),
              manager.connection.status == .connected else {
            return .result(value: .none, dialog: "NetBird VPN is not connected.")
        }
        guard let node = ExitNodeSelection.selected(in: try await VPNIntentHelpers.routes(manager: manager)) else {
            return .result(value: .none, dialog: "No exit node is in use.")
        }
        return .result(value: ExitNodeEntity(routeName: node.name), dialog: "The exit node is \(node.name).")
    }
}
