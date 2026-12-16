//
//  TVServerView.swift
//  NetBird
//
//  Change Server screen for tvOS (boards V06, V07).
//
//  Left: what the screen does. Right: the server URL and an optional setup
//  key, then Change / Use NetBird / Cancel. Selecting a field opens the
//  keyboard on this screen (TVKeyboardEntry) instead of a separate one.
//

import SwiftUI
import NetBirdSDK

#if os(tvOS)

struct TVServerView: View {
    @EnvironmentObject var viewModel: ViewModel
    @Binding var isPresented: Bool

    @StateObject private var serverViewModel = ServerViewModel(
        configurationFilePath: Preferences.configFile() ?? "",
        deviceName: Device.getName()
    )

    private let defaultManagementServerUrl = "https://api.netbird.io"

    @State private var managementServerUrl = ""
    @State private var setupKey = ""

    private enum Field: Hashable { case serverUrl, setupKey, change, useNetBird, cancel }

    /// The field being typed into, or nil while the form is shown.
    @State private var typing: Field?
    @FocusState private var focused: Field?

    var body: some View {
        ZStack {
            TVScreenBackground()

            switch typing {
            case .serverUrl:
                TVKeyboardEntry(
                    text: $managementServerUrl,
                    prompt: "https://netbird.example.com",
                    hint: "Type the server address on your iPhone: a notification appears when this field is active.",
                    onDone: { finishTyping(.serverUrl) }
                ) { errors(for: .serverUrl) }
            case .setupKey:
                TVKeyboardEntry(
                    text: $setupKey,
                    prompt: "0EF79C2F-DEE1-419B-BFC8-1BF529332998",
                    hint: "Type or paste the setup key on your iPhone: a notification appears when this field is active.",
                    onDone: { finishTyping(.setupKey) }
                ) { errors(for: .setupKey) }
            default:
                form
            }
        }
        .onAppear {
            DispatchQueue.main.async { focused = .serverUrl }
        }
        .onChange(of: serverViewModel.isOperationSuccessful) { _, newValue in
            if newValue {
                viewModel.showServerChangedInfo = true
                isPresented = false
            }
        }
    }

    // MARK: - Form

    private var form: some View {
        HStack(alignment: .center, spacing: 120) {
            infoColumn
                .frame(maxWidth: .infinity, alignment: .leading)
            formColumn
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 140)
        .padding(.vertical, 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onExitCommand { isPresented = false }
    }

    private var infoColumn: some View {
        VStack(alignment: .leading, spacing: 30) {
            Image("netbird-logo-menu")
                .resizable()
                .scaledToFit()
                .frame(height: 52)

            Text("Change Server")
                .font(.system(size: 57, weight: .bold))
                .foregroundColor(TVPeerPalette.textPrimary)

            Text("Configure the management server for your NetBird connection")
                .font(.system(size: 29))
                .foregroundColor(TVPeerPalette.textChip)
                .lineSpacing(8)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 20) {
                feature("server.rack", "Self-hosted servers supported")
                feature("lock", "Secure WireGuard connection")
                feature("person.2", "SSO authentication preferred")
            }
        }
    }

