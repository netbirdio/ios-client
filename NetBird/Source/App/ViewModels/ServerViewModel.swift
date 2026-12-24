//
//  ServerViewModel.swift
//  NetBird
//
//  Created by Diego Romar on 24/11/25.
//

import Combine
import NetBirdSDK
import Foundation

// MARK: - SDK Listener Implementations

/// Listener for SSO support check
class SSOListenerImpl: NSObject, NetBirdSDKSSOListenerProtocol {
    private let onSuccessHandler: (Bool) -> Void
    private let onErrorHandler: (Error) -> Void

    init(onSuccess: @escaping (Bool) -> Void, onError: @escaping (Error) -> Void) {
        self.onSuccessHandler = onSuccess
        self.onErrorHandler = onError
    }

    func onSuccess(_ ssoSupported: Bool) {
        onSuccessHandler(ssoSupported)
    }

    func onError(_ error: (any Error)?) {
        if let error = error {
            onErrorHandler(error)
        }
    }
}

/// Listener for login operations
class ErrListenerImpl: NSObject, NetBirdSDKErrListenerProtocol {
    private let onSuccessHandler: () -> Void
    private let onErrorHandler: (Error) -> Void

    init(onSuccess: @escaping () -> Void, onError: @escaping (Error) -> Void) {
        self.onSuccessHandler = onSuccess
        self.onErrorHandler = onError
    }

    func onSuccess() {
        onSuccessHandler()
    }

    func onError(_ error: (any Error)?) {
        if let error = error {
            onErrorHandler(error)
        }
    }
}

// MARK: - ServerViewModel

@MainActor
class ServerViewModel : ObservableObject {
    let configurationFilePath: String
    let deviceName: String

    @Published var isOperationSuccessful: Bool = false
    @Published var isUiEnabled: Bool = true

    @Published var viewErrors = ServerViewErrors()
    private var cancellables = Set<AnyCancellable>()

    init(configurationFilePath: String, deviceName: String) {
        self.configurationFilePath = configurationFilePath
        self.deviceName = deviceName

        // Forward viewErrors changes to trigger ServerViewModel's objectWillChange
        // This is to make ServerViewModel react to changes made on ServerViewErrors.
        viewErrors.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    private func isSetupKeyInvalid(setupKey: String) -> Bool {
        if setupKey.isEmpty || setupKey.count != 36 {
            return true
        }

        let uuid = UUID(uuidString: setupKey)

        if uuid == nil {
            return true
        }

        return false
    }

    private func isUrlInvalid(url: String) -> Bool {
        if let url = URL(string: url), url.host != nil {
            return false
        } else {
            return true
        }
    }

    private func handleSdkErrorMessage(errorMessage: String) {
        let reviewUrl = String(localized: "Review the URL:\n\(errorMessage)")
        let reviewSetupKey = String(localized: "Review the setup key:\n\(errorMessage)")

        if errorMessage.localizedCaseInsensitiveContains("dial context: context deadline exceeded") {
            viewErrors.urlError = reviewUrl
        } else if errorMessage.localizedCaseInsensitiveContains("failed while getting management service public key") {
            viewErrors.urlError = reviewUrl
        } else if errorMessage.localizedCaseInsensitiveContains("couldn't add peer: setup key is invalid") {
            viewErrors.setupKeyError = reviewSetupKey
        } else {
            // generic error
            viewErrors.generalError = errorMessage
        }
    }

    private func getAuthenticator(url managementServerUrl: String) async -> NetBirdSDKAuth? {
        let configPath = self.configurationFilePath
        let detachedTask = Task.detached(priority: .background) { () -> (NetBirdSDKAuth?, String?) in
            var error: NSError?
            let authenticator = NetBirdSDKNewAuth(configPath, managementServerUrl, MDMPolicyFetcher(), &error)

            if let error = error {
                print(error.domain, error.code, error.description)
                return (authenticator, error.description)
            }

            return (authenticator, nil)
        }

        let (authenticator, errorMessage) = await detachedTask.value

        if let errorMessage = errorMessage {
            handleSdkErrorMessage(errorMessage: errorMessage)
            return nil
        } else {
            return authenticator
        }
    }

    func changeManagementServerAddress(managementServerUrl: String) async {
        // disable UI here
        isUiEnabled = false
        await Task.yield()

        let isUrlInvalid = isUrlInvalid(url: managementServerUrl)

        if isUrlInvalid {
            viewErrors.urlError = String(localized: "Invalid URL format")
            // error state emitted, enable UI here
            isUiEnabled = true
            return
        }

        guard let authenticator = await getAuthenticator(url: managementServerUrl) else {
            isUiEnabled = true
            return
        }

        // Use continuation to bridge async callback to async/await
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let listener = SSOListenerImpl(
                onSuccess: { [weak self] ssoSupported in
                    Task { @MainActor in
                        if ssoSupported {
                            #if os(tvOS)
                            self?.saveConfigToUserDefaults(authenticator: authenticator)
                            Preferences.saveManagementURL(managementServerUrl)
                            #else
                            // The Go SDK already wrote the management URL into the active
                            // profile's netbird.cfg. Also record it in the connection cache
                            // and shared UserDefaults so the chosen server is available
                            // before the config can be read back.
                            let profileID = ProfileManager.shared.getActiveProfileID()
                            ProfileManager.shared.saveServerURL(managementServerUrl, forID: profileID)
                            Preferences.saveManagementURL(managementServerUrl)
                            #endif
                            self?.isOperationSuccessful = true
                        } else {
                            // On tvOS, embedded IdP servers report ssoSupported=false but still
                            // support device code auth flow. Save the config and proceed — the
                            // actual login flow (loginTV with forceDeviceAuth) will handle auth.
                            #if os(tvOS)
                            self?.saveConfigToUserDefaults(authenticator: authenticator)
                            Preferences.saveManagementURL(managementServerUrl)
                            print("tvOS: ssoSupported=false (embedded IdP), config and management URL saved")
                            self?.isOperationSuccessful = true
                            #else
                            self?.isUiEnabled = true
                            self?.viewErrors.ssoNotSupportedError = String(localized: "SSO isn't available for the provided server, register this device with a setup key")
                            #endif
                        }
                        continuation.resume()
                    }
                },
                onError: { [weak self] error in
                    Task { @MainActor in
                        let errorMessage = error.localizedDescription

                        // On tvOS, file permission errors mean SSO check succeeded but file save failed
                        // We can still proceed by saving to UserDefaults instead
                        #if os(tvOS)
                        if errorMessage.contains("operation not permitted") || errorMessage.contains("permission denied") {
                            print("tvOS: File write failed, saving config to UserDefaults")
                            self?.saveConfigToUserDefaults(authenticator: authenticator)
                            Preferences.saveManagementURL(managementServerUrl)
                            self?.isOperationSuccessful = true
                            continuation.resume()
                            return
                        }
                        #endif

                        self?.isUiEnabled = true
                        self?.handleSdkErrorMessage(errorMessage: errorMessage)
                        continuation.resume()
                    }
                }
            )

            authenticator.saveConfigIfSSOSupported(listener)
        }
    }

