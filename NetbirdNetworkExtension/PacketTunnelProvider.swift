//
//  PacketTunnelProvider.swift
//  NetbirdNetworkExtension
//
//  Created by Pascal Fischer on 06.08.23.
//

import NetworkExtension
import Network
import NetBirdSDK
import os
import UserNotifications
import WidgetKit
import CoreTelephony

class PacketTunnelProvider: NEPacketTunnelProvider {

    override init() {
        // Must run before any Go SDK call so a Go panic during startup is captured too.
        GoCrashCapture.redirect()
        super.init()
    }

    private lazy var tunnelManager: PacketTunnelProviderSettingsManager = {
        let manager = PacketTunnelProviderSettingsManager(with: self)
        manager.onSettingsApplied = { [weak self] settings in
            self?.tunnelSettingsApplied(settings)
        }
        return manager
    }()

    private var adapter: NetBirdAdapter?

    var pathMonitor: NWPathMonitor?
    let monitorQueue = DispatchQueue(label: "NetworkMonitor")

    /// Network state variables - accessed only on monitorQueue for thread safety
    private var reconnection = NetworkReconnectionState()
    private var telephonyInfo: CTTelephonyNetworkInfo?
    private var isRestartInProgress = false
    /// A policy restart deferred by an outage or another stop/start transaction.
    private var restartPending = false
    // Retain policy acknowledgement through offline waits and start retries.
    private var restartCompletion: (() -> Void)?
    private var latestPathIsSatisfied = false
    /// Identifies the only restart transaction whose asynchronous callbacks may
    /// mutate state. Incrementing this invalidates callbacks from a timed-out or
    /// stopped transaction so they cannot overlap a newer engine instance.
    private var restartGeneration: UInt64 = 0
    private var activeRestartGeneration: UInt64?
    private var isTunnelStopping = false
    private var restartRetryCount = 0
    private static let restartMaxRetries = 4
    private static let restartRetryBaseDelay: TimeInterval = 2.0
    /// Set from the moment startTunnel arms the connection until the adapter reports its
    /// outcome. Policy restarts are held off while it is set, so a connection that
    /// is still being established is never torn down mid-flight.
    private var isInitialStartInFlight = false

    /// Serial queue for file drop provider messages, keeping their blocking Go
    /// calls off the message-handling thread.
    private let fileDropQueue = DispatchQueue(label: "io.netbird.filedrop")

    /// Posts local notifications for incoming transfers. Held strongly: the Go
    /// side only keeps a weak-equivalent handle on the listener.
    private let fileDropNotifier = FileDropNotifier()

