//
//  NetBirdAdapter.swift
//  NetBirdiOS
//
//  Created by Pascal Fischer on 08.08.23.
//

import Foundation
import NetworkExtension
import NetBirdSDK
import os

/// Logger for NetBirdAdapter - visible in Console.app
private let adapterLogger = Logger(subsystem: "io.netbird.adapter", category: "NetBirdAdapter")

// URL Opener for Login Flow
class LoginURLOpener: NSObject, NetBirdSDKURLOpenerProtocol {
    var onOpen: ((String, String) -> Void)?
    var onSuccess: (() -> Void)?

    func open(_ url: String?, userCode: String?) {
        guard let url = url else { return }
        onOpen?(url, userCode ?? "")
    }

    func onLoginSuccess() {
        onSuccess?()
    }
}

// Error Listener for Async Operations
class LoginErrListener: NSObject, NetBirdSDKErrListenerProtocol {
    var onErrorCallback: ((Error?) -> Void)?
    var onSuccessCallback: (() -> Void)?

    func onError(_ err: Error?) {
        onErrorCallback?(err)
    }

    func onSuccess() {
        onSuccessCallback?()
    }
}

// SSO Listener for Config Save
class LoginConfigSaveListener: NSObject, NetBirdSDKSSOListenerProtocol {
    var onResult: ((Bool?, Error?) -> Void)?

    func onSuccess(_ ssoSupported: Bool) {
        onResult?(ssoSupported, nil)
    }

    func onError(_ error: Error?) {
        onResult?(nil, error)
    }
}

public class NetBirdAdapter {

    #if os(tvOS)
    /// Default management URL for tvOS (public NetBird server)
    static let defaultManagementURL = "https://api.netbird.io"
    #endif

    /// Packet tunnel provider.
    private weak var packetTunnelProvider: PacketTunnelProvider?

    private weak var tunnelManager: PacketTunnelProviderSettingsManager?

    public let client : NetBirdSDKClient
    private let networkChangeListener : NetworkChangeListener
    private let dnsManager: DNSManager

    public var isExecutingLogin = false

    /// Tracks the result of the last login attempt for debugging
    public var lastLoginResult: String = "none"
    public var lastLoginError: String = ""

    /// Stores the login URL opener for the duration of the login flow
    private var loginURLOpener: LoginURLOpener?
    /// Stores the error listener for the duration of the login flow
    private var loginErrListener: LoginErrListener?

    private let stateLock = NSLock()
    private var _clientState: ClientState = .disconnected