    #if os(tvOS)
    /// On tvOS, save the config JSON to UserDefaults since file writes are blocked
    private func saveConfigToUserDefaults(authenticator: NetBirdSDKAuth) {
        var error: NSError?
        let configJSON = authenticator.getConfigJSON(&error)

        if let error = error {
            print("tvOS: Failed to get config JSON: \(error.localizedDescription)")
            return
        }

        if !configJSON.isEmpty {
            if Preferences.saveConfigToUserDefaults(configJSON) {
                print("tvOS: Config saved to UserDefaults successfully")
            } else {
                print("tvOS: Failed to save config to UserDefaults")
            }
        }
    }
    #endif

    func loginWithSetupKey(managementServerUrl: String, setupKey: String) async {
        // disable UI here
        isUiEnabled = false
        await Task.yield()

        let isSetupKeyInvalid = isSetupKeyInvalid(setupKey: setupKey)
        let isUrlInvalid = isUrlInvalid(url: managementServerUrl)

        if isUrlInvalid {
            viewErrors.urlError = String(localized: "Invalid URL format")
        }

        if isSetupKeyInvalid {
            viewErrors.setupKeyError = String(localized: "Invalid setup key format")
        }

        if isSetupKeyInvalid || isUrlInvalid {
            // error states emitted, enable UI here
            isUiEnabled = true
            return
        }

        guard let authenticator = await getAuthenticator(url: managementServerUrl) else {
            isUiEnabled = true
            return
        }

        let deviceName = self.deviceName

        // Use continuation to bridge async callback to async/await
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let listener = ErrListenerImpl(
                onSuccess: { [weak self] in
                    Task { @MainActor in
                        // On tvOS, try to save config to UserDefaults since file writes may have failed
                        #if os(tvOS)
                        self?.saveConfigToUserDefaults(authenticator: authenticator)
                        #endif
                        self?.isOperationSuccessful = true
                        continuation.resume()
                    }
                },
                onError: { [weak self] error in
                    Task { @MainActor in
                        let errorMessage = error.localizedDescription

                        // On tvOS, file permission errors mean login succeeded but file save failed
                        // We can still proceed by saving to UserDefaults instead
                        #if os(tvOS)
                        if errorMessage.contains("operation not permitted") || errorMessage.contains("permission denied") {
                            print("tvOS: File write failed, saving config to UserDefaults")
                            self?.saveConfigToUserDefaults(authenticator: authenticator)
                            self?.isOperationSuccessful = true
                            continuation.resume()
                            return
                        }
                        #endif

                        self?.isUiEnabled = true
                        self?.handleSdkErrorMessage(errorMessage: errorMessage)
                        continuation.resume()
                    }
                }
            )

            authenticator.login(withSetupKeyAndSaveConfig: listener, setupKey: setupKey, deviceName: deviceName)
        }
    }

    func clearErrorsFor(field: Field) {
        switch field {
        case .url:
            viewErrors.urlError = nil
            viewErrors.generalError = nil
            viewErrors.ssoNotSupportedError = nil
        case .setupKey:
            viewErrors.setupKeyError = nil
        case .all:
            clearErrorsFor(field: .url)
            clearErrorsFor(field: .setupKey)
        }
    }
}

enum Field {
    case url
    case setupKey
    case all
}

class ServerViewErrors : ObservableObject {
    @Published var urlError: String?
    @Published var setupKeyError: String?
    @Published var ssoNotSupportedError: String?
    @Published var generalError: String?
}