    private var networkChangeWorkItem: DispatchWorkItem?
    /// Re-reads the interfaces while the core is paused on a path monitor not yet trusted.
    private lazy var interfaceRecheck = InterfaceRecheckTimer { [monitorQueue] delay, work in
        monitorQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private var initialStartTimeoutWorkItem: DispatchWorkItem?
    private var statusLogWorkItem: DispatchWorkItem?
    private var settingsLogWorkItem: DispatchWorkItem?
    /// Routes in the last `Network settings applied` line. Read and written on `monitorQueue`.
    private var loggedRoutes: [String] = []
    private var exitPeerStatsWorkItem: DispatchWorkItem?
    private var exitPeerStatsSamplesLeft = 0
    /// Whether this engine runs at trace level. Read and written on `monitorQueue`.
    private var traceLogsActive = false

    /// Upper bound on the initial-start guard. A start that never reports its outcome must not
    /// block policy restarts for the rest of the tunnel's life.
    private static let initialStartGuardTimeout: TimeInterval = 30.0
    /// Quiet time after the last network event before the status line is logged.
    private static let statusLogDelay: TimeInterval = 10.0
    /// Quiet time after the last applied settings before the settings line is logged.
    private static let settingsLogDelay: TimeInterval = 2.0
    /// Exit peer stats run for two minutes after the last network event, trace logs only.
    private static let exitPeerStatsInterval: TimeInterval = 10.0
    private static let exitPeerStatsSamples = 12

    private enum StartReport {
        case delivered
        case alreadyReported
        case previousTunnel
    }

    /// NE requires the startTunnel completion handler to be called exactly once. The Go
    /// engine's connection listener reports every management/signal reconnect as a fresh
    /// onConnected, so the adapter's start callback fires repeatedly over one tunnel's life;
    /// this latch keeps the first outcome and drops the rest. Locked because the outcome can
    /// arrive on the main queue (connection listener) or a global queue (adapter start
    /// errors). The handler is stored together with the settings manager session of the
    /// startTunnel that armed it, and a report is matched against that session under the
    /// same lock: a stop does not wait for the engine to exit, so the previous tunnel's
    /// engine can report its failure after the next tunnel has armed its handler, and must
    /// not deliver that failure as the next tunnel's outcome.
    private let startCompletionLock = NSLock()
    private var startCompletionHandler: ((Error?) -> Void)?
    private var startSession = 0

    /// Observer token for UserDefaults.didChangeNotification — used to
    /// catch MDM managed-configuration pushes
    /// (UserDefaults["com.apple.configuration.managed"]) and trigger an
    /// engine restart so the new policy values flow through
    /// Config.apply → applyMDMPolicy on the next Run.
    private var mdmConfigObserver: NSObjectProtocol?

    /// Whether the Darwin observer for the app's mirror is registered.
    private var isObservingMDMMirror = false

    /// Set when a policy change arrived while a restart was already in
    /// flight. Go's detector records the newer policy the moment it is
    /// observed, so it will not report the change again - if this restart
    /// were simply dropped, that policy would never be applied. The flag
    /// makes the handler come back for it.
    private var _pendingMDMRestart = false
    private var pendingMDMRestart: Bool {
        get {
            tearDownLock.lock()
            defer { tearDownLock.unlock() }
            return _pendingMDMRestart
        }
        set {
            tearDownLock.lock()
            _pendingMDMRestart = newValue
            tearDownLock.unlock()
        }
    }

    /// Attempts the deferred retry has already made. Bounded so a restart
    /// pipeline that never clears its guard cannot leave a timer rescheduling
    /// itself for the life of the tunnel.
    private var mdmRetryAttempts = 0
    private static let mdmRetryInterval: TimeInterval = 2.0

    /// How long the restart pipeline waits before releasing its own guard.
    private static let restartWatchdogTimeout: TimeInterval = 30.0

    /// Derived from the watchdogs rather than fixed, so the budget cannot drift
    /// apart from them again.
    ///
    /// The guards are released by watchdogs of their own, timed from when they
    /// armed - which can be later than the first deferral, since a restart may
    /// begin while we are already waiting. A budget merely equal to a watchdog
    /// therefore expires while the guard is still legitimately held, and the
    /// policy is dropped: hasMDMPolicyChanged() has already recorded it as
    /// handled, so nothing asks again until the next change or tunnel start.
    /// One full watchdog of headroom guarantees at least one attempt after the
    /// guard can have released.
    private static let maxMDMRetryAttempts = Int(
        (max(initialStartGuardTimeout, restartWatchdogTimeout) * 2) / mdmRetryInterval
    )

    /// The deferred retry that waits out an in-flight restart. Tracked so
    /// teardown can cancel it: otherwise it fires afterwards, passes a guard
    /// that stopTunnel has just reset, and calls adapter.start() on a tunnel
    /// that is going away.
    private var mdmRetryWorkItem: DispatchWorkItem?

    /// Set once stopTunnel begins, so anything still in flight can tell that
    /// starting the client is no longer wanted.
    ///
    /// Lock-guarded rather than confined to monitorQueue: the restart
    /// pipeline's stop completions arrive on the adapter's stop queue and its
    /// start completions on a global queue, so both the write and the reads
    /// happen off monitorQueue. Queueing the write would let a reader see the
    /// stale value and start the engine into a teardown.
    private let tearDownLock = NSLock()
    private var _isTearingDown = false
    private var isTearingDown: Bool {
        get {
            tearDownLock.lock()
            defer { tearDownLock.unlock() }
            return _isTearingDown
        }
        set {
            tearDownLock.lock()
            _isTearingDown = newValue
            tearDownLock.unlock()
        }
    }

    /// Bumped by every startTunnel, so work begun for one tunnel lifecycle can
    /// tell that it is finishing into another.
    ///
    /// The teardown latch alone is not enough: adapter.stop() cannot cancel a
    /// stop callback that is already executing, and a following startTunnel
    /// clears the latch — so a callback from the previous lifecycle would pass
    /// the check and start the engine, or report a policy applied, for the new
    /// one. The generation makes that callback identifiable as stale.
    private var _tunnelGeneration = 0

    /// Opens a new lifecycle: clears the latch and invalidates every callback
    /// still in flight from the previous one.
    private func beginTunnelGeneration() -> Int {
        tearDownLock.lock()
        defer { tearDownLock.unlock() }
        _isTearingDown = false
        _tunnelGeneration += 1
        return _tunnelGeneration
    }

    private var tunnelGeneration: Int {
        tearDownLock.lock()
        defer { tearDownLock.unlock() }
        return _tunnelGeneration
    }

    /// True only while `generation` is still the live lifecycle and no
    /// teardown has begun.
    private func isCurrentGeneration(_ generation: Int) -> Bool {
        tearDownLock.lock()
        defer { tearDownLock.unlock() }
        return !_isTearingDown && _tunnelGeneration == generation
    }

    /// Starts the selected profile's NetBird engine and completes Network Extension startup.
    override func startTunnel(options: [String : NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        // Before anything else: open the settings manager's lifecycle. The OS dropped the
        // previous tunnel's settings with its utun, so what the engine pushes now must not
        // be skipped as a repeat of them, and nothing left over from the previous tunnel
        // may act on this one. The session identifies this tunnel's start reports.
        let settingsSession = tunnelManager.reset()
        armTunnelStartCompletion(completionHandler, settingsSession: settingsSession)

        if let options = options, let logLevel = options["logLevel"] as? String {
            initializeLogging(loglevel: logLevel)
            monitorQueue.async { [weak self] in
                self?.traceLogsActive = logLevel == "TRACE"
            }
        }

        // Extract profile paths passed from the main app via startVPNTunnel(options:).
        // If paths differ from what the current adapter was initialized with, recreate
        // the adapter so it uses the correct profile's config and state files.
        #if os(iOS)
        let configPath = (options?["configPath"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let statePath  = (options?["statePath"]  as? String).flatMap { $0.isEmpty ? nil : $0 }
        if adapter == nil || (configPath != nil && configPath != adapter?.initializedConfigPath) {
            AppLogger.shared.log("PacketTunnelProvider: (re)creating adapter for configPath=\(configPath ?? "default")")
            // Detach the outgoing adapter's Go callbacks before discarding it so a late
            // callback from the old client can't reach into the tunnel manager once the
            // new adapter has replaced it (EXC_BAD_ACCESS / 0x28 during profile switch).
            adapter?.invalidateListeners()
            adapter = NetBirdAdapter(with: tunnelManager, configPath: configPath, statePath: statePath)
        }
        #else
        if adapter == nil {
            adapter = NetBirdAdapter(with: tunnelManager)
        }
        #endif

        _ = beginTunnelGeneration()
        startObservingMDMConfigChanges()

        guard let adapter = adapter else {
            let error = NSError(
                domain: "io.netbird.NetbirdNetworkExtension",
                code: 1003,
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize NetBird adapter."]
            )
            completeTunnelStart(with: error, settingsSession: settingsSession)
            return
        }

        // Register for transfer events off the message path: opening the handle
        // can block on disk, and the events must flow with no app attached.
        fileDropQueue.async { [weak self] in
            guard let self = self, let fileDrop = self.adapter?.fileDrop() else { return }
            fileDrop.setListener(self.fileDropNotifier)
        }

        // Skip this check when the main app has already established the login state (its own
        // isLoginRequired() call, or a login it just completed) and said so via the start
        // options. needsLogin() is a full Login RPC against the management server, so the
        // unconditional check duplicated one the other process had just made. Starts the main
        // app did not initiate (On Demand, widget intent) carry no flag and still verify here.
        // Either way an expired session is caught by the engine: its own login fails with
        // PermissionDenied, which drives onLoginRequired and tears the tunnel down.
        #if os(iOS)
        let loginVerifiedByApp = (options?[GlobalConstants.optionLoginVerified] as? NSNumber)?.boolValue ?? false
        #else
        let loginVerifiedByApp = false
        #endif
        if loginVerifiedByApp {
            AppLogger.shared.log("startTunnel: login already verified by the main app, skipping needsLogin check")
        }
        if !loginVerifiedByApp, adapter.needsLogin() {
            signalLoginRequired()
            // Clear any transitioning widget state so the login button appears immediately
            // instead of waiting for the snap-back window to expire.
            updateWidgetStatus("disconnected")
            // Return the error immediately so iOS tears down the tunnel interface at once.
            // A deferred completionHandler keeps the tunnel interface alive (black-hole state)
            // and intercepts all network traffic — including ASWebAuthenticationSession requests
            // to the OAuth server — causing "Page not found" during re-auth with On Demand enabled.
            completeTunnelStart(with: NSError(
                domain: "io.netbird.NetbirdNetworkExtension",
                code: 1001,
                userInfo: [NSLocalizedDescriptionKey: "Login required."]
            ), settingsSession: settingsSession)
            return
        }

        // Wire up the login-required callback so the connection listener can tear the
        // tunnel down if the auth session expires mid-session (token expires while the
        // VPN is running). On Android the kernel removes the VPN routes automatically
        // when the Go engine closes the TUN fd; on iOS the utun interface is owned by
        // the provider and outlives the Go engine, so without an explicit teardown it
        // lingers with the default route and black-holes all traffic until the user
        // opens the app. cancelTunnelWithError restores the default route immediately.
        let (sessionID, engineGeneration) = monitorQueue.sync {
            stopMonitoringNetworkChanges()
            reconnection = NetworkReconnectionState()
            isRestartInProgress = false
            restartPending = false
            restartCompletion = nil
            latestPathIsSatisfied = false
            restartGeneration &+= 1
            activeRestartGeneration = nil
            isTunnelStopping = false
            restartRetryCount = 0
            adapter.isRestarting = false
            networkChangeWorkItem?.cancel()
            networkChangeWorkItem = nil
            statusLogWorkItem?.cancel()
            statusLogWorkItem = nil
            settingsLogWorkItem?.cancel()
            settingsLogWorkItem = nil
            loggedRoutes = []
            exitPeerStatsWorkItem?.cancel()
            exitPeerStatsWorkItem = nil
            beginInitialStart()
            adapter.isNetworkUnavailable = false
            startMonitoringNetworkChanges()
            return (reconnection.sessionID, restartGeneration)
        }
        adapter.onLoginRequired = { [weak self] in
            self?.monitorQueue.async {
                guard let self, self.reconnection.isActive,
                      self.reconnection.sessionID == sessionID else { return }
                AppLogger.shared.log("onLoginRequired: session expired mid-tunnel — tearing down")
                self.stopMonitoringNetworkChanges()
                self.signalLoginRequired()
                self.updateWidgetStatus("disconnected")
                let error = NSError(
                    domain: "io.netbird.NetbirdNetworkExtension",
                    code: 1001,
                    userInfo: [NSLocalizedDescriptionKey: "Login required."]
                )
                switch self.completeTunnelStart(with: error, settingsSession: settingsSession) {
                case .delivered:
                    break
                case .alreadyReported:
                    self.cancelTunnelWithError(error)
                case .previousTunnel:
                    AppLogger.shared.log("onLoginRequired: dropped a report from the previous tunnel's engine")
                }
            }
        }
        adapter.start(onConnectionChanged: { [weak self] state in
            self?.monitorQueue.async {
                guard let self, self.reconnection.acceptsCallback(
                    sessionID: sessionID, engineGeneration: engineGeneration,
                    currentEngineGeneration: self.restartGeneration) else { return }
                self.reconnection.connectionChanged(state)
                self.applyReasserting()
            }
        }) { [weak self] error in
            self?.monitorQueue.async {
                guard let self, self.reconnection.acceptsCallback(
                    sessionID: sessionID, engineGeneration: engineGeneration,
                    currentEngineGeneration: self.restartGeneration) else { return }
                let report = self.completeTunnelStart(with: error, settingsSession: settingsSession)
                if report == .previousTunnel {
                    AppLogger.shared.log("startTunnel: dropped a start report from the previous tunnel's engine")
                    return
                }
                self.endInitialStart()
                if let error {
                    self.stopMonitoringNetworkChanges()
                    self.updateWidgetStatus("disconnected")
                    if report == .alreadyReported { self.cancelTunnelWithError(error) }
                } else {
                    self.updateWidgetStatus("connected")
                }
            }
        }
    }

    /// Records the handler NE is waiting on for this tunnel session, keyed by the settings
    /// manager session its startTunnel opened.
    private func armTunnelStartCompletion(_ handler: @escaping (Error?) -> Void, settingsSession: Int) {
        startCompletionLock.lock()
        let pending = startCompletionHandler != nil
        startCompletionHandler = handler
        startSession = settingsSession
        startCompletionLock.unlock()

        if pending {
            AppLogger.shared.log("armTunnelStartCompletion: replacing a start outcome that was never reported")
        }
    }

    /// The settings manager session of the startTunnel whose handler is armed, or was armed
    /// last. For `stopTunnel`, which ends whatever start is pending.
    private var armedStartSession: Int {
        startCompletionLock.lock()
        defer { startCompletionLock.unlock() }
        return startSession
    }

    /// Reports the tunnel's start outcome to NE, at most once per startTunnel, and only for
    /// the startTunnel that opened `settingsSession`: a report from another session leaves
    /// the armed handler alone. A failure ends the tunnel without a stopTunnel, so the
    /// settings manager's lifecycle is closed here, before NE learns of it, for that session.
    @discardableResult
    private func completeTunnelStart(with error: Error?, settingsSession: Int) -> StartReport {
        startCompletionLock.lock()
        guard settingsSession == startSession else {
            startCompletionLock.unlock()
            return .previousTunnel
        }
        let handler = startCompletionHandler
        startCompletionHandler = nil
        startCompletionLock.unlock()

        guard let handler = handler else { return .alreadyReported }
        if error != nil {
            tunnelManager.suspend(session: settingsSession)
        }
        handler(error)
        return .delivered
    }

    /// Stops monitoring and the NetBird engine before completing tunnel teardown.
    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        // Synchronously, and before adapter.stop(): a restart whose stop
        // completion is still in flight reads this latch off monitorQueue, and
        // a queued write would let it see the old value and restart into the
        // teardown.
        isTearingDown = true
        // Close the settings manager's lifecycle before the OS can start the next tunnel in
        // this process: the apply in flight is retired so its completion or timeout cannot
        // reach that tunnel, and the outgoing engine's last pushes are not applied.
        tunnelManager.suspend()

        // A stop that lands before the engine ever reported connected would otherwise leave
        // NE waiting on the start outcome forever: the outcome is delivered from the
        // connection listener's onConnected, and stopping just makes the engine's run loop
        // return without connecting — nothing calls it. Close it out here, bound to the end
        // of the start attempt rather than to its success. Latched, so a start that already
        // reported is untouched.
        let stoppedBeforeConnect = completeTunnelStart(with: NSError(
            domain: "io.netbird.NetbirdNetworkExtension",
            code: 1005,
            userInfo: [NSLocalizedDescriptionKey: "Tunnel stopped before the connection was established (reason \(reason.rawValue))."]
        ), settingsSession: armedStartSession) == .delivered
        if stoppedBeforeConnect {
            AppLogger.shared.log("stopTunnel: stopped before the connection was established, reported the start failure to NE")
        }

        monitorQueue.async { [weak self] in
            guard let self = self else { return }
            self.networkChangeWorkItem?.cancel()
            self.networkChangeWorkItem = nil
            self.statusLogWorkItem?.cancel()
            self.statusLogWorkItem = nil
            self.settingsLogWorkItem?.cancel()
            self.settingsLogWorkItem = nil
            self.loggedRoutes = []
            self.exitPeerStatsWorkItem?.cancel()
            self.exitPeerStatsWorkItem = nil
            self.mdmRetryWorkItem?.cancel()
            self.mdmRetryWorkItem = nil
            self.pendingMDMRestart = false
            self.endInitialStart()
            self.stopMonitoringNetworkChanges()
            self.isRestartInProgress = false
            self.restartPending = false
            self.restartCompletion = nil
            self.latestPathIsSatisfied = false
            self.restartGeneration &+= 1
            self.activeRestartGeneration = nil
            self.isTunnelStopping = true
            self.restartRetryCount = 0
            self.adapter?.isRestarting = false
        }
        stopObservingMDMConfigChanges()
        // Reset network unavailable flag when tunnel stops
        adapter?.isNetworkUnavailable = false
        setNetworkUnavailableFlag(false)
        adapter?.stop(waitForExit: false)
        updateWidgetStatus("disconnected")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let completionHandler = completionHandler,
              let string = String(data: messageData, encoding: .utf8) else {
            return
        }

        switch string {
        case "Login":
            login(completionHandler: completionHandler)
        case let s where s.hasPrefix("Login:"):
            // Format: "Login:<configPath>|<statePath>[|<managementURL>]"
            let payload = String(s.dropFirst("Login:".count))
            let parts = payload.components(separatedBy: "|")
            if parts.count >= 2 {
                let configPath    = parts[0]
                let statePath     = parts[1]
                let managementURL = parts.count >= 3 ? parts[2] : nil

                // If the config file is missing (e.g. after logout) but we received
                // the profile's management URL, write a minimal config in the Go SDK's
                // url.URL nested-object format so the SDK uses the correct server instead
                // of falling back to the default api.netbird.io.
                var configRestored = false
                if let url = managementURL, !url.isEmpty,
                   !FileManager.default.fileExists(atPath: configPath),
                   let parsedURL = URL(string: url) {
                    let scheme = parsedURL.scheme ?? "https"
                    var goHost = parsedURL.host ?? ""
                    if let port = parsedURL.port { goHost += ":\(port)" }
                    let path = parsedURL.path
                    func jsonEscape(_ s: String) -> String {
                        s.replacingOccurrences(of: "\\", with: "\\\\")
                         .replacingOccurrences(of: "\"", with: "\\\"")
                    }
                    let minimalConfig = "{\"ManagementURL\":{\"Scheme\":\"\(jsonEscape(scheme))\",\"Host\":\"\(jsonEscape(goHost))\",\"Path\":\"\(jsonEscape(path))\"}}"
                    AppLogger.shared.log("handleAppMessage: config missing, writing minimal config for URL \(url)")
                    if (try? minimalConfig.write(toFile: configPath, atomically: true, encoding: .utf8)) != nil {
                        configRestored = true
                    }
                }

                if configPath != adapter?.initializedConfigPath || configRestored {
                    AppLogger.shared.log("handleAppMessage: (re)creating adapter for \(configPath)")
                    // Detach the outgoing adapter's Go callbacks before discarding it (see startTunnel).
                    adapter?.invalidateListeners()
                    adapter = NetBirdAdapter(with: tunnelManager, configPath: configPath, statePath: statePath)
                }
            }
            login(completionHandler: completionHandler)
        case "Status":
            getStatus(completionHandler: completionHandler)
        case "GetRoutes":
            getSelectRoutes(completionHandler: completionHandler)
        case let s where s.hasPrefix("Select-"):
            let id = String(s.dropFirst("Select-".count))
            selectRoute(id: id)
            completionHandler("true".data(using: .utf8))
        case let s where s.hasPrefix("Deselect-"):
            let id = String(s.dropFirst("Deselect-".count))
            deselectRoute(id: id)
            completionHandler("true".data(using: .utf8))
        case let s where s.hasPrefix("DebugBundle:"):
            let anonymize = s.dropFirst("DebugBundle:".count) == "true"
            debugBundle(anonymize: anonymize, completionHandler: completionHandler)
        case let s where s.hasPrefix("FileDrop:"):
            handleFileDropMessage(String(s.dropFirst("FileDrop:".count)), completionHandler: completionHandler)
        case "EnableTraceLogs":
            adapter?.client.setTraceLogLevel()
            monitorQueue.async { [weak self] in
                self?.traceLogsActive = true
            }
            AppLogger.shared.log("Trace logs enabled")
            completionHandler("true".data(using: .utf8))
        default:
            AppLogger.shared.log("Unknown message: \(string)")
            completionHandler(nil)
        }
    }

    /// Starts monitoring the physical network. Must run on `monitorQueue`.
    ///
    /// The provider's own tunnel interface is excluded. An unfiltered path also covers the
    /// utun this provider creates, so every `setTunnelNetworkSettings` call — several per
    /// connect — flapped the monitored path. `handleNetworkChange` read that as an outage
    /// followed by a recovery and answered it with a client restart, which re-applied the
    /// settings and flapped the path again: a loop that kept the tunnel cycling until the
    /// timing happened to miss the detection window.
    func startMonitoringNetworkChanges() {
        #if os(iOS)
        let info = CTTelephonyNetworkInfo()
        info.delegate = self
        telephonyInfo = info
        #endif
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other, .loopback])
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let self, let monitor, self.pathMonitor === monitor else { return }
            self.handleNetworkChange(path: path)
        }
        pathMonitor = monitor
        monitor.start(queue: monitorQueue)
    }

