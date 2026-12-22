//
//  NetBirdApp.swift
//  NetBird
//
//  Created by Pascal Fischer on 01.08.23.
//
//  Main entry point for the NetBird app.
//  Supports both iOS and tvOS platforms.
//

import SwiftUI
import FirebaseCore
import FirebaseCrashlytics
import Combine
import UserNotifications
import NetBirdSDK

#if os(iOS)
import FirebasePerformance
import WidgetKit
#endif

/// True when the app was launched solely to host unit tests. XCTest sets this
/// environment variable on the test host process.
private var isRunningUnitTests: Bool {
    ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
}

/// Configures Firebase from the bundled GoogleService-Info.plist.
///
/// Skipped under unit tests: the CI test plist is a dummy and
/// FirebaseApp.configure() raises an uncaught Objective-C exception on an
/// invalid app ID, aborting the test host before the runner can connect.
private func configureFirebaseIfNeeded() {
    guard !isRunningUnitTests else { return }
    guard let path = Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist"),
          let configuration = NSDictionary(contentsOfFile: path) as? [String: Any],
          let apiKey = configuration["API_KEY"] as? String,
          apiKey.hasPrefix("AIza"),
          let appID = configuration["GOOGLE_APP_ID"] as? String,
          appID.range(
              of: #"^1:[0-9]+:ios:[0-9a-fA-F]+$"#,
              options: .regularExpression
          ) != nil,
          let options = FirebaseOptions(contentsOfFile: path) else {
        // Firebase throws an Objective-C exception (which Swift cannot catch)
        // for placeholder or malformed values. Firebase is optional, so local
        // and CI builds should continue without analytics instead of aborting.
        NSLog("NetBird: Firebase configuration is absent or invalid; skipping Firebase startup")
        return
    }

    FirebaseApp.configure(options: options)
}

/// Forwards Go crash output left behind by a previous run to Crashlytics.
///
/// A Go panic aborts the process, and the crash Crashlytics records for it ends
/// at the Go stack switch with no panicking frames. The panic text and goroutine
/// dump only exist in netbird.err (see GoCrashCapture), so on the next launch
/// they are attached to a non-fatal whose headline is the panic line itself.
private func reportPreviousGoCrashIfNeeded() {
    guard FirebaseApp.app() != nil,
          let output = GoCrashCapture.takeUnreportedCrashOutput() else { return }

    let headline = output
        .split(whereSeparator: \.isNewline)
        .first { $0.hasPrefix("panic:") || $0.hasPrefix("fatal error:") }
        .map(String.init) ?? "Go runtime crash"

    let crashlytics = Crashlytics.crashlytics()
    crashlytics.log(output)
    crashlytics.record(error: NSError(
        domain: "io.netbird.GoCrash",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: headline]
    ))
    AppLogger.shared.log("Reported Go crash output from a previous session to Crashlytics: \(headline)")
}

#if os(iOS)
extension Notification.Name {
    static let netbirdLoginNotificationTapped = Notification.Name("io.netbird.loginNotificationTapped")
}

class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        configureFirebaseIfNeeded()
        reportPreviousGoCrashIfNeeded()

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error = error {
                AppLogger.shared.log("Notification authorization error: \(error.localizedDescription)")
            } else {
                AppLogger.shared.log("Notification authorization granted: \(granted)")
            }
        }

        return true
    }

    /// Hands a quick action that launched the app to the activation path, and
    /// installs the scene delegate that receives the ones tapped later.
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let item = options.shortcutItem {
            QuickActionRouter.receive(item)
        }
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = QuickActionSceneDelegate.self
        return configuration
    }

    // Show notification banner even when app is in foreground
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    // Handle tap on notification — post event so the app navigates to auth flow
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.notification.request.identifier == GlobalConstants.notificationLoginRequired {
            NotificationCenter.default.post(name: .netbirdLoginNotificationTapped, object: nil)
        }
        completionHandler()
    }
}
#endif

