//
//  PacketTunnelProvider.swift
//  NetBirdTVNetworkExtension
//
//  Created by Ashley Mensah on 02.12.25.
//

import NetworkExtension
import Network
import os
import NetBirdSDK

private let logger = Logger(subsystem: "io.netbird.app.tv.extension", category: "PacketTunnelProvider")

// SSO Listener for config initialization
/// Used by initializeConfig to check if SSO is supported and save initial config
class ConfigInitSSOListener: NSObject, NetBirdSDKSSOListenerProtocol {
    var onResult: ((Bool?, Error?) -> Void)?

    func onSuccess(_ ssoSupported: Bool) {
        onResult?(ssoSupported, nil)
    }

    func onError(_ error: Error?) {
        onResult?(nil, error)
    }
}

class PacketTunnelProvider: NEPacketTunnelProvider {

    private lazy var tunnelManager: PacketTunnelProviderSettingsManager = {
        return PacketTunnelProviderSettingsManager(with: self)
    }()

    private lazy var adapter: NetBirdAdapter? = {
        return NetBirdAdapter(with: self.tunnelManager)
    }()

    var pathMonitor: NWPathMonitor?
    let monitorQueue = DispatchQueue(label: "NetworkMonitor")
    var currentNetworkType: NWInterface.InterfaceType?

    /// When startTunnel runs before the user is authenticated, the start is "parked"
    /// here instead of failing: the extension process stays alive so the main app can
    /// drive the device-auth flow via the "LoginTV" IPC message (IPC only reaches a
    /// running extension). The pending start is completed once loginTV succeeds.
    /// Owns all access to the parked-start state. Network Extension lifecycle calls,
    /// SDK callbacks, IPC handlers, and the watchdog can all run on different threads.
    private let parkedStartQueue = DispatchQueue(label: "io.netbird.tv.parkedStart")
    private var pendingStartCompletion: ((Error?) -> Void)?
    private var pendingStartWatchdog: DispatchWorkItem?
    private var pendingStartGeneration: UInt = 0