    private func stopMonitoringNetworkChanges() {
        reconnection.stop()
        applyReasserting()
        updateInterfaceRecheck()
        pathMonitor?.cancel()
        pathMonitor = nil
        #if os(iOS)
        telephonyInfo?.delegate = nil
        telephonyInfo = nil
        #endif
    }

    /// Arms the guard that keeps a policy restart from tearing down a connection that
    /// is still coming up. Must run on `monitorQueue`.
    private func beginInitialStart() {
        initialStartTimeoutWorkItem?.cancel()
        isInitialStartInFlight = true

        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.isInitialStartInFlight else { return }
            AppLogger.shared.log("beginInitialStart: timeout - releasing the initial start guard")
            self.isInitialStartInFlight = false
            self.initialStartTimeoutWorkItem = nil
        }
        initialStartTimeoutWorkItem = timeout
        monitorQueue.asyncAfter(deadline: .now() + Self.initialStartGuardTimeout, execute: timeout)
    }

    /// Releases the initial-start guard. Must run on `monitorQueue`.
    private func endInitialStart() {
        initialStartTimeoutWorkItem?.cancel()
        initialStartTimeoutWorkItem = nil
        isInitialStartInFlight = false
    }

    enum NetworkChangeSource: String {
        case path, dataSIM, wake, recheck
    }

    /// Publishes physical network changes without restarting the engine. Runs on monitorQueue.
    func handleNetworkChange(path: Network.NWPath, source: NetworkChangeSource = .path) {
        guard reconnection.isActive else { return }
        // A re-check that finds nothing new is not a network event.
        let isRecheck = source == .recheck
        // A wake or path event can come just before Wi-Fi gets its address, so a real
        // event starts the re-check over at its short delay.
        defer { updateInterfaceRecheck(restartBackoff: !isRecheck) }
        if !isRecheck {
            // Scheduled before the unchanged check below, so a wake on the same network is covered.
            noteNetworkEvent()
        }
        #if os(iOS)
        let service = telephonyInfo?.dataServiceIdentifier
        #else
        let service: String? = nil
        #endif
        let pathAllows = NetworkReconnectionState.allowsConnectionAttempts(path.status)
        let network = reconnection.resolveNetwork(
            status: path.status,
            fromPath: { UnderlyingNetwork(path: path, dataServiceIdentifier: service) },
            fromInterfaces: { UnderlyingNetwork.fromInterfaceAddresses(dataServiceIdentifier: service) })
        let available = network != nil
        latestPathIsSatisfied = available
        guard let change = reconnection.update(network) else {
            if !isRecheck {
                AppLogger.shared.log("Network event: source=\(source.rawValue), available=\(available), pathAvailable=\(pathAllows), unchanged; preserving connections")
            }
            return
        }
        if isRecheck {
            noteNetworkEvent()
        }
        AppLogger.shared.log("Network event: source=\(source.rawValue), reason=\(change.reason.rawValue), available=\(available), pathAvailable=\(pathAllows), interfaces=\(network?.interfaces ?? []), refresh=\(change.networkChanged)")
        adapter?.isNetworkUnavailable = !available
        applyReasserting()
        setNetworkUnavailableFlag(!available)
        // The core parks retries while offline and wakes them with fresh backoff.
        adapter?.client.setNetworkAvailable(available)
        // An MDM restart may have stopped the engine before the path went away.
        // Resume that pending policy restart; ordinary handovers never stop it.
        if available, restartPending, !isRestartInProgress {
            scheduleRestart(after: 0)
        }
        if change.networkChanged {
            // The core coalesces changes and sweeps stale connections/dials. Keep
            // delivering events while reconnecting so a second SIM switch is not lost.
            adapter?.client.notifyNetworkChange()
        }
    }

    /// Starts the status line and, with trace logs, the exit peer stats. Must run on `monitorQueue`.
    private func noteNetworkEvent() {
        scheduleStatusLog()
        if traceLogsActive {
            startExitPeerStats()
        }
    }

    /// Keeps the interface re-check running only while NetworkReconnectionState needs it.
    /// Each tick goes through handleNetworkChange, which calls this again. Must run on `monitorQueue`.
    private func updateInterfaceRecheck(restartBackoff: Bool = false) {
        let wasRunning = interfaceRecheck.isRunning
        if restartBackoff {
            interfaceRecheck.cancel()
        }
        interfaceRecheck.update(needed: reconnection.needsInterfaceRecheck) { [weak self] in
            guard let self, let monitor = self.pathMonitor else { return }
            self.handleNetworkChange(path: monitor.currentPath, source: .recheck)
        }
        if !wasRunning, interfaceRecheck.isRunning {
            AppLogger.shared.log("Interface recheck: started, no network on an untrusted path monitor")
        } else if wasRunning, !interfaceRecheck.isRunning {
            AppLogger.shared.log("Interface recheck: stopped, available=\(latestPathIsSatisfied), trusted=\(reconnection.isPathMonitorTrusted), active=\(reconnection.isActive)")
        }
    }

    /// Publishes the reasserting flag only when it changes. Must run on `monitorQueue`.
    private func applyReasserting() {
        let value = reconnection.isReasserting
        guard reasserting != value else { return }
        AppLogger.shared.log("Reasserting: \(value)")
        reasserting = value
    }

    /// Logs one status line after the network has been quiet for `statusLogDelay`.
    /// A newer network event replaces the pending line. Must run on `monitorQueue`.
    private func scheduleStatusLog() {
        statusLogWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.statusLogWorkItem = nil
            self.logStatus()
        }
        statusLogWorkItem = workItem
        monitorQueue.asyncAfter(deadline: .now() + Self.statusLogDelay, execute: workItem)
    }

    /// Samples exit peer stats after a network event. A dead WireGuard session under a live
    /// relay shows as tx growing while rx and the handshake stand still. A new event restarts
    /// the count and keeps the running timer, so repeated events cannot starve the samples.
    /// Must run on `monitorQueue`.
    private func startExitPeerStats() {
        exitPeerStatsSamplesLeft = Self.exitPeerStatsSamples
        if exitPeerStatsWorkItem == nil {
            scheduleNextExitPeerStats()
        }
    }

    private func scheduleNextExitPeerStats() {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.exitPeerStatsWorkItem = nil
            self.logExitPeerStats()
            self.exitPeerStatsSamplesLeft -= 1
            if self.exitPeerStatsSamplesLeft > 0 {
                self.scheduleNextExitPeerStats()
            }
        }
        exitPeerStatsWorkItem = workItem
        monitorQueue.asyncAfter(deadline: .now() + Self.exitPeerStatsInterval, execute: workItem)
    }

    private func logExitPeerStats() {
        guard let adapter else { return }
        do {
            try adapter.client.refreshWireGuardStats()
        } catch {
            AppLogger.shared.log("Exit peer stats failed: \(error.localizedDescription)")
            return
        }
        guard let status = adapter.client.getStatusDetails() else { return }
        for i in 0..<status.size() {
            guard let peer = status.get(i), Self.isExitPeer(peer) else { continue }
            AppLogger.shared.log("Exit peer stats: \(peer.pubKey.prefix(5)) \(peer.connStatus) handshake=\(peer.lastWireguardHandshake) rx=\(peer.bytesRx) tx=\(peer.bytesTx)")
        }
    }

    private static func isExitPeer(_ peer: NetBirdSDKPeerInfo) -> Bool {
        let routes = peer.getRouteDetails()
        return (0..<(routes?.size() ?? 0)).contains { index in
            guard let route = routes?.get(index)?.route else { return false }
            return route == "0.0.0.0/0" || route == "::/0"
        }
    }

    /// Handshake and traffic counters are left out: this read does not refresh them.
    private func logStatus() {
        guard let adapter, let status = adapter.client.getStatusDetails() else { return }
        var connectedCount = 0
        var relayedCount = 0
        var exitPeers: [String] = []
        for i in 0..<status.size() {
            guard let peer = status.get(i) else { continue }
            let isConnected = peer.connStatus == "Connected"
            if isConnected {
                connectedCount += 1
                if peer.relayed { relayedCount += 1 }
            }
            if Self.isExitPeer(peer) {
                exitPeers.append("\(peer.pubKey.prefix(5)) \(peer.connStatus) relayed=\(peer.relayed) since=\(peer.connStatusUpdate)")
            }
        }
        AppLogger.shared.log("Status after network event: state=\(adapter.clientState), peers=\(connectedCount)/\(status.size()), relayed=\(relayedCount), exit=\(exitPeers)")
    }

    /// Runs one serialized engine stop/start transaction against the latest usable path.
    /// - Parameter onRestarted: run only when the engine is back up. Callers
    ///   that must not report success early — an applied MDM policy, say —
    ///   hang their side effect here rather than on the call returning, which
    ///   happens long before the restart finishes.
    func restartClient(onRestarted: (() -> Void)? = nil) {
        networkChangeWorkItem = nil

        guard !isTunnelStopping else {
            AppLogger.shared.log("restartClient: ignored while tunnel is stopping")
            return
        }

        guard let adapter = adapter else {
            AppLogger.shared.log("restartClient: adapter is nil")
            return
        }

        if isInitialStartInFlight {
            AppLogger.shared.log("restartClient: skipping - initial connection still in flight")
            return
        }

        // MDM is the only completion owner: updates coalesce to the latest
        // policy, so recovery publishes one policy-applied notification.
        if let onRestarted { restartCompletion = onRestarted }

        if isRestartInProgress {
            AppLogger.shared.log("restartClient: queuing follow-up - restart already in progress")
            restartPending = true
            return
        }
        restartPending = false
        AppLogger.shared.log("restartClient: starting restart sequence")
        let lifecycle = tunnelGeneration
        isRestartInProgress = true
        adapter.isRestarting = true
        restartGeneration &+= 1
        let generation = restartGeneration
        activeRestartGeneration = generation

        // A hung Go stop/start must fail closed. Merely clearing the flags would
        // allow another restart to overlap it, and its late callback could revive
        // an engine attached to a stale network path.
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.activeRestartGeneration == generation else { return }
            AppLogger.shared.log("restartClient[\(generation)]: timeout - tearing down stale tunnel")
            self.restartPending = false
            self.finishRestartTransaction(generation: generation, schedulePending: false)
            self.updateWidgetStatus("disconnected")
            self.cancelTunnelWithError(NSError(
                domain: "io.netbird.NetbirdNetworkExtension",
                code: 1002,
                userInfo: [NSLocalizedDescriptionKey: "VPN restart timed out."]
            ))
        }
        monitorQueue.asyncAfter(deadline: .now() + Self.restartWatchdogTimeout, execute: timeoutWorkItem)

        adapter.stop { [weak self] in
            self?.monitorQueue.async { [weak self] in
                guard let self = self else { return }
                guard self.activeRestartGeneration == generation else {
                    AppLogger.shared.log("restartClient[\(generation)]: ignoring stale stop completion")
                    return
                }
                AppLogger.shared.log("restartClient[\(generation)]: stop completed, checking path and login status")

                // Never start the engine against an unavailable path. The next
                // satisfied NWPath update will schedule the pending reconciliation.
                guard self.latestPathIsSatisfied else {
                    AppLogger.shared.log("restartClient: path unavailable after stop - waiting for recovery")
                    self.restartPending = true
                    timeoutWorkItem.cancel()
                    self.finishRestartTransaction(generation: generation)
                    return
                }

            // Tokens may have expired during a network change (common with self-hosted servers
            // that have shorter token lifetimes). Check before restarting; if login is required
            // signal the main app so it can show the re-auth UI instead of silently failing.
            // The cached check reads the auth state the engine already recorded, so a network
            // change no longer costs a Login RPC. An expiry the recorder has not seen yet is
            // still caught one step later: the restarted engine's own login fails with
            // PermissionDenied and drives onLoginRequired from the connection listener.
            if self.adapter?.needsLoginCached() == true {
                AppLogger.shared.log("restartClient: login required — signaling main app, skipping restart")
                self.signalLoginRequired()
                self.updateWidgetStatus("disconnected")
                timeoutWorkItem.cancel()
                self.finishRestartTransaction(generation: generation, schedulePending: false)
                return
            }

            // stopTunnel may have begun while this pipeline sat in its stop
            // phase. The scheduling-time guard cannot see that, and cancelling
            // the retry work item cannot stop work already past it — so check
            // again here, immediately before bringing the engine back up.
            if !self.isCurrentGeneration(lifecycle) {
                AppLogger.shared.log("restartClient: tunnel lifecycle moved on — abandoning restart")
                timeoutWorkItem.cancel()
                self.finishRestartTransaction(generation: generation, schedulePending: false)
                return
            }

            AppLogger.shared.log("restartClient: starting client")
            self.adapter?.start(onConnectionChanged: { [weak self] state in
                self?.monitorQueue.async {
                    // Keep ownership after the restart transaction finishes, but
                    // reject notifications from engines replaced by a later restart.
                    guard let self, self.isCurrentGeneration(lifecycle), self.reconnection.isActive,
                          self.restartGeneration == generation else { return }
                    self.reconnection.connectionChanged(state)
                    self.applyReasserting()
                }
            }) { [weak self] error in
                // Cancel timeout whether start succeeds or not
                timeoutWorkItem.cancel()

                self?.monitorQueue.async { [weak self] in
                    guard let self = self else { return }
                    guard self.activeRestartGeneration == generation else {
                        AppLogger.shared.log("restartClient[\(generation)]: ignoring stale start completion")
                        return
                    }
                    if let error = error {
                    AppLogger.shared.log("restartClient: start failed - \(error.localizedDescription)")
                    // If the start failed because the session expired, the connection
                    // listener may have suppressed its login-required signalling: it skips
                    // both checks while isRestarting is still true, which covers every
                    // onDisconnected delivered during the stop phase. Re-check the
                    // recorder here — the engine marks it with PermissionDenied before
                    // Run() returns — and signal + tear down so the dead tunnel doesn't
                    // linger and black-hole traffic.
                    if self.adapter?.needsLoginCached() == true {
                        AppLogger.shared.log("restartClient: start failed due to expired login — signaling and tearing down")
                        self.signalLoginRequired()
                        self.cancelTunnelWithError(NSError(
                            domain: "io.netbird.NetbirdNetworkExtension",
                            code: 1001,
                            userInfo: [NSLocalizedDescriptionKey: "Login required."]
                        ))
                        self.updateWidgetStatus("disconnected")
                        self.finishRestartTransaction(generation: generation, schedulePending: false)
                        return
                    }
                    self.updateWidgetStatus("disconnected")
                    let pathChangedAgain = self.restartPending && self.latestPathIsSatisfied
                    self.finishRestartTransaction(generation: generation)
                    if !pathChangedAgain {
                        self.scheduleRestartRetry(afterFailureOf: generation)
                    }
                } else {
                    AppLogger.shared.log("restartClient: start completed successfully")
                    // A restart that finished into a teardown has not put any
                    // policy into force, so it must not report that it did.
                    if self.isCurrentGeneration(lifecycle) {
                        // A policy restart may replace a still-pending initial start
                        // after its guard expires. Only the replacement may finish it.
                        self.endInitialStart()
                        self.completeTunnelStart(with: nil, settingsSession: self.armedStartSession)
                        let completion = self.restartCompletion
                        self.restartCompletion = nil
                        completion?()
                    }
                    self.restartRetryCount = 0
                    self.updateWidgetStatus("connected")
                    self.finishRestartTransaction(generation: generation)
                }
                }
            }
            }
        }
    }

    /// Signals that a policy change was applied, using the same two-path
    /// delivery as the login-required signal: a flag in the shared app-group
    /// container that the main app picks up when it becomes active, plus a
    /// best-effort local notification for the case where it does not.
    private func signalMDMPolicyApplied() {
        let userDefaults = UserDefaults(suiteName: GlobalConstants.userPreferencesSuiteName)
        userDefaults?.set(true, forKey: GlobalConstants.keyMDMPolicyApplied)
        userDefaults?.synchronize()

        let content = UNMutableNotificationContent()
        content.title = String(localized: "MDM policy applied")
        content.body = String(localized: "NetBird configuration was updated by your IT policy.")
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: GlobalConstants.notificationMDMPolicyApplied,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                AppLogger.shared.log("MDM: policy-applied notification not delivered from extension: \(error)")
            }
        }
    }

    /// Completes one serialized stop/start transaction and, if the path changed
    /// while it was running, schedules exactly one follow-up reconciliation.
    /// Must be called on monitorQueue.
    private func finishRestartTransaction(generation: UInt64, schedulePending: Bool = true) {
        guard activeRestartGeneration == generation else { return }
        adapter?.isRestarting = false
        isRestartInProgress = false
        activeRestartGeneration = nil

        guard schedulePending else {
            restartCompletion = nil
            restartPending = false
            return
        }
        guard restartPending, latestPathIsSatisfied else { return }
        restartPending = false
        scheduleRestart(after: 1.0)
    }

    /// Replaces any not-yet-started reconciliation with one debounce timer.
    /// Must be called on monitorQueue.
    private func scheduleRestart(after delay: TimeInterval) {
        networkChangeWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.networkChangeWorkItem = nil
            self?.restartClient()
        }
        networkChangeWorkItem = workItem
        monitorQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    /// Retries a failed engine start with bounded exponential backoff. A stop,
    /// newer path change, or newer restart invalidates/cancels the queued work.
    /// Must be called on monitorQueue.
    private func scheduleRestartRetry(afterFailureOf generation: UInt64) {
        guard !isTunnelStopping else { return }
        // An outage must park recovery, not discard it after the engine stopped.
        guard latestPathIsSatisfied else {
            restartPending = true
            return
        }

        guard restartRetryCount < Self.restartMaxRetries else {
            AppLogger.shared.log("restartClient: exhausted \(Self.restartMaxRetries) retries - tearing down tunnel")
            restartRetryCount = 0
            restartCompletion = nil
            cancelTunnelWithError(NSError(
                domain: "io.netbird.NetbirdNetworkExtension",
                code: 1005,
                userInfo: [NSLocalizedDescriptionKey: "Could not restart NetBird after a network change."]
            ))
            return
        }

        restartRetryCount += 1
        let attempt = restartRetryCount
        let delay = Self.restartRetryBaseDelay * pow(2.0, Double(attempt - 1))
        AppLogger.shared.log("restartClient: scheduling retry \(attempt)/\(Self.restartMaxRetries) in \(delay)s")

        networkChangeWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self,
                  !self.isTunnelStopping,
                  self.restartGeneration == generation else { return }
            guard self.latestPathIsSatisfied else {
                self.restartPending = true
                self.networkChangeWorkItem = nil
                return
            }
            self.networkChangeWorkItem = nil
            self.restartClient()
        }
        networkChangeWorkItem = workItem
        monitorQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    /// Signals login required by persisting a flag to the shared app-group container.
    /// The main app reads this flag when it becomes active and handles notification scheduling.
    /// Direct notification from extension is best-effort only since NEPacketTunnelProvider
    /// notification scheduling is unreliable.
    func signalLoginRequired() {
        let userDefaults = UserDefaults(suiteName: GlobalConstants.userPreferencesSuiteName)
        userDefaults?.set(true, forKey: GlobalConstants.keyLoginRequired)
        userDefaults?.set(true, forKey: GlobalConstants.keyWidgetLoginRequired)
        userDefaults?.synchronize()
        AppLogger.shared.log("Login required flag set in shared container")

        // Best-effort notification attempt from extension (may not work reliably)
        sendLoginNotificationBestEffort()
    }

    private func sendLoginNotificationBestEffort() {
        // Skip authorization check — in a Network Extension context,
        // UNUserNotificationCenter reports the extension bundle's status
        // (always .notDetermined), not the containing app's granted permission.
        // Attempt delivery unconditionally and let the system reject if needed.
        let content = UNMutableNotificationContent()
        content.title = String(localized: "VPN Disconnected")
        content.body = String(localized: "Re-authentication required. Tap to log in and restore your VPN connection.")
        content.sound = .default

        // Delayed so the main app process (if backgrounded) can cancel this pending request
        // and deliver its own — prevents the duplicate that occurs when both paths fire.
        // If the app is force-quit, the delay expires and this notification fires instead.
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false)
        let request = UNNotificationRequest(
            identifier: GlobalConstants.notificationLoginRequired,
            content: content,
            trigger: trigger
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                AppLogger.shared.log("Extension notification attempt failed: \(error.localizedDescription)")
            } else {
                AppLogger.shared.log("Extension notification scheduled with 3s delay")
            }
        }
    }

    func setNetworkUnavailableFlag(_ unavailable: Bool) {
        let userDefaults = UserDefaults(suiteName: GlobalConstants.userPreferencesSuiteName)
        userDefaults?.set(unavailable, forKey: GlobalConstants.keyNetworkUnavailable)
        userDefaults?.synchronize()
        AppLogger.shared.log("Network unavailable flag set to \(unavailable)")
    }

    func login(completionHandler: (Data?) -> Void) {
        guard let adapter = adapter else {
            completionHandler(nil)
            return
        }
        let urlString = adapter.login()
        let data = urlString.data(using: .utf8)
        completionHandler(data)
    }

    func getStatus(completionHandler: (Data?) -> Void) {
        guard let adapter = adapter else {
            completionHandler(nil)
            return
        }
        guard let statusDetailsMessage = adapter.client.getStatusDetails() else {
            AppLogger.shared.log("Did not receive status details.")
            completionHandler(nil)
            return
        }

        var peerInfoArray: [PeerInfo] = []
        for i in 0..<statusDetailsMessage.size() {
            guard let peer = statusDetailsMessage.get(i) else { continue }
            let routes = peer.getRouteDetails()

            var routesArray: [String] = []
            for j in 0..<(routes?.size() ?? 0) {
                if let route = routes?.get(j) {
                    routesArray.append(route.route)
                }
            }

            let peerInfo = PeerInfo(
                ip: peer.ip,
                ipv6: peer.iPv6,
                fqdn: peer.fqdn,
                localIceCandidateEndpoint: peer.localIceCandidateEndpoint,
                remoteIceCandidateEndpoint: peer.remoteIceCandidateEndpoint,
                localIceCandidateType: peer.localIceCandidateType,
                remoteIceCandidateType: peer.remoteIceCandidateType,
                pubKey: peer.pubKey,
                latency: peer.latency,
                bytesRx: peer.bytesRx,
                bytesTx: peer.bytesTx,
                connStatus: peer.connStatus,
                connStatusUpdate: peer.connStatusUpdate,
                direct: peer.direct,
                lastWireguardHandshake: peer.lastWireguardHandshake,
                relayed: peer.relayed,
                rosenpassEnabled: peer.rosenpassEnabled,
                routes: routesArray
            )
            peerInfoArray.append(peerInfo)
        }

        let clientState = adapter.clientState
        let statusDetails = StatusDetails(
            ip: statusDetailsMessage.getIP(),
            ipv6: statusDetailsMessage.getIPv6(),
            fqdn: statusDetailsMessage.getFQDN(),
            managementStatus: clientState,
            peerInfo: peerInfoArray
        )

        do {
            let data = try PropertyListEncoder().encode(statusDetails)
            completionHandler(data)
        } catch {
            AppLogger.shared.log("Failed to encode status details: \(error.localizedDescription)")
            do {
                let defaultStatus = StatusDetails(ip: "", fqdn: "", managementStatus: clientState, peerInfo: [])
                let data = try PropertyListEncoder().encode(defaultStatus)
                completionHandler(data)
            } catch {
                AppLogger.shared.log("Failed to encode default status: \(error.localizedDescription)")
                completionHandler(nil)
            }
        }
    }

    func getSelectRoutes(completionHandler: (Data?) -> Void) {
        guard let adapter = adapter else {
            completionHandler(nil)
            return
        }
        do {
            let routeSelectionDetailsMessage = try adapter.client.getRoutesSelectionDetails()

            let routeSelectionInfo: [RoutesSelectionInfo] = (0..<routeSelectionDetailsMessage.size()).compactMap { index -> RoutesSelectionInfo? in
                guard let route = routeSelectionDetailsMessage.get(index) else { return nil }

                let domainCount = route.domains.map { $0.size() } ?? 0
                let domains = (0..<domainCount).compactMap { domainIndex -> DomainDetails? in
                    guard let domain = route.domains?.get(domainIndex) else { return nil }
                    let resolvedIPsRef = domain.getResolvedIPs()
                    let resolvedIPs: [String] = (0..<(resolvedIPsRef?.size() ?? 0)).map { ipIndex in
                        resolvedIPsRef?.get(ipIndex) ?? ""
                    }.filter { !$0.isEmpty }
                    return DomainDetails(domain: domain.domain, resolvedIPs: resolvedIPs)
                }

                return RoutesSelectionInfo(
                    name: route.id_,
                    network: route.network,
                    domains: domains,
                    selected: route.selected,
                    status: route.status
                )
            }

            let routeSelectionDetails = RoutesSelectionDetails(
                all: routeSelectionDetailsMessage.all,
                append: routeSelectionDetailsMessage.append,
                routeSelectionInfo: routeSelectionInfo
            )

            let data = try PropertyListEncoder().encode(routeSelectionDetails)
            completionHandler(data)
        } catch {
            // No payload, not an empty list. The app takes any answer from the core as the
            // truth about the network map and replaces its cached routes with it, while a
            // missing payload is a failed read that leaves the cache alone. The usual
            // failure here is "not connected": the app's read on `.connected` arrives
            // before the engine is reachable, and answering it with zero routes emptied
            // the exit node selector until some view happened to read again.
            AppLogger.shared.log("Error retrieving or encoding route selection details: \(error.localizedDescription)")
            completionHandler(nil)
        }
    }

    func selectRoute(id: String) {
        guard let adapter = adapter else { return }
        do {
            try adapter.client.selectRoute(id)
            AppLogger.shared.log("Route selected: \(NetworkSettingsLogLine.name(id))")
        } catch {
            AppLogger.shared.log("Failed to select route \(NetworkSettingsLogLine.name(id)): \(error.localizedDescription)")
        }
    }

    func deselectRoute(id: String) {
        guard let adapter = adapter else { return }
        do {
            try adapter.client.deselectRoute(id)
            AppLogger.shared.log("Route deselected: \(NetworkSettingsLogLine.name(id))")
        } catch {
            AppLogger.shared.log("Failed to deselect route \(NetworkSettingsLogLine.name(id)): \(error.localizedDescription)")
        }
    }

    func debugBundle(anonymize: Bool, completionHandler: @escaping (Data?) -> Void) {
        guard let adapter = adapter else {
            completionHandler("error:adapter not available".data(using: .utf8))
            return
        }
        DispatchQueue.global(qos: .utility).async {
            var error: NSError?
            // The strict level stays unused until the troubleshoot screen
            // grows an option for it.
            let key = adapter.client.debugBundle(anonymize, anonymizeLevel: NetBirdSDKAnonymizeLevelDefault, error: &error)
            if let error = error {
                completionHandler("error:\(error.localizedDescription)".data(using: .utf8))
            } else {
                completionHandler(key.data(using: .utf8))
            }
        }
    }

    /// Serves the app's file drop messages. Every Go call runs off the message
    /// thread: sends and accepts can block on disk and network for a while, and
    /// the provider must stay responsive to other messages meanwhile.
    func handleFileDropMessage(_ command: String, completionHandler: @escaping (Data?) -> Void) {
        guard let fileDrop = adapter?.fileDrop() else {
            completionHandler(nil)
            return
        }

        fileDropQueue.async { [weak self] in
            switch command {
            case "List":
                self?.fileDropList(fileDrop, completionHandler: completionHandler)
            case let c where c.hasPrefix("Send:"):
                self?.fileDropSend(fileDrop, payload: String(c.dropFirst("Send:".count)), completionHandler: completionHandler)
            case let c where c.hasPrefix("Accept:"):
                let ok = (try? fileDrop.accept(String(c.dropFirst("Accept:".count)))) != nil
                completionHandler((ok ? "true" : "false").data(using: .utf8))
            case let c where c.hasPrefix("Decline:"):
                let ok = (try? fileDrop.decline(String(c.dropFirst("Decline:".count)))) != nil
                completionHandler((ok ? "true" : "false").data(using: .utf8))
            case let c where c.hasPrefix("Stop:"):
                fileDrop.cancel(String(c.dropFirst("Stop:".count)))
                completionHandler("true".data(using: .utf8))
            case let c where c.hasPrefix("Remove:"):
                fileDrop.deleteTransfer(String(c.dropFirst("Remove:".count)))
                completionHandler("true".data(using: .utf8))
            case "GetMode":
                completionHandler(String(fileDrop.mode()).data(using: .utf8))
            case let c where c.hasPrefix("SetMode:"):
                let mode = Int(c.dropFirst("SetMode:".count)) ?? -1
                let ok = mode >= 0 && (try? fileDrop.setMode(mode)) != nil
                completionHandler((ok ? "true" : "false").data(using: .utf8))
            default:
                AppLogger.shared.log("Unknown file drop message: \(command)")
                completionHandler(nil)
            }
        }
    }

    private func fileDropList(_ fileDrop: NetBirdSDKFileDrop, completionHandler: (Data?) -> Void) {
        guard let array = fileDrop.transfers() else {
            completionHandler(nil)
            return
        }

        var transfers: [FileDropTransferInfo] = []
        for i in 0..<array.length() {
            guard let t = array.get(i) else { continue }
            transfers.append(FileDropTransferInfo(sdk: t))
        }

        do {
            let data = try PropertyListEncoder().encode(transfers)
            completionHandler(data)
        } catch {
            AppLogger.shared.log("Failed to encode file drop transfers: \(error.localizedDescription)")
            completionHandler(nil)
        }
    }

    private func fileDropSend(_ fileDrop: NetBirdSDKFileDrop, payload: String, completionHandler: @escaping (Data?) -> Void) {
        let respond: (FileDropSendResponse) -> Void = { response in
            let data = try? PropertyListEncoder().encode(response)
            completionHandler(data)
        }

        guard let requestData = payload.data(using: .utf8),
              let request = try? JSONDecoder().decode(FileDropSendRequest.self, from: requestData) else {
            respond(FileDropSendResponse(transferID: "", error: "invalid send request"))
            return
        }

        var error: NSError?
        if !request.text.isEmpty {
            let transferID = fileDrop.sendText(request.peerKey, peerName: request.peerName, peerIP: request.peerIP,
                                               text: request.text, secret: request.secret, error: &error)
            if let error = error {
                respond(FileDropSendResponse(transferID: "", error: error.localizedDescription))
                return
            }
            respond(FileDropSendResponse(transferID: transferID, error: ""))
            return
        }

        guard let payloads = NetBirdSDKNewFileDropPayloads() else {
            respond(FileDropSendResponse(transferID: "", error: "payloads unavailable"))
            return
        }

        do {
            for file in request.files {
                try payloads.addFile(file.name, size: file.size, contentType: file.contentType, source: file.path)
            }
        } catch {
            respond(FileDropSendResponse(transferID: "", error: error.localizedDescription))
            return
        }

        let transferID = fileDrop.send(request.peerKey, peerName: request.peerName, peerIP: request.peerIP,
                                       payloads: payloads, error: &error)
        if let error = error {
            respond(FileDropSendResponse(transferID: "", error: error.localizedDescription))
            return
        }
        respond(FileDropSendResponse(transferID: transferID, error: ""))
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    /// Mirrors incoming transfer events into local notifications, so an offer
    /// or a finished download surfaces without the app being open. Delivery is
    /// best-effort: notification scheduling from a Network Extension can be
    /// rejected by the system, and the Files tab still shows everything.
    private class FileDropNotifier: NSObject, NetBirdSDKFileDropListenerProtocol {

        private enum Event: Int {
            case offer = 0
            case completed = 1
            case failed = 2
            case withdrawn = 3
            case progress = 4
        }

        func onFileDropEvent(_ kind: Int, transfer: NetBirdSDKFileDropTransfer?) {
            if Event(rawValue: kind) != .progress {
                CFNotificationCenterPostNotification(
                    CFNotificationCenterGetDarwinNotifyCenter(),
                    CFNotificationName(GlobalConstants.darwinNotificationFileDropChanged as CFString),
                    nil,
                    nil,
                    true
                )
            }
            guard let transfer = transfer, !transfer.outgoing else { return }

            let center = UNUserNotificationCenter.current()
            let offerID = "netbird.filedrop.offer.\(transfer.id_)"
            let doneID = "netbird.filedrop.done.\(transfer.id_)"

            switch Event(rawValue: kind) {
            case .offer:
                guard transfer.state == 0 else { return }
                let format = NSLocalizedString(
                    "file_drop_notification_offer_body",
                    value: "%1$@ wants to send you %2$@.",
                    comment: "peer name, what is being offered")
                post(id: offerID,
                     title: NSLocalizedString("file_drop_notification_offer_title",
                                              value: "Incoming file", comment: ""),
                     body: String(format: format, transfer.peerName, itemLabel(transfer)),
                     category: FileDropNotification.offerCategory,
                     transferID: transfer.id_)
            case .completed:
                center.removePendingNotificationRequests(withIdentifiers: [offerID])
                center.removeDeliveredNotifications(withIdentifiers: [offerID])
                let format = NSLocalizedString(
                    "file_drop_notification_done_body",
                    value: "%1$@ from %2$@. Open NetBird to save it.",
                    comment: "what arrived, peer name")
                post(id: doneID,
                     title: NSLocalizedString("file_drop_notification_done_title",
                                              value: "File received", comment: ""),
                     body: String(format: format, itemLabel(transfer), transfer.peerName),
                     transferID: transfer.id_)
            case .withdrawn, .failed:
                center.removePendingNotificationRequests(withIdentifiers: [offerID])
                center.removeDeliveredNotifications(withIdentifiers: [offerID])
            default:
                break
            }
        }

        /// Never the text itself: a notification can show on the lock screen.
        private func itemLabel(_ transfer: NetBirdSDKFileDropTransfer) -> String {
            if transfer.isText {
                if transfer.secret {
                    return NSLocalizedString("file_drop_notification_item_secret",
                                             value: "a secret text", comment: "")
                }
                return NSLocalizedString("file_drop_notification_item_text",
                                         value: "a text snippet", comment: "")
            }
            if transfer.kind == FileDropKind.files.rawValue {
                let format = NSLocalizedString("file_drop_notification_item_files",
                                               value: "%d files", comment: "file count")
                return String(format: format, transfer.fileCount)
            }
            let name = transfer.entries()
            return name.isEmpty
                ? NSLocalizedString("file_drop_notification_item_file", value: "a file", comment: "")
                : name
        }

        /// The category carries the Accept and Decline buttons, which the app
        /// registers: categories set from a Network Extension are not reliably
        /// picked up by the system. The transfer ID rides along so the app can
        /// answer the right offer straight from the notification.
        private func post(id: String, title: String, body: String,
                          category: String? = nil, transferID: String) {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = [FileDropNotification.transferIDKey: transferID]
            content.threadIdentifier = "io.netbird.filedrop"
            if let category = category {
                content.categoryIdentifier = category
            }

            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request) { error in
                if let error = error {
                    AppLogger.shared.log("file drop notification failed: \(error.localizedDescription)")
                }
            }
        }
    }

    override func wake() {
        // Sockets can go stale while the device sleeps: let the core check its heartbeats.
        NetBirdSDKCheckHeartbeatsNow()
        monitorQueue.async { [weak self] in
            guard let self, self.reconnection.isActive, let monitor = self.pathMonitor else { return }
            // Wake alone does not prove sockets are stale. Reconcile the path,
            // preserving healthy connections and leaving liveness to the core.
            self.handleNetworkChange(path: monitor.currentPath, source: .wake)
        }
    }

    /// Writes the resolved VPN status to shared UserDefaults and triggers a widget reload.
    /// Called from start/stop completion so the widget reflects the real tunnel state
    /// without waiting for the widget's own polling cycle.
    private func updateWidgetStatus(_ status: String) {
        // adapter.start completions land on a global queue, so one can arrive
        // after stopTunnel has already written "disconnected". Guarding here
        // rather than at each call site covers startTunnel and every restart
        // path at once.
        if status == "connected", isTearingDown {
            AppLogger.shared.log("updateWidgetStatus: ignoring \"connected\" during teardown")
            return
        }
        let defaults = UserDefaults(suiteName: GlobalConstants.userPreferencesSuiteName)
        defaults?.set(status, forKey: GlobalConstants.keyWidgetVPNStatus)
        if status == "connected" {
            defaults?.set(false, forKey: GlobalConstants.keyWidgetLoginRequired)
        }
        AppLogger.shared.log("updateWidgetStatus: \(status)")
        // For "connected", delay the reload by 1 s so the NE connection status has time
        // to propagate from the tunnel process to the widget extension process before
        // VPNStatusProvider queries NETunnelProviderManager.loadAllFromPreferences().
        // Without this delay the widget briefly shows "Disconnected / Connect" right
        // after a successful connect, then stays wrong until the next poll.
        let delay: TimeInterval = (status == "connected") ? 1.0 : 0.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            WidgetCenter.shared.reloadAllTimelines()
            // The app is often not running when another VPN takes over, so the
            // Control Center toggle would keep showing NetBird as connected.
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadControls(ofKind: "io.netbird.vpn.control")
            }
        }
    }

    /// Called by the settings manager once the OS has accepted `settings`.
    func tunnelSettingsApplied(_ settings: NEPacketTunnelNetworkSettings) {
        monitorQueue.async { [weak self] in
            self?.scheduleSettingsLog(settings)
        }
    }

    /// Go applies one route list per prefix and sends no end signal, so printing each list
    /// would grow with the square of the route count. Logs only the last list of a burst.
    /// Must run on `monitorQueue`.
    private func scheduleSettingsLog(_ settings: NEPacketTunnelNetworkSettings) {
        settingsLogWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.settingsLogWorkItem = nil
            self.logSettings(settings)
        }
        settingsLogWorkItem = workItem
        monitorQueue.asyncAfter(deadline: .now() + Self.settingsLogDelay, execute: workItem)
    }

    private func logSettings(_ settings: NEPacketTunnelNetworkSettings) {
        let ipv4Routes: [String] = settings.ipv4Settings?.includedRoutes?.map { route in
            let prefixLength = route.destinationSubnetMask
                .split(separator: ".")
                .compactMap { UInt8($0) }
                .reduce(0) { $0 + $1.nonzeroBitCount }
            return "\(route.destinationAddress)/\(prefixLength)"
        } ?? []
        let ipv6Routes: [String] = settings.ipv6Settings?.includedRoutes?.map {
            "\($0.destinationAddress)/\($0.destinationNetworkPrefixLength)"
        } ?? []
        let dns = settings.dnsSettings
        let line = NetworkSettingsLogLine.make(
            ipv4Routes: ipv4Routes,
            ipv6Routes: ipv6Routes,
            previousRoutes: loggedRoutes,
            dnsServers: dns?.servers ?? [],
            matchDomains: dns?.matchDomains ?? [],
            searchDomains: dns?.searchDomains ?? []
        )
        loggedRoutes = ipv4Routes + ipv6Routes
        AppLogger.shared.log("Network settings applied: \(line)")
    }

    // MARK: - MDM managed-configuration observer

    /// Subscribes to UserDefaults.didChangeNotification so changes to
    /// the OS-pushed MDM managed-config dictionary
    /// (UserDefaults["com.apple.configuration.managed"]) trigger an
    /// engine restart. iOS does NOT fire a dedicated MDM notification
    /// — the entire UserDefaults change channel is shared, so this
    /// fires on every unrelated preference write too. Deciding whether
    /// the policy actually changed is Go's job; see the handler.
    /// Listens for the app telling us the App Group mirror of the managed
    /// configuration changed.
    ///
    /// This is the path a real MDM push actually takes to the extension: iOS
    /// writes the policy into the app's preferences domain, the app mirrors it
    /// into the App Group and posts this Darwin notification. The
    /// UserDefaults.didChangeNotification observer below is process-local and
    /// never fires for any of that.
    private func startObservingMDMMirror() {
        guard !isObservingMDMMirror else { return }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let provider = Unmanaged<PacketTunnelProvider>
                    .fromOpaque(observer)
                    .takeUnretainedValue()
                AppLogger.shared.log("MDM: App Group mirror changed; checking the policy")
                provider.handleManagedConfigDidChangeIfRelevant()
            },
            GlobalConstants.darwinNotificationMDMPolicyChanged as CFString,
            nil,
            .deliverImmediately
        )
        isObservingMDMMirror = true
    }

    /// Unregisters before the provider can go away: the observer holds an
    /// unretained pointer to it.
    private func stopObservingMDMMirror() {
        guard isObservingMDMMirror else { return }
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            CFNotificationName(GlobalConstants.darwinNotificationMDMPolicyChanged as CFString),
            nil
        )
        isObservingMDMMirror = false
    }

    private func startObservingMDMConfigChanges() {
        startObservingMDMMirror()
        if mdmConfigObserver != nil {
            return
        }
        mdmConfigObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleManagedConfigDidChangeIfRelevant()
        }
        AppLogger.shared.log("MDM: subscribed to managed-configuration changes")
    }

    private func stopObservingMDMConfigChanges() {
        stopObservingMDMMirror()
        if let token = mdmConfigObserver {
            NotificationCenter.default.removeObserver(token)
            mdmConfigObserver = nil
            AppLogger.shared.log("MDM: unsubscribed from managed-configuration changes")
        }
        pendingMDMRestart = false
    }

    /// Called from the UserDefaults notification. The dedup this shared
    /// channel needs lives in Go: hasMDMPolicyChanged() re-reads through
    /// the registered fetcher, diffs against its last observation, logs
    /// the per-key delta and returns true only on a real change. The
    /// detector is created by setMDMPolicyFetcher, so with no fetcher
    /// registered this is always false and nothing restarts.
    private func handleManagedConfigDidChangeIfRelevant() {
        guard let client = adapter?.client, client.hasMDMPolicyChanged() else {
            return
        }

        AppLogger.shared.log("MDM: managed configuration changed; restarting client")
        monitorQueue.async { [weak self] in
            self?.mdmRetryAttempts = 0
        }
        requestMDMRestart()
    }

    /// Drives the restart for a policy change, deferring around one already
    /// in flight.
    ///
    /// restartClient() returns immediately and does its work asynchronously,
    /// and it refuses to start while another restart runs. Calling it during
    /// one would therefore be a silent no-op for a policy Go has already
    /// marked as seen. Retry instead until the pipeline is free; its own
    /// 30-second timeout bounds the wait.
    private func requestMDMRestart() {
        // monitorQueue, not the main queue: the network-change path already
        // drives restartClient() from here, and isRestartInProgress is plain
        // shared state. Running the two on different queues lets both pass the
        // guard and start their own stop/start pipelines.
        monitorQueue.async { [weak self] in
            guard let self = self, !self.isTearingDown else { return }
            // isInitialStartInFlight, not a latch of our own: restartClient()
            // consults exactly this flag and returns early while it is set, so
            // a second guard would leave a window where this request passes,
            // clears pendingMDMRestart, and then finds the restart refused with
            // nothing left to retry it.
            guard !self.isRestartInProgress, !self.isInitialStartInFlight else {
                guard self.mdmRetryAttempts < Self.maxMDMRetryAttempts else {
                    // Past a full watchdog of headroom the pipeline is wedged,
                    // not busy, and a timer rescheduling itself forever would
                    // only hide that.
                    AppLogger.shared.log("MDM: giving up after \(self.mdmRetryAttempts) retries — a start or restart never finished; the policy will apply on the next change or tunnel start")
                    self.mdmRetryWorkItem = nil
                    self.mdmRetryAttempts = 0
                    self.pendingMDMRestart = false
                    return
                }
                self.mdmRetryAttempts += 1
                self.pendingMDMRestart = true
                AppLogger.shared.log("MDM: a start or restart is in flight; retry \(self.mdmRetryAttempts)/\(Self.maxMDMRetryAttempts)")
                self.mdmRetryWorkItem?.cancel()
                let retry = DispatchWorkItem { [weak self] in
                    guard let self = self, self.pendingMDMRestart, !self.isTearingDown else { return }
                    self.requestMDMRestart()
                }
                self.mdmRetryWorkItem = retry
                self.monitorQueue.asyncAfter(deadline: .now() + Self.mdmRetryInterval, execute: retry)
                return
            }
            self.mdmRetryWorkItem = nil
            self.mdmRetryAttempts = 0
            self.pendingMDMRestart = false
            // Only a restart that actually brought the engine back up means the
            // policy is in force; a deferred or failed one must not tell the
            // user otherwise.
            self.restartClient { [weak self] in
                self?.signalMDMPolicyApplied()
            }
        }
    }
}