    private func feature(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 18) {
            Image(systemName: icon)
                .font(.system(size: 26))
                .foregroundColor(TVPeerPalette.connecting)
                .frame(width: 36)
            Text(text)
                .font(.system(size: 29))
                .foregroundColor(TVPeerPalette.textPrimary)
        }
    }

    private var formColumn: some View {
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 10) {
                label("Server URL")
                TVTextFieldButton(text: managementServerUrl, placeholder: defaultManagementServerUrl,
                                  isInvalid: serverViewModel.viewErrors.urlError != nil,
                                  isFocused: focused == .serverUrl) { typing = .serverUrl }
                    .focused($focused, equals: .serverUrl)
                errors(for: .serverUrl)
            }

            VStack(alignment: .leading, spacing: 10) {
                label("Setup Key")
                TVTextFieldButton(text: setupKey, placeholder: "Add this device with a setup key",
                                  isInvalid: serverViewModel.viewErrors.setupKeyError != nil,
                                  isFocused: focused == .setupKey) { typing = .setupKey }
                    .focused($focused, equals: .setupKey)
                errors(for: .setupKey)
            }

            Text("Using setup keys for user devices is not recommended. SSO with MFA provides stronger security.")
                .font(.system(size: 25))
                .foregroundColor(TVPeerPalette.textSecondary)
                .lineSpacing(6)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, -6)

            HStack(spacing: 20) {
                TVDialogButton(title: isBusy ? "Validating..." : "Change",
                               isFocused: focused == .change, isEnabled: !isBusy, action: changeServer)
                    .frame(width: 300)
                    .focused($focused, equals: .change)
                TVDialogButton(title: "Use NetBird", isFocused: focused == .useNetBird,
                               isEnabled: !isBusy, action: useNetBirdServer)
                    .fixedSize()
                    .focused($focused, equals: .useNetBird)
                TVDialogButton(title: "Cancel", isFocused: focused == .cancel) { isPresented = false }
                    .fixedSize()
                    .focused($focused, equals: .cancel)
            }
            .padding(.top, 10)
            .focusSection()
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 25, weight: .semibold))
            .foregroundColor(TVPeerPalette.textSecondary)
    }

    /// Errors that belong to a field, shown under it and on its keyboard screen.
    @ViewBuilder
    private func errors(for field: Field) -> some View {
        let errors = serverViewModel.viewErrors
        VStack(alignment: .leading, spacing: 8) {
            if field == .serverUrl {
                if let error = errors.urlError { errorText(error, TVSettingsPalette.error) }
                if let error = errors.generalError { errorText(error, TVSettingsPalette.error) }
                if let error = errors.ssoNotSupportedError { errorText(error, TVPeerPalette.connecting) }
            } else if let error = errors.setupKeyError {
                errorText(error, TVSettingsPalette.error)
            }
        }
    }

    private func errorText(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 25))
            .foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var isBusy: Bool { !serverViewModel.isUiEnabled }

    private func finishTyping(_ field: Field) {
        typing = nil
        if field == .serverUrl {
            serverViewModel.clearErrorsFor(field: .url)
        } else {
            serverViewModel.clearErrorsFor(field: .setupKey)
        }
        DispatchQueue.main.async { focused = field == .serverUrl ? .setupKey : .change }
    }

    // MARK: - Actions

    private func changeServer() {
        guard !isBusy else { return }
        let trimmedUrl = managementServerUrl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedKey = setupKey.trimmingCharacters(in: .whitespacesAndNewlines)

        // Nothing to do if both empty
        guard !trimmedUrl.isEmpty || !trimmedKey.isEmpty else { return }

        let serverUrl = trimmedUrl.isEmpty ? defaultManagementServerUrl : trimmedUrl
        managementServerUrl = serverUrl

        serverViewModel.clearErrorsFor(field: .all)

        Task {
            await Task.yield()

            if !trimmedKey.isEmpty {
                await serverViewModel.loginWithSetupKey(managementServerUrl: serverUrl, setupKey: trimmedKey)
            } else {
                await serverViewModel.changeManagementServerAddress(managementServerUrl: serverUrl)
            }
        }
    }

    private func useNetBirdServer() {
        guard !isBusy else { return }
        managementServerUrl = defaultManagementServerUrl

        let trimmedKey = setupKey.trimmingCharacters(in: .whitespacesAndNewlines)

        serverViewModel.clearErrorsFor(field: .all)

        Task {
            await Task.yield()

            if trimmedKey.isEmpty {
                await serverViewModel.changeManagementServerAddress(managementServerUrl: defaultManagementServerUrl)
            } else {
                await serverViewModel.loginWithSetupKey(managementServerUrl: defaultManagementServerUrl, setupKey: trimmedKey)
            }
        }
    }
}

struct TVServerView_Previews: PreviewProvider {
    static var previews: some View {
        TVServerView(isPresented: .constant(true))
            .environmentObject(ViewModel())
    }
}

#endif