    override func startTunnel(options: [String : NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        // Before anything else: open the settings manager's lifecycle. The OS dropped the
        // previous tunnel's settings with its utun, so what the engine pushes now must not
        // be skipped as a repeat of them, and nothing left over from the previous tunnel
        // may act on this one. The session goes to the start-failure path below, which
        // may run after the next tunnel has started.
        let settingsSession = tunnelManager.reset()

        // CRITICAL: Log immediately to confirm startTunnel is being called
        // Use privacy: .public to avoid log redaction
        logger.info(">>> startTunnel: ENTRY - function was called <<<")
        NSLog("NetBirdTV: startTunnel ENTRY - function was called")

        let optionsDesc = options?.description ?? "nil"
        logger.info("startTunnel: options = \(optionsDesc, privacy: .public)")

        // On tvOS, config is loaded from UserDefaults directly in NetBirdAdapter.init()
        // No need to restore to file - the adapter handles this internally.
        if Preferences.hasConfigInUserDefaults() {
            logger.info("startTunnel: tvOS - config found in UserDefaults, will be loaded by adapter")
        } else {
            logger.info("startTunnel: tvOS - no config in UserDefaults, login will be required")
        }

        currentNetworkType = nil
        startMonitoringNetworkChanges()

        guard let adapter = adapter else {
            let error = NSError(
                domain: "io.netbird.NetBirdTVNetworkExtension",
                code: 1003,
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize NetBird adapter."]
            )
            completionHandler(error)
            return
        }

        let needsLogin = adapter.needsLogin()

        if needsLogin {
            // Don't fail the start: the device-auth flow needs a RUNNING extension to
            // receive the app's "LoginTV" IPC, and failing startTunnel would kill this
            // process before the app can ask. Park the completion and wait for login
            // (loginTV calls continuePendingStart() on success). No routes or addresses
            // are assigned while parked, so no traffic is affected.
            logger.info("startTunnel: login required — parking start until device auth completes")
            parkStartUntilLogin(completionHandler: completionHandler)
            return
        }

        // Tear the tunnel down if the auth session expires mid-session. The utun
        // interface is owned by the provider and outlives the Go engine, so without
        // an explicit teardown it lingers with the default route and black-holes
        // all traffic (same pattern the iOS provider handles).
        configureLoginRequiredHandler(for: adapter)

        // The adapter's start callback fires again on every reconnect, and with an error
        // whenever the engine's run loop exits — also for a restart within this tunnel, and
        // for the previous tunnel's engine, which a stop does not wait for. Only the first
        // report is the start outcome; only a failed start ends the tunnel without a
        // stopTunnel and has to close the settings manager's lifecycle, for its own
        // session alone.
        let startReportLock = NSLock()
        var startReported = false
        adapter.start { [weak self] error in
            startReportLock.lock()
            let isStartOutcome = !startReported
            startReported = true
            startReportLock.unlock()
            if let error = error {
                logger.error("startTunnel: adapter.start() failed: \(error.localizedDescription, privacy: .public)")
                if isStartOutcome {
                    self?.tunnelManager.suspend(session: settingsSession)
                }
                completionHandler(error)
            } else {
                completionHandler(nil)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        // Close the settings manager's lifecycle before the OS can start the next tunnel in
        // this process: the apply in flight is retired so its completion or timeout cannot
        // reach that tunnel, and the outgoing engine's last pushes are not applied.
        tunnelManager.suspend()

        // If the start was parked waiting for login (e.g. the user cancelled the auth
        // sheet), release it as cancelled so the system doesn't hang on teardown.
        failPendingStartIfParked(NSError(
            domain: "io.netbird.NetBirdTVNetworkExtension",
            code: 1005,
            userInfo: [NSLocalizedDescriptionKey: "Login cancelled."]
        ))
        adapter?.stop(waitForExit: false)
        if let pathMonitor = self.pathMonitor {
            pathMonitor.cancel()
            self.pathMonitor = nil
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            completionHandler()
        }
    }

    // MARK: - Parked start (device auth)

    /// How long a parked startTunnel waits for the device-auth flow before failing.
    /// Matches the typical device-code lifetime; covers a user walking to a browser.
    private static let parkedStartTimeout: TimeInterval = 5 * 60

    private func parkStartUntilLogin(completionHandler: @escaping (Error?) -> Void) {
        let watchdog = parkedStartQueue.sync { () -> DispatchWorkItem in
            pendingStartWatchdog?.cancel()
            pendingStartGeneration &+= 1
            let generation = pendingStartGeneration
            let previousCompletion = pendingStartCompletion
            pendingStartCompletion = { error in
                previousCompletion?(error)
                completionHandler(error)
            }

            let watchdog = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                let didFail = self.failPendingStartIfParked(NSError(
                    domain: "io.netbird.NetBirdTVNetworkExtension",
                    code: 1001,
                    userInfo: [NSLocalizedDescriptionKey: "Login required."]
                ), expectedGeneration: generation)
                if didFail {
                    logger.error("startTunnel: parked start timed out waiting for login")
                }
            }
            pendingStartWatchdog = watchdog
            return watchdog
        }

        // Keep the watchdog off parkedStartQueue because it atomically claims state
        // through takePendingStart(), which synchronously enters that queue.
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.parkedStartTimeout, execute: watchdog)
    }

    /// Atomically claims the parked start. Only one competing lifecycle or SDK
    /// callback can receive the completion closure.
    private func takePendingStart(expectedGeneration: UInt? = nil) -> ((Error?) -> Void)? {
        parkedStartQueue.sync {
            if let expectedGeneration,
               expectedGeneration != pendingStartGeneration {
                return nil
            }
            pendingStartWatchdog?.cancel()
            pendingStartWatchdog = nil
            let pending = pendingStartCompletion
            pendingStartCompletion = nil
            return pending
        }
    }

    private var hasPendingStart: Bool {
        parkedStartQueue.sync { pendingStartCompletion != nil }
    }

    /// Called when the device-auth login succeeded: the adapter's client now holds the
    /// post-login config (set by NetBirdAdapter.loginAsync), so the tunnel can start.
    private func continuePendingStart() {
        guard let pending = takePendingStart() else { return }

        guard let adapter = adapter else {
            pending(NSError(
                domain: "io.netbird.NetBirdTVNetworkExtension",
                code: 1003,
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize NetBird adapter."]
            ))
            return
        }

        configureLoginRequiredHandler(for: adapter)
        logger.info("startTunnel: login completed, starting engine for parked tunnel")
        adapter.start { error in
            if let error = error {
                logger.error("startTunnel: adapter.start() after login failed: \(error.localizedDescription, privacy: .public)")
            }
            pending(error)
        }
    }

    @discardableResult
    private func failPendingStartIfParked(
        _ error: Error,
        expectedGeneration: UInt? = nil
    ) -> Bool {
        guard let pending = takePendingStart(expectedGeneration: expectedGeneration) else { return false }
        pending(error)
        return true
    }

    private func configureLoginRequiredHandler(for adapter: NetBirdAdapter) {
        adapter.onLoginRequired = { [weak self] in
            logger.error("onLoginRequired: session expired mid-tunnel — tearing down")
            self?.cancelTunnelWithError(NSError(
                domain: "io.netbird.NetBirdTVNetworkExtension",
                code: 1001,
                userInfo: [NSLocalizedDescriptionKey: "Login required."]
            ))
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let completionHandler = completionHandler,
              let string = String(data: messageData, encoding: .utf8) else {
            return
        }

        // Use privacy: .public to see the actual message in Console.app
        logger.info("handleAppMessage: Received message '\(string, privacy: .public)'")

        switch string {
        case "InitializeConfig":
            // Initialize config with default management URL (tvOS only)
            // This must happen in the extension because it has permission to write to App Group
            initializeConfig(completionHandler: completionHandler)
        case "Login":
            // Legacy login (PKCE flow)
            login(completionHandler: completionHandler)
        case "LoginTV":
            // tvOS login with device code flow
            logger.info("handleAppMessage: Processing LoginTV - calling loginTV()")
            loginTV(completionHandler: completionHandler)
        case "IsLoginComplete":
            // Check if login has completed (for tvOS polling)
            checkLoginComplete(completionHandler: completionHandler)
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
        case let s where s.hasPrefix("SetConfig:"):
            // On tvOS, receive config JSON from main app via IPC
            // This bypasses the broken shared UserDefaults
            let configJSON = String(s.dropFirst("SetConfig:".count))
            setConfigFromMainApp(configJSON: configJSON, completionHandler: completionHandler)
        case let s where s.hasPrefix("SetManagementURL:"):
            // Receive management URL separately — the config JSON from Go SDK
            // serializes ManagementURL as a nested object, so regex extraction fails.
            let url = String(s.dropFirst("SetManagementURL:".count))
            logger.info("handleAppMessage: Saving management URL: \(url, privacy: .public)")
            UserDefaults.standard.set(url, forKey: "netbird_management_url_local")
            UserDefaults.standard.synchronize()
            completionHandler("true".data(using: .utf8))
        case "ClearConfig":
            // Clear the extension-local config on logout
            clearLocalConfig(completionHandler: completionHandler)
        default:
            logger.warning("handleAppMessage: Unknown message: \(string)")
            completionHandler(nil)
        }
    }

    func startMonitoringNetworkChanges() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handleNetworkChange(path: path)
        }
        monitor.start(queue: monitorQueue)

        pathMonitor = monitor
    }