#if os(tvOS)
/// Live mirror of the tvOS scene phase.
///
/// `scenePhase` is an `@Environment` value on the App *struct*, so the activation task
/// captures a copy of the struct and keeps reading the phase as it was when the closure
/// was created — the guards after each `await` would re-check a snapshot, not the app.
/// A reference type is read through, so those guards see the phase the app is actually in.
/// iOS reads `UIApplication.shared.applicationState` live and needs none of this; tvOS has
/// no equivalent. Written and read on the main thread only, from the scene callbacks and
/// the `@MainActor` activation task.
private final class ScenePhaseMirror {
    var isActive = false
}
#endif

@main
struct NetBirdApp: App {
    @StateObject private var viewModelLoader = ViewModelLoader()
    @Environment(\.scenePhase) var scenePhase
    @State private var activationTask: Task<Void, Never>?
    @State private var pendingURL: URL?

    #if os(tvOS)
    @State private var scenePhaseMirror = ScenePhaseMirror()
    #endif

    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    #endif

    init() {
        // Must run before any Go SDK call so a Go panic during startup is captured too.
        GoCrashCapture.redirect()
        _ = AppLanguageStore.shared
        // Configure Firebase on main thread as required by Firebase
        #if os(tvOS)
        configureFirebaseIfNeeded()
        reportPreviousGoCrashIfNeeded()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            if let viewModel = viewModelLoader.viewModel {
                MainView()
                    .environmentObject(viewModel)
                    #if os(iOS)
                    .onOpenURL { url in
                        // Handled by the activation, once the real tunnel state is loaded.
                        // An app coming from the background still shows the state it had
                        // when it was suspended.
                        pendingURL = url
                        if UIApplication.shared.applicationState == .active {
                            startActivation(viewModel: viewModel)
                        }
                    }
                    .onAppear {
                        if UIApplication.shared.applicationState == .active {
                            startActivation(viewModel: viewModel)
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                        startActivation(viewModel: viewModel)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                        stopActivation(viewModel: viewModel)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                        // A link not acted on yet belongs to the visit that is ending: acted
                        // on at the next one, it would connect or disconnect long after the tap.
                        pendingURL = nil
                    }
                    .onReceive(NotificationCenter.default.publisher(for: AppActionInbox.didSubmit)) { _ in
                        if UIApplication.shared.applicationState == .active {
                            startActivation(viewModel: viewModel)
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .netbirdLoginNotificationTapped)) { _ in
                        viewModel.showAuthenticationRequired = true
                    }
                    #endif
                    #if os(tvOS)
                    .onAppear {
                        // Seed the mirror before anything can read it: the activation task
                        // below bails out immediately if it still says inactive.
                        scenePhaseMirror.isActive = scenePhase == .active
                        if scenePhase == .active {
                            startActivation(viewModel: viewModel)
                        }
                    }
                    .onChange(of: scenePhase) { _, newPhase in
                        // Update the mirror first — it is what the in-flight activation
                        // task re-checks after each await to notice it has been superseded.
                        scenePhaseMirror.isActive = newPhase == .active
                        if newPhase == .active {
                            startActivation(viewModel: viewModel)
                        } else {
                            stopActivation(viewModel: viewModel)
                        }
                    }
                    #endif
            } else {
                loadingView
                    #if os(iOS)
                    .onOpenURL { url in
                        pendingURL = url
                    }
                    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                        // Left during the cold start: dropped as in the main view.
                        pendingURL = nil
                    }
                    #endif
            }
        }
    }

    // MARK: - Activation

    private func startActivation(viewModel: ViewModel) {
        activationTask?.cancel()
        activationTask = Task { @MainActor in
            guard isAppActive, !Task.isCancelled else { return }

            if let initialStatus = await viewModel.networkExtensionAdapter.loadCurrentConnectionState() {
                // Clear stale button-press flags before applying the fresh NE state.
                // These flags are only valid for the brief gap between a button tap and
                // the corresponding NE state change; any external change (widget action,
                // On Demand trigger) makes them stale when returning to the foreground.
                viewModel.connectPressed = false
                viewModel.disconnectPressed = false
                viewModel.extensionState = initialStatus
                viewModel.updateVPNDisplayState()

                // Assigning extensionState directly means the checkExtensionState() below
                // hits applyExtensionStatus' `extensionState != status` guard and returns
                // early — taking every side effect of the state with it. Apply them here
                // instead.
                //
                // Launching (or foregrounding) onto an already-connected tunnel would
                // otherwise leave the exit node selector stuck on "No exit nodes
                // available" until the user visits the Resources tab, whose own onAppear
                // does the fetch. Foregrounding onto a tunnel that dropped while the app
                // was away is the mirror case: the routes are never cleared, so the
                // selector stays enabled over nodes the core can no longer apply. And a
                // tunnel that connected while the app was away — the usual end of a
                // login-required cycle, which disarms On Demand at the manager — needs its
                // On Demand rules put back, which is the other half of this call.
                //
                // loadCurrentConnectionState can await past this activation's lifetime:
                // its 200 ms retry sleep uses `try?`, which swallows cancellation. The
                // assignment above is a cheap local update, but the work below is IPC —
                // don't do it for an activation already superseded.
                guard isAppActive, !Task.isCancelled else { return }
                viewModel.applyStatusSideEffects(for: initialStatus)
            } else {
                // No matching VPN profile found — still force a widget timeline refresh so
                // the widget doesn't stay stuck on a transitioning state from a prior
                // widget-initiated disconnect/connect while the app was closed.
                #if os(iOS)
                WidgetCenter.shared.reloadAllTimelines()
                #endif
            }

            guard isAppActive, !Task.isCancelled else { return }
            #if os(iOS)
            // After the state load: on a cold launch the view model still holds its
            // default state, and a link acted on it can connect a running tunnel.
            // Before checkLoginRequiredFlag: a login link starts the login itself.
            if let url = QuickActionRouter.takePendingURL() {
                pendingURL = url
            }
            if let url = pendingURL {
                pendingURL = nil
                handleWidgetURL(url, viewModel: viewModel)
            }
            if AppActionInbox.shared.next?.needsRoutes == false {
                runPendingAppAction(viewModel: viewModel)
            }
            #endif
            viewModel.checkExtensionState()
            #if os(iOS)
            viewModel.checkLoginRequiredFlag()
            viewModel.checkMDMPolicyAppliedFlag()
            // The OS writes managed configuration from another process, and
            // UserDefaults.didChangeNotification does not cross that boundary,
            // so the in-process observer never fires for it. Re-read on every
            // activation, which is when a policy pushed while the app was away
            // has to take effect - not least so disableAutoConnect disarms the
            // On Demand rules.
            viewModel.refreshMDMRestrictions()
            #endif
            viewModel.startPollingDetails()
            #if os(iOS)
            // Last, since it can wait for the tunnel. The action stays in the inbox until
            // then: an activation that ends here leaves it to the next one.
            if AppActionInbox.shared.next?.needsRoutes == true {
                var routesRead = true
                if viewModel.vpnDisplayState == .connected {
                    routesRead = await viewModel.routeViewModel.refreshRoutes()
                }
                guard isAppActive, !Task.isCancelled else { return }
                runPendingAppAction(viewModel: viewModel, routesRead: routesRead)
            }
            #endif
        }
    }

    private func stopActivation(viewModel: ViewModel) {
        activationTask?.cancel()
        activationTask = nil
        viewModel.stopPollingDetails()
    }

    /// The app's *current* foreground state, safe to re-check after an `await`.
    private var isAppActive: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        // Not `scenePhase`: see ScenePhaseMirror.
        scenePhaseMirror.isActive
        #endif
    }

    private var loadingView: some View {
        ZStack {
            Color("BgPrimary")
                .ignoresSafeArea()
            Image("netbird-logo-menu")
                .resizable()
                .scaledToFit()
                .frame(width: 200)
        }
    }

    #if os(iOS)
    /// Handles deep link URLs from the Home Screen widget.
    private func handleWidgetURL(_ url: URL, viewModel: ViewModel) {
        switch WidgetURLAction.resolve(
            url,
            state: viewModel.vpnDisplayState,
            loginInProgress: viewModel.networkExtensionAdapter.showBrowser
        ) {
        case .connect:
            viewModel.connect()
        case .disconnect:
            viewModel.close()
        case .none:
            break
        }
    }

    /// - Parameter routesRead: false when the tunnel did not answer the route read, so
    ///   the cached routes say nothing about an action that needs them.
    private func runPendingAppAction(viewModel: ViewModel, routesRead: Bool = true) {
        guard let pending = AppActionInbox.shared.take() else { return }
        if pending.action.needsRoutes && !routesRead {
            pending.completion(.failure(AppActionError(String(localized: "NetBird VPN did not answer."))))
        } else {
            pending.completion(handleAppAction(pending.action, viewModel: viewModel))
        }
    }

    private func handleAppAction(_ action: AppAction, viewModel: ViewModel) -> Result<String, AppActionError> {
        viewModel.refreshMDMRestrictions()
        let context = AppActionContext(
            profiles: ProfileManager.shared.listProfiles(),
            profilesManaged: viewModel.mdmRestrictions.features.disableProfiles,
            loginInProgress: viewModel.networkExtensionAdapter.loginInProgress,
            isConnected: viewModel.vpnDisplayState == .connected,
            routes: viewModel.routeViewModel.routeInfo,
            networksManaged: viewModel.mdmRestrictions.features.disableNetworks
        )
        switch AppActionResolution.resolve(action, in: context) {
        case .switchProfile(let id):
            do {
                try viewModel.switchProfile(toID: id)
                return .success(String(localized: "Switched to \(viewModel.activeProfileName). Connect NetBird VPN to use it."))
            } catch {
                return .failure(AppActionError(error.localizedDescription))
            }
        case .setExitNode(let name):
            let routes = viewModel.routeViewModel
            routes.setExitNode(name.flatMap { name in routes.exitNodes.first { $0.name == name } })
            return .success(name.map { String(localized: "Using \($0) as exit node.") } ?? String(localized: "Stopped using an exit node."))
        case .showPeers:
            viewModel.showPeersRequested = true
            return .success("")
        case .refused(let reason):
            return .failure(AppActionError(reason))
        }
    }
    #endif
}