func initializeLogging(loglevel: String) {
    let fileManager = FileManager.default

    let groupURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: GlobalConstants.userPreferencesSuiteName)
    let logURL = groupURL?.appendingPathComponent("logfile.log")

    var error: NSError?
    var success = false
    
    let logMessage = "Starting new log file from extension" + "\n"
        
    guard let logURLValid = logURL else {
            AppLogger.shared.log("Failed to get the log file URL.")
            return
        }
    
    if fileManager.fileExists(atPath: logURLValid.path) {
        if let fileHandle = try? FileHandle(forWritingTo: logURLValid) {
            do {
                try "".write(to: logURLValid, atomically: true, encoding: .utf8)
            } catch {
                AppLogger.shared.log("Error handling the log file: \(error)")
            }
            if let data = logMessage.data(using: .utf8) {
                fileHandle.write(data)
            }
            fileHandle.closeFile()
        } else {
            AppLogger.shared.log("Failed to open the log file for writing.")
        }
    } else {
        do {
            try logMessage.write(to: logURLValid, atomically: true, encoding: .utf8)
        } catch {
            AppLogger.shared.log("Failed to write to the log file: \(error.localizedDescription)")
        }
    }
    
    if let logPath = logURL?.path {
        success = NetBirdSDKInitializeLog(loglevel, logPath, &error)
    }
    if !success, let actualError = error {
       AppLogger.shared.log("Failed to initialize log: \(actualError.localizedDescription)")
   }
}

#if os(iOS)
extension PacketTunnelProvider: CTTelephonyNetworkInfoDelegate {
    func dataServiceIdentifierDidChange(_ identifier: String) {
        // CoreTelephony calls on a global queue. Read the current service on our
        // queue rather than trusting a potentially superseded callback argument.
        monitorQueue.async { [weak self] in
            guard let self, let monitor = self.pathMonitor else { return }
            self.handleNetworkChange(path: monitor.currentPath, source: .dataSIM)
        }
    }
}
#endif