    func handleNetworkChange(path: Network.NWPath) {
        guard path.status == .satisfied else {
            logger.info("handleNetworkChange: No network connection.")
            return
        }

        let newNetworkType: NWInterface.InterfaceType? = {
            if path.usesInterfaceType(.wifi) {
                return .wifi
            } else if path.usesInterfaceType(.wiredEthernet) {
                return .wiredEthernet
            } else {
                return nil
            }
        }()

        guard let networkType = newNetworkType else {
            logger.info("handleNetworkChange: Connected to an unsupported network type.")
            return
        }

        if currentNetworkType != networkType {
            logger.info("handleNetworkChange: Network type changed to \(String(describing: networkType)).")
            if currentNetworkType != nil {
                restartClient()
            }
            currentNetworkType = networkType
        } else {
            logger.debug("handleNetworkChange: Network type remains the same: \(String(describing: networkType)).")
        }
    }

    func restartClient() {
        logger.info("restartClient: Restarting client due to network change")
        adapter?.stop { [weak self] in
            self?.adapter?.start { error in
                if let error = error {
                    logger.error("restartClient: Error restarting client: \(error.localizedDescription, privacy: .public)")
                } else {
                    logger.info("restartClient: Client restarted successfully")
                }
            }
        }
    }

    func login(completionHandler: (Data?) -> Void) {
        guard let adapter = adapter else {
            completionHandler(nil)
            return
        }
        logger.info("login: Starting PKCE login flow")
        let urlString = adapter.login()
        let data = urlString.data(using: .utf8)
        completionHandler(data)
    }