#if os(iOS)
/// What a `netbird://` link from the Home Screen widget asks the app to do.
enum WidgetURLAction: Equatable {
    case connect
    case disconnect
    case none

    /// - Parameter loginInProgress: the sign-in browser is open
    ///   (`NetworkExtensionAdapter.showBrowser`).
    static func resolve(_ url: URL, state: VPNDisplayState, loginInProgress: Bool = false) -> WidgetURLAction {
        guard url.scheme == "netbird" else { return .none }
        switch url.host {
        case "login", "connect":
            // The widget can still draw a login link after the tunnel is up again:
            // iOS delays widget reloads asked for by the tunnel extension. Connecting
            // a running tunnel restarts it, so only a stopped tunnel connects.
            // An open sign-in is left alone: a connect would start a new login and
            // drop it, while its browser stays on the old one.
            return state == .disconnected && !loginInProgress ? .connect : .none
        case "disconnect":
            return state == .connected ? .disconnect : .none
        default:
            return .none
        }
    }
}
#endif

/// Loads ViewModel asynchronously to avoid blocking app launch.
/// The Go runtime initialization (from NetBirdSDK) can take several seconds on cold start.
/// By creating the ViewModel in an async Task, the loading screen appears immediately
/// instead of showing a black screen.
@MainActor
class ViewModelLoader: ObservableObject {
    @Published var viewModel: ViewModel?

    init() {
        Task { @MainActor in
            self.viewModel = ViewModel()
        }
    }
}