    var clientState: ClientState {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _clientState }
        set { stateLock.lock(); defer { stateLock.unlock() }; _clientState = newValue }
    }

    private let isRestartingLock = NSLock()
    private var _isRestarting: Bool = false

    /// Flag indicating the client is restarting (e.g., due to network type change).
    /// When true, intermediate state changes (connecting/disconnecting) are suppressed
    /// to prevent UI animation state machine from getting confused.
    var isRestarting: Bool {
        get { isRestartingLock.lock(); defer { isRestartingLock.unlock() }; return _isRestarting }
        set { isRestartingLock.lock(); defer { isRestartingLock.unlock() }; _isRestarting = newValue }
    }

    private let networkUnavailableLock = NSLock()
    private var _isNetworkUnavailable: Bool = false

    /// Flag indicating network is currently unavailable.
    /// When true, onDisconnected() callbacks are suppressed to keep the tunnel alive
    /// and ready to reconnect when network returns.
    var isNetworkUnavailable: Bool {
        get { networkUnavailableLock.lock(); defer { networkUnavailableLock.unlock() }; return _isNetworkUnavailable }
        set { networkUnavailableLock.lock(); defer { networkUnavailableLock.unlock() }; _isNetworkUnavailable = newValue }
    }

    /// Called when the SDK disconnects due to an expired or invalid auth token (the last
    /// management error was PermissionDenied/InvalidArgument). Set by PacketTunnelProvider
    /// to tear the tunnel down so traffic returns to the physical interface, and to
    /// trigger flag + notification from the extension.
    var onLoginRequired: (() -> Void)?

    private let stopQueue = DispatchQueue(label: "io.netbird.adapter.stop")

    /// Tunnel device file descriptor.
    /// On iOS: searches for the utun control socket file descriptor by iterating through
    /// file descriptors and matching against the Apple utun control interface.
    /// On tvOS: uses manually defined structures since the SDK doesn't expose them.
    public var tunnelFileDescriptor: Int32? {
        #if os(iOS)
        var ctlInfo = ctl_info()
        withUnsafeMutablePointer(to: &ctlInfo.ctl_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) {
                _ = strcpy($0, "com.apple.net.utun_control")
            }
        }
        for fd: Int32 in 0...1024 {
            var addr = sockaddr_ctl()
            var ret: Int32 = -1
            var len = socklen_t(MemoryLayout.size(ofValue: addr))
            withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    ret = getpeername(fd, $0, &len)
                }
            }
            if ret != 0 || addr.sc_family != AF_SYSTEM {
                continue
            }
            if ctlInfo.ctl_id == 0 {
                ret = ioctl(fd, CTLIOCGINFO, &ctlInfo)
                if ret != 0 {
                    continue
                }
            }
            if addr.sc_id == ctlInfo.ctl_id {
                adapterLogger.info("tunnelFileDescriptor: Found utun FD = \(fd)")
                return fd
            }
        }
        adapterLogger.warning("tunnelFileDescriptor: Could not find utun file descriptor")
        return nil
        #elseif os(tvOS)
        // tvOS SDK doesn't expose ctl_info, sockaddr_ctl, CTLIOCGINFO in headers
        // but the kernel structures exist at runtime. Use raw syscalls.
        return findTunnelFileDescriptorTvOS()
        #else
        return nil
        #endif
    }

    #if os(tvOS)
    /// Find the tunnel file descriptor on tvOS using raw syscalls.
    /// The tvOS SDK doesn't expose ctl_info/sockaddr_ctl in headers, but they exist at runtime.
    private func findTunnelFileDescriptorTvOS() -> Int32? {
        // Constants from sys/kern_control.h (not in tvOS SDK but exist in kernel)
        let AF_SYSTEM: UInt8 = 32
        // Note: AF_SYS_CONTROL, SYSPROTO_CONTROL, UTUN_OPT_IFNAME are documented here
        // but used as literals (2) in getsockopt calls below for clarity
        // CTLIOCGINFO = _IOWR('N', 3, struct ctl_info) = 0xC0644E03
        let CTLIOCGINFO: UInt = 0xC0644E03

        // Structure sizes and offsets based on Darwin kernel headers
        // struct ctl_info { u_int32_t ctl_id; char ctl_name[96]; }
        let ctlInfoSize = 100  // 4 + 96 bytes
        // struct sockaddr_ctl { u_char sc_len; u_char sc_family; u_int16_t ss_sysaddr; u_int32_t sc_id; u_int32_t sc_unit; u_int32_t sc_reserved[5]; }
        let sockaddrCtlSize = 32

        // Allocate ctl_info structure
        let ctlInfo = UnsafeMutableRawPointer.allocate(byteCount: ctlInfoSize, alignment: 4)
        defer { ctlInfo.deallocate() }
        memset(ctlInfo, 0, ctlInfoSize)

        // Set ctl_name to "com.apple.net.utun_control" at offset 4
        let ctlName = "com.apple.net.utun_control"
        _ = ctlName.withCString { cstr in
            memcpy(ctlInfo.advanced(by: 4), cstr, strlen(cstr) + 1)
        }

        // Allocate sockaddr_ctl structure
        let sockaddrCtl = UnsafeMutableRawPointer.allocate(byteCount: sockaddrCtlSize, alignment: 4)
        defer { sockaddrCtl.deallocate() }

        var ctlIdFound: UInt32 = 0

        for fd: Int32 in 0...1024 {
            memset(sockaddrCtl, 0, sockaddrCtlSize)
            var len = socklen_t(sockaddrCtlSize)

            // Call getpeername to get the socket address
            let ret = getpeername(fd, sockaddrCtl.assumingMemoryBound(to: sockaddr.self), &len)
            if ret != 0 {
                continue
            }

            // Check sc_family at offset 1 (sc_len is at 0)
            let scFamily = sockaddrCtl.load(fromByteOffset: 1, as: UInt8.self)
            if scFamily != AF_SYSTEM {
                continue
            }

            // Log AF_SYSTEM sockets found
            let scLen = sockaddrCtl.load(fromByteOffset: 0, as: UInt8.self)
            let ssSysaddr = sockaddrCtl.load(fromByteOffset: 2, as: UInt16.self)
            let scIdVal = sockaddrCtl.load(fromByteOffset: 4, as: UInt32.self)
            let scUnit = sockaddrCtl.load(fromByteOffset: 8, as: UInt32.self)
            adapterLogger.info("findTunnelFileDescriptorTvOS: fd=\(fd) is AF_SYSTEM socket: len=\(scLen) sysaddr=\(ssSysaddr) sc_id=\(scIdVal) sc_unit=\(scUnit)")

            // Get ctl_id if we don't have it yet
            if ctlIdFound == 0 {
                let ioctlRet = ioctl(fd, CTLIOCGINFO, ctlInfo)
                if ioctlRet == 0 {
                    // ctl_id is at offset 0
                    ctlIdFound = ctlInfo.load(fromByteOffset: 0, as: UInt32.self)
                    adapterLogger.info("findTunnelFileDescriptorTvOS: Got ctl_id = \(ctlIdFound) from fd \(fd)")
                }
            }

            if ctlIdFound == 0 {
                continue
            }

            // Check sc_id at offset 4 (after sc_len[1], sc_family[1], ss_sysaddr[2])
            let scId = sockaddrCtl.load(fromByteOffset: 4, as: UInt32.self)
            if scId == ctlIdFound {
                adapterLogger.info("findTunnelFileDescriptorTvOS: Found utun FD = \(fd)")
                return fd
            }
        }

        adapterLogger.warning("findTunnelFileDescriptorTvOS: Could not find utun file descriptor")
        return nil
    }
    #endif
    
    // MARK: - Initialization

    /// Designated initializer.
    /// - Parameter packetTunnelProvider: an instance of `NEPacketTunnelProvider`. Internally stored
    ///   as a weak reference.
    /// - Returns: nil if the NetBird SDK client could not be initialized.
    /// The config path this adapter was initialized with (iOS only).
    /// Used to detect profile switches and force adapter reinitialization.
    private(set) var initializedConfigPath: String?

    init?(with tunnelManager: PacketTunnelProviderSettingsManager, configPath: String? = nil, statePath: String? = nil) {
        self.tunnelManager = tunnelManager
        self.networkChangeListener = NetworkChangeListener(with: tunnelManager)
        self.dnsManager = DNSManager(with: tunnelManager)

        let deviceName = Device.getName()
        let osVersion = Device.getOsVersion()
        let osName = Device.getOsName()

        #if os(tvOS)
        // On tvOS, the filesystem is blocked for the App Group container.
        // Create the client with an empty config path and load config from local storage instead.
        // State path must be writable: the Go state manager persists next to it and fails
        // with EPERM if it is empty or read-only. Log path stays empty here; engine logging
        // is wired in a follow-up PR.
        guard let statePath = Preferences.stateFile(), !statePath.isEmpty else {
            adapterLogger.error("init: tvOS - writable state path is unavailable")
            return nil
        }
        guard let client = NetBirdSDKNewClient("", statePath, Preferences.cacheDirectory(), "", deviceName, osVersion, osName, self.networkChangeListener, self.dnsManager) else {
            adapterLogger.error("init: tvOS - Failed to create NetBird SDK client")
            return nil
        }
        self.client = client
        registerMDMPolicyFetcher()

        // Load config from extension-local storage (set via IPC from main app)
        // Note: Shared App Group UserDefaults does NOT work on tvOS between app and extension
        // due to sandbox restrictions. Config must be transferred via IPC.
        let configJSON: String? = UserDefaults.standard.string(forKey: "netbird_config_json_local")

        if let configJSON = configJSON {
            let updatedConfig = Self.updateDeviceNameInConfig(configJSON, newName: deviceName)
            do {
                try self.client.setConfigFromJSON(updatedConfig)
                adapterLogger.info("init: tvOS - loaded config successfully")
            } catch {
                adapterLogger.error("init: tvOS - failed to load config: \(error.localizedDescription)")
            }
        } else {
            adapterLogger.info("init: tvOS - no config found, client initialized without config")
        }
        #else
        let resolvedConfigPath = configPath ?? Preferences.configFile()
        let resolvedStatePath = statePath ?? Preferences.stateFile()
        guard let resolvedConfigPath = resolvedConfigPath, let resolvedStatePath = resolvedStatePath else {
            adapterLogger.error("init: App group container unavailable - check entitlements")
            return nil
        }
        let logPath = AppLogger.getGoLogFileURL()?.path ?? ""
        guard let client = NetBirdSDKNewClient(resolvedConfigPath, resolvedStatePath, Preferences.cacheDirectory(), logPath, deviceName, osVersion, osName, self.networkChangeListener, self.dnsManager) else {
            adapterLogger.error("init: Failed to create NetBird SDK client with configPath=\(resolvedConfigPath), statePath=\(resolvedStatePath)")
            return nil
        }
        self.client = client
        registerMDMPolicyFetcher()
        self.initializedConfigPath = resolvedConfigPath
        #endif
    }
    
    /// Returns the tunnel device interface name, or nil on error.
    /// - Returns: String.
    public var interfaceName: String? {
        guard let tunnelFileDescriptor = self.tunnelFileDescriptor else { return nil }

        var buffer = [UInt8](repeating: 0, count: Int(IFNAMSIZ))

        return buffer.withUnsafeMutableBufferPointer { mutableBufferPointer in
            guard let baseAddress = mutableBufferPointer.baseAddress else { return nil }

            var ifnameSize = socklen_t(IFNAMSIZ)
            let result = getsockopt(
                tunnelFileDescriptor,
                2 /* SYSPROTO_CONTROL */,
                2 /* UTUN_OPT_IFNAME */,
                baseAddress,
                &ifnameSize)

            if result == 0 {
                return String(cString: baseAddress)
            } else {
                return nil
            }
        }
    }
    
    public func start(completionHandler: @escaping (Error?) -> Void) {
        start(onConnectionChanged: nil, completionHandler: completionHandler)
    }

    func start(onConnectionChanged: ((ClientState) -> Void)?, completionHandler: @escaping (Error?) -> Void) {
        DispatchQueue.global().async {
            do {
                guard let fd = self.tunnelFileDescriptor, fd > 0 else {
                    adapterLogger.error("start: Invalid tunnel file descriptor (nil or 0) - cannot start VPN")
                    completionHandler(NSError(
                        domain: "io.netbird.NetbirdNetworkExtension",
                        code: 1004,
                        userInfo: [NSLocalizedDescriptionKey: "Invalid tunnel file descriptor. The VPN tunnel may not be properly configured."]
                    ))
                    return
                }
                let ifName = self.interfaceName ?? "unknown"

                let connectionListener = ConnectionListener(adapter: self, onConnectionChanged: onConnectionChanged, completionHandler: completionHandler)
                self.client.setConnectionListener(connectionListener)

                let envList = UserDefaults(suiteName: GlobalConstants.userPreferencesSuiteName).flatMap {
                    EnvVarPackager.getEnvironmentVariables(defaults: $0)
                }

                let dnsList = SystemDNSResolver.getSystemDNSServers()
                try self.client.run(fd, interfaceName: ifName, dns: dnsList, envList: envList)
            } catch {
                completionHandler(NSError(
                    domain: "io.netbird.NetbirdNetworkExtension",
                    code: 1001,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Netbird client startup failed: \(error.localizedDescription)",
                        NSUnderlyingErrorKey: error
                    ]
                ))
            }
        }
    }
    
    public func needsLogin() -> Bool {
        return self.client.isLoginRequired()
    }

    /// Network-free login check backed by the SDK's in-memory status recorder.
    /// Reflects whether the LAST management error was an auth failure. Safe to call
    /// during teardown (onDisconnected) where a blocking network call must be avoided.
    public func needsLoginCached() -> Bool {
        return self.client.isLoginRequiredCached()
    }

    /// Re-read system DNS and push them to the Go DNS server.
    /// Call this when the network path changes (e.g. WiFi ↔ cellular).
    public func refreshHostDNS() {
        let dnsList = SystemDNSResolver.getSystemDNSServers()
        do {
            try self.client.onUpdatedHostDNS(dnsList)
            adapterLogger.info("refreshHostDNS: updated host DNS servers")
        } catch {
            adapterLogger.error("refreshHostDNS: failed to update host DNS - \(error.localizedDescription)")
        }
    }

    /// Legacy synchronous login - returns URL string directly
    /// Used by iOS which opens Safari
    public func login() -> String {
        self.isExecutingLogin = true
        return self.client.loginForMobile()
    }

    /// New async login with device flow support
    /// - Parameters:
    ///   - forceDeviceAuth: If true, forces device code flow (for tvOS/Apple TV)
    ///   - onURL: Called when the auth URL is ready (includes user code for device flow)
    ///   - onSuccess: Called when login completes successfully
    ///   - onError: Called if login fails
    public func loginAsync(
        forceDeviceAuth: Bool,
        onURL: @escaping (String, String) -> Void,
        onSuccess: @escaping () -> Void,
        onError: @escaping (Error?) -> Void
    ) {
        self.isExecutingLogin = true

        // Track completion to prevent duplicate callbacks
        var completionCalled = false
        let completionLock = NSLock()

        // Keep a reference to the auth object so we can save config after login
        var authRef: NetBirdSDKAuth?

        let handleSuccess: () -> Void = { [weak self] in
            completionLock.lock()
            guard !completionCalled else {
                completionLock.unlock()
                return
            }
            completionCalled = true
            completionLock.unlock()

            // After successful login, save the config to persist credentials
            if let auth = authRef {
                var getConfigError: NSError?
                var configJSON = auth.getConfigJSON(&getConfigError)
                if getConfigError == nil && !configJSON.isEmpty {
                    #if os(tvOS)
                    let correctDeviceName = Device.getName()
                    configJSON = Self.updateDeviceNameInConfig(configJSON, newName: correctDeviceName)

                    // Persist where adapter.init reads it: extension-local
                    // standard UserDefaults (App Group storage is not shared
                    // between app and extension on tvOS).
                    UserDefaults.standard.set(configJSON, forKey: "netbird_config_json_local")
                    UserDefaults.standard.synchronize()

                    // Load the fresh config into the already-running client so a
                    // parked startTunnel can proceed with adapter.start().
                    do {
                        try self?.client.setConfigFromJSON(configJSON)
                        adapterLogger.info("loginAsync: tvOS - loaded post-login config into client")
                    } catch {
                        adapterLogger.error("loginAsync: tvOS - failed to load post-login config: \(error.localizedDescription)")
                    }
                    #endif

                    _ = Preferences.saveConfigToUserDefaults(configJSON)
                }

                // Also try the file-based save (may fail on tvOS but works on iOS)
                let saveListener = LoginConfigSaveListener()
                auth.saveConfigIfSSOSupported(saveListener)
            }

            self?.lastLoginResult = "success"
            self?.lastLoginError = ""
            self?.isExecutingLogin = false
            self?.loginURLOpener = nil
            self?.loginErrListener = nil
            authRef = nil
            onSuccess()
        }

        let handleError: (Error?) -> Void = { [weak self] error in
            completionLock.lock()
            guard !completionCalled else {
                completionLock.unlock()
                return
            }
            completionCalled = true
            completionLock.unlock()

            self?.lastLoginResult = "error"
            self?.lastLoginError = error?.localizedDescription ?? "unknown"
            self?.isExecutingLogin = false
            self?.loginURLOpener = nil
            self?.loginErrListener = nil
            onError(error)
        }

        // Create URL opener
        let urlOpener = LoginURLOpener()
        urlOpener.onOpen = { url, userCode in
            DispatchQueue.main.async {
                onURL(url, userCode)
            }
        }
        urlOpener.onSuccess = {
            DispatchQueue.main.async {
                handleSuccess()
            }
        }

        // Create error listener
        let errListener = LoginErrListener()
        errListener.onSuccessCallback = {
            DispatchQueue.main.async {
                handleSuccess()
            }
        }
        errListener.onErrorCallback = { error in
            DispatchQueue.main.async {
                handleError(error)
            }
        }

        // Keep strong references during login
        self.loginURLOpener = urlOpener
        self.loginErrListener = errListener

        // Use default management URL for tvOS, empty for iOS (which handles it via ServerView)
        #if os(tvOS)
        // On tvOS, config is stored in extension-local UserDefaults (transferred via IPC from main app).
        // Note: Shared App Group UserDefaults does NOT work on tvOS due to sandbox restrictions.
        var managementURL = Self.defaultManagementURL

        // First, try the explicitly saved management URL (most reliable — set via IPC).
        // The config JSON from Go SDK serializes ManagementURL as a nested object,
        // so regex extraction from config JSON is unreliable.
        if let storedURL = UserDefaults.standard.string(forKey: "netbird_management_url_local"), !storedURL.isEmpty {
            adapterLogger.info("loginAsync: Using explicit management URL: \(storedURL, privacy: .public)")
            managementURL = storedURL
        } else if let configJSON = UserDefaults.standard.string(forKey: "netbird_config_json_local"),
                  let extractedURL = Self.extractManagementURL(from: configJSON) {
            // Fallback: try regex extraction from config JSON
            adapterLogger.info("loginAsync: Using management URL from config JSON: \(extractedURL, privacy: .public)")
            managementURL = extractedURL
        } else {
            adapterLogger.warning("loginAsync: No management URL found, using default: \(managementURL, privacy: .public)")
        }
        #else
        let managementURL = ""
        #endif

        // Get Auth object and call login
        #if os(tvOS)
        // On tvOS, config is stored in UserDefaults (not files) due to sandbox restrictions.
        // Pass empty path - the SDK will use setConfigFromJSON() instead.
        let configPath = ""
        #else
        guard let configPath = Preferences.configFile() else {
            handleError(NSError(domain: "io.netbird", code: 1003, userInfo: [NSLocalizedDescriptionKey: "App group container unavailable"]))
            return
        }
        #endif
        if let auth = NetBirdSDKNewAuth(configPath, managementURL, MDMPolicyFetcher(), nil) {
            authRef = auth

            // Always pass the device name so the peer registers under the user's
            // device name (UIDevice.current.name on iOS, the generated apple-tv-* name
            // on tvOS) instead of the plain login() path's empty-name hostname fallback.
            let deviceName = Device.getName()
            auth.login(withDeviceName: errListener, urlOpener: urlOpener, forceDeviceAuth: forceDeviceAuth, deviceName: deviceName)
        } else {
            handleError(NSError(domain: "io.netbird", code: 1002, userInfo: [NSLocalizedDescriptionKey: "Failed to create Auth object"]))
        }
    }

    /// Permanently detach the listeners the Go engine holds for this adapter's client so
    /// that any late callback fired while the old client spins down becomes a no-op instead
    /// of dereferencing a torn-down tunnel manager/provider (EXC_BAD_ACCESS / 0x28).
    /// Call this when the adapter is being DISCARDED (profile switch / replacement) — not
    /// on a plain stop()/restart, where the same adapter is reused and must keep delivering
    /// route/DNS callbacks afterwards. Safe to call multiple times.
    func invalidateListeners() {
        self.networkChangeListener.invalidate()
        self.dnsManager.invalidate()
    }

    /// Stops the Go client. With `waitForExit` the Go side blocks until its run loop has
    /// exited, so a start issued afterwards cannot overlap the outgoing run. A completion
    /// handler moves that wait onto the adapter's stop queue and runs once the wait is
    /// over. Pass `waitForExit: false` where the caller is on a deadline, such as stopTunnel.
    public func stop(waitForExit: Bool = true, completionHandler: (() -> Void)? = nil) {
        guard waitForExit else {
            client.stopWithoutWait()
            completionHandler?()
            return
        }

        guard let completionHandler = completionHandler else {
            stopQueue.sync { self.client.stop() }
            return
        }

        stopQueue.async { [client] in
            client.stop()
            completionHandler()
        }
    }

    // MARK: - Config Helpers

    /// Extract the management URL from a config JSON string
    /// Returns nil if not found or empty
    static func extractManagementURL(from configJSON: String) -> String? {
        // Look for "ManagementURL":"..." pattern
        let pattern = "\"ManagementURL\"\\s*:\\s*\"([^\"]*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: configJSON, options: [], range: NSRange(configJSON.startIndex..., in: configJSON)),
              let urlRange = Range(match.range(at: 1), in: configJSON) else {
            return nil
        }
        let url = String(configJSON[urlRange])
        return url.isEmpty ? nil : url
    }

    /// Update the device name in a config JSON string
    /// Registers the policy fetcher on the Client at creation - the only
    /// object whose Run() enforces the policy.
    ///
    /// Doing it here rather than in a caller covers every process and every
    /// recreation: a profile switch builds a fresh Client, and the tvOS
    /// extension had no registration site at all, so its engine ran
    /// unmanaged. It also creates the change detector hasMDMPolicyChanged()
    /// relies on.
    private func registerMDMPolicyFetcher() {
        client.setMDMPolicyFetcher(MDMPolicyFetcher())
    }

    static func updateDeviceNameInConfig(_ configJSON: String, newName: String) -> String {
        // Escape special characters for JSON string
        let escapedName = newName
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")

        let pattern = "\"DeviceName\"\\s*:\\s*\"[^\"]*\""
        let replacement = "\"DeviceName\":\"\(escapedName)\""

        if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
            let range = NSRange(configJSON.startIndex..., in: configJSON)
            return regex.stringByReplacingMatches(in: configJSON, options: [], range: range, withTemplate: replacement)
        }

        return configJSON
    }
}