    /// Receive config JSON from main app via IPC and save it locally
    /// On tvOS, shared UserDefaults doesn't work between app and extension,
    /// so we use IPC to transfer the config directly
    func setConfigFromMainApp(configJSON: String, completionHandler: ((Data?) -> Void)?) {
        logger.info("setConfigFromMainApp: Received config from main app (\(configJSON.count) chars)")

        // Save to extension-local UserDefaults (not shared App Group)
        UserDefaults.standard.set(configJSON, forKey: "netbird_config_json_local")
        UserDefaults.standard.synchronize()

        // Also try to load into the adapter's client if it exists
        if let adapter = adapter {
            let deviceName = Device.getName()
            let updatedConfig = NetBirdAdapter.updateDeviceNameInConfig(configJSON, newName: deviceName)
            do {
                try adapter.client.setConfigFromJSON(updatedConfig)
                logger.info("setConfigFromMainApp: Loaded config into SDK client successfully")
            } catch {
                logger.error("setConfigFromMainApp: Failed to load config into SDK client: \(error.localizedDescription)")
            }
        } else {
            logger.warning("setConfigFromMainApp: Adapter not initialized, config saved to UserDefaults only")
        }

        let data = "true".data(using: .utf8)
        completionHandler?(data)
    }

    /// Load config from extension-local storage (used on tvOS where shared UserDefaults fails)
    static func loadLocalConfig() -> String? {
        return UserDefaults.standard.string(forKey: "netbird_config_json_local")
    }

    /// Clear extension-local config on logout
    /// Called via IPC from main app when user logs out
    func clearLocalConfig(completionHandler: ((Data?) -> Void)?) {
        logger.info("clearLocalConfig: Clearing extension-local config")

        // Remove from extension-local UserDefaults
        UserDefaults.standard.removeObject(forKey: "netbird_config_json_local")
        UserDefaults.standard.synchronize()

        logger.info("clearLocalConfig: Local config cleared")
        let data = "true".data(using: .utf8)
        completionHandler?(data)
    }

