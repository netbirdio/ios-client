//
//  AddProfileViewModel.swift
//  NetBird
//

import Foundation

#if os(iOS)

@MainActor
class AddProfileViewModel: ObservableObject {
    @Published var isLoading = false
    @Published var isSuccess = false
    @Published var profileError: String?
    @Published var urlError: String?
    @Published var setupKeyError: String?
    @Published var generalError: String?
    @Published var ssoNotSupportedError: String?

    private let defaultManagementServerUrl = "https://api.netbird.io"

    func create(name: String, serverUrl: String, setupKey: String) {
        clearErrors()

        // 1. Create the profile. The returned profile carries the generated ID,
        //    which we must use for all follow-up operations (it is NOT the name).
        let profile: Profile
        do {
            profile = try ProfileManager.shared.addProfile(name)
        } catch {
            profileError = error.localizedDescription
            return
        }

        // 2. Get config path for the new profile (by ID)
        guard let configPath = ProfileManager.shared.configPath(forID: profile.id) else {
            profileError = String(localized: "Unable to access profile directory")
            try? ProfileManager.shared.removeProfile(id: profile.id)
            return
        }

        // 3. Configure the management server for this profile
        let serverVM = ServerViewModel(configurationFilePath: configPath, deviceName: Device.getName())
        let trimmed = serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        var urlComponents = URLComponents(string: trimmed)
        if let scheme = urlComponents?.scheme { urlComponents?.scheme = scheme.lowercased() }
        if let host = urlComponents?.host { urlComponents?.host = host.lowercased() }
        let trimmedUrl = urlComponents?.string ?? trimmed
        let finalUrl = trimmedUrl.isEmpty ? defaultManagementServerUrl : trimmedUrl
        let key = setupKey.trimmingCharacters(in: .whitespacesAndNewlines)

        isLoading = true

        Task {
            if !key.isEmpty {
                await serverVM.loginWithSetupKey(managementServerUrl: finalUrl, setupKey: key)
            } else {
                await serverVM.changeManagementServerAddress(managementServerUrl: finalUrl)
            }

            isLoading = false

            if serverVM.isOperationSuccessful {
                isSuccess = true
            } else {
                // Surface errors and rollback profile creation
                urlError = serverVM.viewErrors.urlError
                setupKeyError = serverVM.viewErrors.setupKeyError
                generalError = serverVM.viewErrors.generalError
                ssoNotSupportedError = serverVM.viewErrors.ssoNotSupportedError
                try? ProfileManager.shared.removeProfile(id: profile.id)
            }
        }
    }

    func clearErrors() {
        profileError = nil
        urlError = nil
        setupKeyError = nil
        generalError = nil
        ssoNotSupportedError = nil
    }
}

#endif
