import AppIntents
import NetworkExtension
import WidgetKit

/// Shared helpers used across all VPN intents.
@available(iOS 16.0, *)
enum VPNIntentHelpers {

    static func loadManager() async throws -> NETunnelProviderManager? {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        if let first = managers.first { return first }

        // On first widget process startup NE preferences can return empty; retry once.
        try await Task.sleep(nanoseconds: 300_000_000)
        return try await NETunnelProviderManager.loadAllFromPreferences().first
    }

    static var defaults: UserDefaults? {
        UserDefaults(suiteName: WidgetConstants.appGroupSuite)
    }

    static var isLoginRequired: Bool {
        defaults?.bool(forKey: WidgetConstants.keyWidgetLoginRequired) ?? false
    }

    /// Enables the NetBird configuration if the system disabled it, which happens
    /// whenever another VPN app was used since the last NetBird connection.
    /// Starting a disabled configuration fails with `configurationDisabled`.
    static func enableIfNeeded(manager: NETunnelProviderManager) async throws {
        guard !manager.isEnabled else { return }
        manager.isEnabled = true
        try await manager.saveToPreferences()
        // A saved manager must be reloaded before its tunnel can be started.
        try await manager.loadFromPreferences()
    }

    /// Enables the configuration if needed, then starts the tunnel.
    static func startTunnel(manager: NETunnelProviderManager) async throws {
        try await enableIfNeeded(manager: manager)
        guard let session = manager.connection as? NETunnelProviderSession else {
            throw NEVPNError(.configurationInvalid)
        }
        try startTunnel(session: session)
    }

    /// Starts the VPN tunnel with the active profile paths so PacketTunnelProvider
    /// can locate the correct config file even when the main app is not running.
    /// Returns an error if startVPNTunnel fails (callers should handle/log it).
    @discardableResult
    static func startTunnel(session: NETunnelProviderSession) throws -> Bool {
        var options: [String: NSObject] = [:]
        if let configPath = defaults?.string(forKey: WidgetConstants.keyActiveConfigPath) {
            options["configPath"] = configPath as NSObject
        }
        if let statePath = defaults?.string(forKey: WidgetConstants.keyActiveStatePath) {
            options["statePath"] = statePath as NSObject
        }
        try session.startVPNTunnel(options: options.isEmpty ? nil : options)
        return true
    }

    enum MessageError: LocalizedError {
        case noSession
        case noReply

        var errorDescription: String? {
            switch self {
            case .noSession: return String(localized: "NetBird VPN is not running.")
            case .noReply: return String(localized: "NetBird VPN did not answer.")
            }
        }
    }

    /// Sends one of the tunnel provider's app messages ("GetRoutes",
    /// "Select-<id>", "Deselect-<id>") and returns its reply. Bounded like the
    /// app's route requests: an extension that never answers fails the call
    /// instead of stalling the intent.
    static func sendMessage(_ message: String, manager: NETunnelProviderManager,
                            timeout: TimeInterval = 10) async throws -> Data? {
        guard let session = manager.connection as? NETunnelProviderSession,
              let data = message.data(using: .utf8) else {
            throw MessageError.noSession
        }
        return try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var done = false
            let finish: (Result<Data?, Error>) -> Void = { result in
                lock.lock()
                defer { lock.unlock() }
                guard !done else { return }
                done = true
                continuation.resume(with: result)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.failure(MessageError.noReply))
            }
            do {
                try session.sendProviderMessage(data) { reply in finish(.success(reply)) }
            } catch {
                finish(.failure(error))
            }
        }
    }

    /// Reads the network map from the running tunnel.
    static func routes(manager: NETunnelProviderManager) async throws -> [RoutesSelectionInfo] {
        guard let reply = try await sendMessage("GetRoutes", manager: manager) else {
            throw MessageError.noReply
        }
        let routes = try JSONDecoder().decode(RoutesSelectionDetails.self, from: reply).routeSelectionInfo
        defaults?.set(ExitNodeSelection.exitNodes(in: routes).map(\.name), forKey: WidgetConstants.keyExitNodes)
        return routes
    }

    /// Whether MDM manages networks, as the app last saw it. Exit node
    /// actions are refused then, like the hidden Resources tab in the app.
    static var networksManaged: Bool {
        defaults?.bool(forKey: WidgetConstants.keyNetworksManaged) ?? false
    }

    @discardableResult
    static func waitForStableState(manager: NETunnelProviderManager) async -> WidgetVPNStatus {
        let deadline = Date().addingTimeInterval(WidgetConstants.pollTimeout)
        let initialStatus = WidgetVPNStatus(neStatus: manager.connection.status)
        var seenTransition = false

        while Date() < deadline {
            try? await Task.sleep(nanoseconds: UInt64(WidgetConstants.pollInterval * 1_000_000_000))

            if isLoginRequired {
                let current = WidgetVPNStatus(neStatus: manager.connection.status)
                defaults?.set(current.rawValue, forKey: WidgetConstants.keyVPNStatus)
                WidgetCenter.shared.reloadAllTimelines()
                return current
            }

            let current = WidgetVPNStatus(neStatus: manager.connection.status)
            if current != initialStatus { seenTransition = true }
            if seenTransition && current.isStable { break }
        }

        let final = WidgetVPNStatus(neStatus: manager.connection.status)
        defaults?.set(final.rawValue, forKey: WidgetConstants.keyVPNStatus)
        WidgetCenter.shared.reloadAllTimelines()
        return final
    }
}

@available(iOS 16.0, *)
extension WidgetVPNStatus {

    func statusDialog(ip: String) -> IntentDialog {
        switch self {
        case .connected where !ip.isEmpty: return "NetBird VPN is connected. Your IP is \(ip)."
        case .connected: return "NetBird VPN is connected."
        case .connecting: return "NetBird VPN is connecting."
        case .disconnecting: return "NetBird VPN is disconnecting."
        case .disconnected: return "NetBird VPN is disconnected."
        }
    }

    var alreadyDialog: IntentDialog {
        switch self {
        case .connected: return "NetBird VPN is already connected."
        case .connecting: return "NetBird VPN is already connecting."
        case .disconnecting: return "NetBird VPN is already disconnecting."
        case .disconnected: return "NetBird VPN is already disconnected."
        }
    }
}