    /// Initialize config with management URL for tvOS
    /// This must be done in the extension because it has permission to write to the App Group container
    func initializeConfig(completionHandler: @escaping (Data?) -> Void) {
        guard let configPath = Preferences.configFile() else {
            logger.error("initializeConfig: App group container unavailable")
            let data = "false".data(using: .utf8)
            completionHandler(data)
            return
        }
        let fileManager = FileManager.default

        // Check if config already exists
        if fileManager.fileExists(atPath: configPath) {
            logger.info("initializeConfig: Config already exists at \(configPath)")
            let data = "true".data(using: .utf8)
            completionHandler(data)
            return
        }

        // On tvOS, try to get management URL from UserDefaults config first
        var managementURL = NetBirdAdapter.defaultManagementURL
        if let storedURL = UserDefaults.standard.string(forKey: "netbird_management_url_local"), !storedURL.isEmpty {
            // Prefer the explicitly saved URL (set via IPC from SetManagementURL:)
            logger.info("initializeConfig: Using explicit management URL: \(storedURL, privacy: .public)")
            managementURL = storedURL
        } else if let configJSON = Preferences.loadConfigFromUserDefaults(),
           let storedURL = NetBirdAdapter.extractManagementURL(from: configJSON) {
            logger.info("initializeConfig: Using management URL from UserDefaults: \(storedURL, privacy: .public)")
            managementURL = storedURL
        } else {
            logger.info("initializeConfig: No config in UserDefaults, using default management URL")
        }

        logger.info("initializeConfig: No config file found, initializing with management URL: \(managementURL, privacy: .public)")

        // Create Auth object with the management URL
        guard let auth = NetBirdSDKNewAuth(configPath, managementURL, MDMPolicyFetcher(), nil) else {
            logger.error("initializeConfig: Failed to create Auth object")
            let data = "false".data(using: .utf8)
            completionHandler(data)
            return
        }

        // Use an SSO listener to save the config
        let listener = ConfigInitSSOListener()
        listener.onResult = { ssoSupported, error in
            if let error = error {
                logger.error("initializeConfig: Error checking SSO - \(error.localizedDescription)")
                let data = "false".data(using: .utf8)
                completionHandler(data)
            } else if let supported = ssoSupported {
                logger.info("initializeConfig: SSO supported = \(supported), config should be saved")
                var configExists = fileManager.fileExists(atPath: configPath)

                // For embedded IdP servers, saveConfigIfSSOSupported reports ssoSupported=false
                // and does not write the config file. Write it manually from the auth object.
                if !configExists {
                    var jsonError: NSError?
                    let configJSON = auth.getConfigJSON(&jsonError)
                    if jsonError == nil, !configJSON.isEmpty {
                        logger.info("initializeConfig: SSO not supported, writing config manually for embedded IdP")
                        do {
                            try configJSON.write(toFile: configPath, atomically: true, encoding: .utf8)
                            configExists = true
                        } catch {
                            logger.error("initializeConfig: Failed to write config manually - \(error.localizedDescription)")
                        }
                    }
                }

                logger.info("initializeConfig: Config exists after save = \(configExists)")
                let data = configExists ? "true".data(using: .utf8) : "false".data(using: .utf8)
                completionHandler(data)
            } else {
                logger.warning("initializeConfig: Unknown result")
                let data = "false".data(using: .utf8)
                completionHandler(data)
            }
        }

        // This will save the config if SSO is supported
        auth.saveConfigIfSSOSupported(listener)
    }

    /// Initialize config synchronously during startTunnel
    /// On tvOS, config is loaded from UserDefaults directly in NetBirdAdapter.init()
    /// This function is kept for compatibility but is mostly a no-op on tvOS.
    private func initializeConfigIfNeeded() {
        // On tvOS, config loading is handled by NetBirdAdapter.init()
        // which reads from UserDefaults and calls setConfigFromJSON()
        // Nothing to do here.
        logger.info("initializeConfigIfNeeded: tvOS - config loading handled by adapter init")
    }

