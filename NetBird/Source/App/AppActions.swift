//
//  AppActions.swift
//  NetBird
//
//  Actions that reach the app from outside its UI (Shortcuts, and Home
//  Screen quick actions, see QuickActions.swift) without a URL. They are not deep links on purpose:
//  any app or web page can open a netbird:// URL, and switching the profile
//  disconnects the VPN. They take the same activation path as the widget's
//  deep links, so they run once the app is active and its state is loaded.
//

import Foundation

enum AppAction: Equatable {
    case switchProfile(id: String)
    /// A route name, or nil to stop using an exit node.
    case setExitNode(name: String?)
    case showPeers

    /// Whether the action is checked against the network map, which is empty
    /// after a cold launch until the tunnel has answered.
    var needsRoutes: Bool {
        if case .setExitNode = self { return true }
        return false
    }
}

/// The app state an `AppAction` is resolved against.
struct AppActionContext {
    var profiles: [Profile] = []
    var profilesManaged = false
    var loginInProgress = false
    var isConnected = false
    var routes: [RoutesSelectionInfo] = []
    var networksManaged = false
}

/// What an `AppAction` comes to in the current state. Kept apart from the
/// view model so the order of the checks can be unit tested.
enum AppActionResolution: Equatable {
    case switchProfile(id: String)
    case setExitNode(name: String?)
    case showPeers
    /// Nothing to do, with the reason for the caller to show.
    case refused(String)

    static func resolve(_ action: AppAction, in context: AppActionContext) -> AppActionResolution {
        switch action {
        case .switchProfile(let id):
            if context.profilesManaged {
                return .refused(String(localized: "Profile management is disabled by your organization."))
            }
            guard let profile = context.profiles.first(where: { $0.id == id }) else {
                return .refused(String(localized: "The profile no longer exists."))
            }
            if profile.isActive {
                return .refused(String(localized: "\(profile.name) is already the active profile."))
            }
            if context.loginInProgress {
                // Switching now would pull the profile out from under the
                // sign-in the user is in the middle of.
                return .refused(String(localized: "Finish signing in first."))
            }
            return .switchProfile(id: id)

        case .setExitNode(let name):
            if context.networksManaged {
                return .refused(String(localized: "Exit nodes are managed by your organization."))
            }
            guard context.isConnected else {
                return .refused(String(localized: "Connect NetBird VPN to change the exit node."))
            }
            do {
                if try ExitNodeSelection.plan(routes: context.routes, target: name).isEmpty {
                    return .refused(name.map { "\($0) is already the exit node." } ?? "No exit node is in use.")
                }
            } catch {
                return .refused(String(localized: "Exit node \(name ?? "") is not available."))
            }
            return .setExitNode(name: name)

        case .showPeers:
            return .showPeers
        }
    }
}

#if os(iOS)
import AppIntents

/// Holds an action until the app is active and handles it. One at a time:
/// a newer action replaces one still waiting, whose caller is told it was
/// not handled.
@MainActor
final class AppActionInbox {
    static let shared = AppActionInbox()
    static let didSubmit = Notification.Name("io.netbird.appActionSubmitted")

    typealias Completion = (Result<String, AppActionError>) -> Void

    private var pending: (token: UUID, action: AppAction, completion: Completion)?

    /// Queues `action` and waits until the app handled it, or gave up.
    func submit(_ action: AppAction, timeout: TimeInterval = 15) async -> Result<String, AppActionError> {
        await withCheckedContinuation { continuation in
            var resumed = false
            let finish: Completion = { result in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: result)
            }
            pending?.completion(.failure(AppActionError(String(localized: "Replaced by a newer action."))))
            let token = UUID()
            pending = (token, action, finish)
            NotificationCenter.default.post(name: Self.didSubmit, object: nil)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if self.pending?.token == token { self.pending = nil }
                finish(.failure(AppActionError(String(localized: "NetBird did not handle the action in time."))))
            }
        }
    }

    /// The waiting action, left in place.
    var next: AppAction? { pending?.action }

    /// Hands the waiting action, if any, to the activation path.
    func take() -> (action: AppAction, completion: Completion)? {
        defer { pending = nil }
        return pending.map { ($0.action, $0.completion) }
    }
}

/// Shown as is by the profile list, and by Shortcuts when an intent throws it.
struct AppActionError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Shortcuts

/// A profile as the Shortcuts app shows it. Profile switching runs through the
/// Go profile manager, which only the app links, so this intent lives in the
/// app and not with the VPN intents in the widget extension.
@available(iOS 16.0, *)
struct ProfileEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Profile"
    static var defaultQuery = ProfileQuery()

    var id: String
    var name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

@available(iOS 16.0, *)
struct ProfileQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ProfileEntity] {
        let profiles = ProfileManager.shared.listProfiles()
        return identifiers.compactMap { id in
            profiles.first { $0.id == id }.map { ProfileEntity(id: $0.id, name: $0.name) }
        }
    }

    func suggestedEntities() async throws -> [ProfileEntity] {
        ProfileManager.shared.listProfiles().map { ProfileEntity(id: $0.id, name: $0.name) }
    }
}

@available(iOS 16.0, *)
struct SwitchProfileIntent: AppIntent {
    static var title: LocalizedStringResource = "Switch NetBird Profile"
    static var description: IntentDescription =
        "Make another profile active. NetBird VPN disconnects; connect again to use the new profile."
    // The switch goes through the app's view model, as in the profile list.
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Profile")
    var profile: ProfileEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Switch NetBird to \(\.$profile)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        switch await AppActionInbox.shared.submit(.switchProfile(id: profile.id)) {
        case .success(let message):
            return .result(dialog: "\(message)")
        case .failure(let error):
            throw error
        }
    }
}
#endif