    /// Check if login has completed (for tvOS polling during device auth flow)
    /// Returns diagnostic info: "result|isExecuting|loginRequired|configExists|stateExists|lastResult|lastError"
    func checkLoginComplete(completionHandler: (Data?) -> Void) {
        guard let adapter = adapter else {
            logger.error("checkLoginComplete: Adapter not initialized")
            let diagnostic = LoginDiagnostics(
                isComplete: false,
                isExecuting: false,
                loginRequired: true,
                configExists: false,
                stateExists: false,
                lastResult: "error",
                lastError: "adapter_not_initialized"
            )
            do {
                let data = try PropertyListEncoder().encode(diagnostic)
                completionHandler(data)
            } catch {
                logger.error("checkLoginComplete: Failed to encode error diagnostic - \(error)")
                completionHandler(nil)
            }
            return
        }

        // Check if login is still in progress
        let isExecutingLogin = adapter.isExecutingLogin

        // Note: client.isLoginComplete() only works with the legacy LoginForMobile() method.
        // For the new Auth.Login() with device auth flow, we need to check lastLoginResult instead.
        let sdkLoginComplete = adapter.client.isLoginComplete()

        // While the start is parked (no config yet) a full needsLogin() would run a
        // doomed config-load + Login RPC on every poll tick — use the cached check.
        let loginRequired = hasPendingStart ? adapter.needsLoginCached() : adapter.needsLogin()

        // Also check if config file exists now (written after successful auth)
        let configPath = Preferences.configFile() ?? ""
        let statePath = Preferences.stateFile() ?? ""
        let fileManager = FileManager.default
        let configExists = !configPath.isEmpty && fileManager.fileExists(atPath: configPath)
        let stateExists = !statePath.isEmpty && fileManager.fileExists(atPath: statePath)

        // Get the last login result and error
        let lastResult = adapter.lastLoginResult
        let lastError = adapter.lastLoginError

        logger.info("checkLoginComplete: isExecutingLogin=\(isExecutingLogin), sdkLoginComplete=\(sdkLoginComplete), loginRequired=\(loginRequired), configExists=\(configExists), stateExists=\(stateExists), lastResult=\(lastResult), lastError=\(lastError)")

        // IMPORTANT: client.isLoginComplete() does NOT work with Auth.Login() / loginAsync()
        // because Auth is a separate struct that doesn't have access to Client.loginComplete.
        // Instead, use lastLoginResult which IS set by loginAsync() when auth succeeds.
        let isComplete = (lastResult == "success")

        let diagnostic = LoginDiagnostics(
            isComplete: isComplete,
            isExecuting: isExecutingLogin,
            loginRequired: loginRequired,
            configExists: configExists,
            stateExists: stateExists,
            lastResult: lastResult,
            lastError: lastError,
            configJSON: isComplete
                ? UserDefaults.standard.string(forKey: "netbird_config_json_local")
                : nil
        )

        do {
            let data = try PropertyListEncoder().encode(diagnostic)
            logger.info("checkLoginComplete: returning diagnostic with isComplete=\(isComplete)")
            completionHandler(data)
        } catch {
            logger.error("checkLoginComplete: Failed to encode diagnostic - \(error)")
            completionHandler(nil)
        }
    }

    /// Login with device code flow for tvOS
    /// Returns "url|userCode" format so the app can display both
    /// The app is responsible for starting the VPN after login completes
    func loginTV(completionHandler: @escaping (Data?) -> Void) {
        logger.info("loginTV: Starting device code authentication flow")

        // Log which management URL will be used (from UserDefaults or default)
        if let configJSON = Preferences.loadConfigFromUserDefaults(),
           let storedURL = NetBirdAdapter.extractManagementURL(from: configJSON) {
            logger.info("loginTV: Will use management URL from UserDefaults: \(storedURL, privacy: .public)")
        } else {
            logger.info("loginTV: No config in UserDefaults, will use default management URL: \(NetBirdAdapter.defaultManagementURL, privacy: .public)")
        }

        // Initialize config - mostly a no-op on tvOS since adapter handles it
        initializeConfigIfNeeded()

        // Track if we've already sent the URL to the app
        var urlSentToApp = false
        let urlSentLock = NSLock()

        guard let adapter = adapter else {
            logger.error("loginTV: Adapter not initialized")
            completionHandler(nil)
            return
        }

        logger.info("loginTV: Calling adapter.loginAsync with forceDeviceAuth=true")

        adapter.loginAsync(
            forceDeviceAuth: true,
            onURL: { url, userCode in
                logger.info("loginTV: onURL callback triggered!")
                logger.info("loginTV: Received URL and userCode, sending to app")
                logger.info("loginTV: URL=\(url, privacy: .public), userCode=\(userCode, privacy: .public)")

                urlSentLock.lock()
                urlSentToApp = true
                urlSentLock.unlock()

                let authResponse = DeviceAuthResponse(url: url, userCode: userCode)
                do {
                    let data = try PropertyListEncoder().encode(authResponse)
                    completionHandler(data)
                } catch {
                    logger.error("loginTV: Failed to encode DeviceAuthResponse - \(error)")
                    completionHandler(nil)
                }
            },
            onSuccess: { [weak self] in
                // Login completed - the config is persisted and loaded into the client
                // by NetBirdAdapter.loginAsync's success handler (runs first, same hop).
                logger.info("loginTV: Login completed successfully!")

                // If startTunnel was parked waiting for this login, start the engine now.
                self?.continuePendingStart()
            },
            onError: { [weak self] error in
                // Log with privacy: .public to avoid iOS privacy redaction
                if let nsError = error as NSError? {
                    logger.error("loginTV: Login failed - domain: \(nsError.domain, privacy: .public), code: \(nsError.code, privacy: .public), description: \(nsError.localizedDescription, privacy: .public)")
                    if let underlyingError = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
                        logger.error("loginTV: Underlying error: \(String(describing: underlyingError), privacy: .public)")
                    }
                } else {
                    logger.error("loginTV: Login failed: \(error?.localizedDescription ?? "unknown error", privacy: .public)")
                }

                // Only call completion with nil if we never sent the URL
                // If URL was sent, the error just means the user didn't complete auth yet
                // (e.g., device code expired) - but we already returned control to the app
                urlSentLock.lock()
                let alreadySentUrl = urlSentToApp
                urlSentLock.unlock()

                if !alreadySentUrl {
                    logger.error("loginTV: Error before URL was sent, returning nil to app")
                    // Auth can't proceed (server unreachable, device auth unsupported…);
                    // a parked start would otherwise wait out the full watchdog timeout.
                    self?.failPendingStartIfParked(NSError(
                        domain: "io.netbird.NetBirdTVNetworkExtension",
                        code: 1006,
                        userInfo: [NSLocalizedDescriptionKey: "Login failed: \(error?.localizedDescription ?? "unknown error")"]
                    ))
                    completionHandler(nil)
                } else {
                    logger.warning("loginTV: Error after URL was sent (device code may have expired), app is still polling")
                }
            }
        )
    }

    func getStatus(completionHandler: (Data?) -> Void) {
        guard let adapter = adapter else {
            completionHandler(nil)
            return
        }
        guard let statusDetailsMessage = adapter.client.getStatusDetails() else {
            logger.warning("getStatus: Did not receive status details.")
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
            logger.error("getStatus: Failed to encode status details: \(error.localizedDescription)")
            do {
                let defaultStatus = StatusDetails(ip: "", fqdn: "", managementStatus: clientState, peerInfo: [])
                let data = try PropertyListEncoder().encode(defaultStatus)
                completionHandler(data)
            } catch {
                logger.error("getStatus: Failed to encode default status: \(error.localizedDescription)")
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

                let domains = (0..<(route.domains?.size() ?? 0)).compactMap { domainIndex -> DomainDetails? in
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
                    selected: route.selected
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
            logger.error("getSelectRoutes: Error retrieving or encoding route selection details: \(error.localizedDescription)")
            completionHandler(nil)
        }
    }

    func selectRoute(id: String) {
        guard let adapter = adapter else { return }
        do {
            try adapter.client.selectRoute(id)
            logger.info("selectRoute: Selected route \(id)")
        } catch {
            logger.error("selectRoute: Failed to select route: \(error.localizedDescription)")
        }
    }

    func deselectRoute(id: String) {
        guard let adapter = adapter else { return }
        do {
            try adapter.client.deselectRoute(id)
            logger.info("deselectRoute: Deselected route \(id)")
        } catch {
            logger.error("deselectRoute: Failed to deselect route: \(error.localizedDescription)")
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    override func wake() {
    }
}

func initializeLogging(loglevel: String) {
    let fileManager = FileManager.default

    let groupURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: GlobalConstants.userPreferencesSuiteName)
    let logURL = groupURL?.appendingPathComponent("logfile.log")

    var error: NSError?
    var success = false

    let logMessage = "Starting new log file from TV extension" + "\n"

    guard let logURLValid = logURL else {
        print("Failed to get the log file URL.")
        return
    }

    // Keep the previous session's log instead of discarding it. A tunnel fault
    // that costs connectivity can only be reported once connectivity is back,
    // and the reconnect that restores it used to truncate the very log that
    // described the fault.
    //
    // When the file outgrows the cap, keep the most recent entries rather than
    // emptying it: the tail is what describes a failure, and discarding all of
    // it would reintroduce exactly the problem this fixes, just at the size
    // threshold.
    //
    // The trimmed copy is built beside the original and renamed into place. The
    // app reads this same path to build a debug bundle, and an in-place rewrite
    // would let it observe a half-copied file. A rename is atomic: a reader that
    // already has the file open keeps the old inode and a complete log, and the
    // Go logger below opens the new one by path. Nothing holds the old inode for
    // writing at this point — the previous extension instance is gone and the Go
    // logger has not been initialized yet.
    let maxLogSize: off_t = 10 * 1024 * 1024
    let keepOnOverflow: off_t = 5 * 1024 * 1024

    var info = stat()
    if stat(logURLValid.path, &info) == 0, info.st_size > maxLogSize {
        let tmpURL = logURLValid.appendingPathExtension("trim")
        let src = open(logURLValid.path, O_RDONLY)
        let dst = open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        var trimmed = src >= 0 && dst >= 0

        func writeAll(_ fd: Int32, _ base: UnsafeRawPointer, _ count: Int) -> Bool {
            var done = 0
            while done < count {
                let n = write(fd, base.advanced(by: done), count - done)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                done += n
            }
            return true
        }

        if trimmed {
            let note = "... earlier entries trimmed at the \(maxLogSize / (1024 * 1024)) MB cap\n"
            trimmed = note.withCString { writeAll(dst, $0, strlen($0)) }
        }
        if trimmed {
            var off = info.st_size - keepOnOverflow
            let bufSize = 256 * 1024
            var buf = [UInt8](repeating: 0, count: bufSize)
            while off < info.st_size {
                let got = buf.withUnsafeMutableBytes { pread(src, $0.baseAddress, bufSize, off) }
                if got < 0 {
                    if errno == EINTR { continue }
                    trimmed = false
                    break
                }
                if got == 0 { break }
                if !(buf.withUnsafeBytes { writeAll(dst, $0.baseAddress!, got) }) {
                    trimmed = false
                    break
                }
                off += off_t(got)
            }
        }

        if src >= 0 { close(src) }
        if dst >= 0 {
            // A write error can surface only at fsync or close, so check both:
            // the rename below is what makes this copy authoritative, and it
            // must not promote an incomplete one.
            if fsync(dst) != 0 { trimmed = false }
            if close(dst) != 0 { trimmed = false }
        }

        if trimmed, rename(tmpURL.path, logURLValid.path) == 0 {
            // The original is gone only once the replacement is complete.
        } else {
            print("Failed to trim the log file, errno=\(errno); leaving it untrimmed")
            unlink(tmpURL.path)
        }
    }

    let fd = open(logURLValid.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    if fd >= 0 {
        _ = logMessage.withCString { write(fd, $0, strlen($0)) }
        close(fd)
    } else {
        print("Failed to open the log file for writing, errno=\(errno)")
    }

    if let logPath = logURL?.path {
        success = NetBirdSDKInitializeLog(loglevel, logPath, &error)
    }
    if !success, let actualError = error {
        print("Failed to initialize log: \(actualError.localizedDescription)")
    }
}
