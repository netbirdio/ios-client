//
//  TVSettingsView.swift
//  NetBird
//
//  Settings tab for Apple TV (boards Q01–Q12).
//
//  The right column lists the settings; the left column explains the one in
//  focus. Security, Network, Troubleshoot and About open as pages inside the
//  tab and Back returns to the list, so the remote never leaves the tab.
//

import SwiftUI
import UIKit
import CoreImage.CIFilterBuiltins
import NetBirdSDK

#if os(tvOS)

// MARK: - Model

/// The pages of the Settings tab.
enum TVSettingsPage: String {
    case root, security, network, troubleshoot, about

    var title: String {
        switch self {
        case .root: return "Settings"
        case .security: return "Security"
        case .network: return "Network"
        case .troubleshoot: return "Troubleshoot"
        case .about: return "About"
        }
    }
}

/// Every row the Settings tab can show.
enum TVSettingsItem: String, Hashable {
    case connectOnDemand, server, security, network, troubleshoot, about
    case rosenpass, rosenpassPermissive, preSharedKey
    case disableIPv6, forceRelay
    case traceLogging, remoteDebugBundles
    case documentation, version

    var title: String {
        switch self {
        case .connectOnDemand: return "Connect On Demand"
        case .server: return "Server"
        case .security: return "Security"
        case .network: return "Network"
        case .troubleshoot: return "Troubleshoot"
        case .about: return "About"
        case .rosenpass: return "Rosenpass"
        case .rosenpassPermissive: return "Rosenpass Permissive"
        case .preSharedKey: return "Pre-Shared Key"
        case .disableIPv6: return "Disable IPv6"
        case .forceRelay: return "Force Relay"
        case .traceLogging: return "Trace Logging"
        case .remoteDebugBundles: return "Remote Debug Bundles"
        case .documentation: return "Documentation"
        case .version: return "Version"
        }
    }

    var icon: String {
        switch self {
        case .connectOnDemand: return "wifi"
        case .server, .forceRelay: return "server.rack"
        case .security, .rosenpass: return "checkmark.shield"
        case .rosenpassPermissive: return "shield"
        case .preSharedKey: return "key"
        case .network, .disableIPv6: return "globe"
        case .troubleshoot, .traceLogging: return "ladybug"
        case .remoteDebugBundles: return "doc.zipper"
        case .about, .version: return "info.circle"
        case .documentation: return "doc.text"
        }
    }

    var description: String {
        switch self {
        case .connectOnDemand: return "Reconnect automatically after a reboot or a network change."
        case .server: return "The NetBird server this Apple TV uses. Select to switch to another server."
        case .security: return "Rosenpass and the pre-shared key that protect this Apple TV's connections."
        case .network: return "IPv6 on the tunnel and how traffic reaches your peers."
        case .troubleshoot: return "Tools to turn on when NetBird support asks for them."
        case .about: return "The NetBird version on this Apple TV and a link to the docs."
        case .rosenpass: return "Deprecated: may be removed in a future release. Post-quantum encryption on top of WireGuard; changing it needs a reconnect."
        case .rosenpassPermissive: return "Keep connecting to peers that don't use Rosenpass."
        case .preSharedKey: return "A 32-byte base64 key. This Apple TV only talks to peers that use the same key."
        case .disableIPv6: return "Turn off IPv6 addresses on the NetBird tunnel."
        case .forceRelay: return "Send all traffic through relay servers instead of direct P2P connections."
        case .traceLogging: return "Write detailed logs. Turn on only while support asks for them."
        case .remoteDebugBundles: return "Let your administrator request a debug bundle from this device."
        case .documentation: return "Shows a QR code that opens docs.netbird.io on your phone."
        case .version: return "The NetBird app and core versions on this Apple TV."
        }
    }
}

/// What a row shows on its right side.
struct TVSettingsRowState {
    var value: String = ""
    var hasChevron = false
    /// Locked by MDM: shows a lock and "Managed", Select does nothing.
    var managed = false
    /// Not available right now (e.g. Permissive while Rosenpass is off).
    var unavailable = false
}

enum TVSettingsPalette {
    static let iconTile = Color(red: 0x2A / 255, green: 0x2E / 255, blue: 0x33 / 255)       // #2A2E33
    static let iconTileFocused = TVPeerPalette.connecting.opacity(0.16)
    static let valueOnFocus = Color(red: 0x5A / 255, green: 0x60 / 255, blue: 0x68 / 255)   // #5A6068
    static let error = Color(red: 0xFF / 255, green: 0x7B / 255, blue: 0x72 / 255)          // #FF7B72
    static let scrim = Color(red: 0x0A / 255, green: 0x0B / 255, blue: 0x0D / 255)          // #0A0B0D
}

// MARK: - Settings tab

struct TVSettingsView: View {
    @EnvironmentObject var viewModel: ViewModel

    @State private var page: TVSettingsPage = .root
    /// The row the left column describes. Follows the focus and stays put
    /// while the focus is in the tab bar.
    @State private var shownItem: TVSettingsItem = .connectOnDemand
    @FocusState private var focusedItem: TVSettingsItem?

    @State private var showPreSharedKeyEditor = false
    @State private var showDocs = false
    @State private var serverHost = ""

    var body: some View {
        ZStack {
            TVScreenBackground()

            if showPreSharedKeyEditor {
                TVPreSharedKeyEditor(viewModel: viewModel) {
                    showPreSharedKeyEditor = false
                    focus(.preSharedKey)
                }
            } else {
                HStack(spacing: 90) {
                    TVSettingsInfoPanel(item: shownItem, managed: rowState(shownItem).managed)
                        .frame(maxWidth: .infinity)
                    listColumn
                        .frame(width: 900)
                }
                .padding(.horizontal, 90)
                .padding(.bottom, 40)
                // Rows behind a dialog must not take the focus.
                .disabled(dialogShown)
            }

            dialogs
        }
        .onExitCommand(perform: exitAction)
        // Only a starting point: assigning the focus on appear would pull it out of
        // the tab bar while the user is just moving across the tabs.
        .defaultFocus($focusedItem, shownItem)
        .onChange(of: focusedItem) { _, item in
            if let item { shownItem = item }
        }
        .onAppear {
            viewModel.refreshMDMRestrictions()
            // Load settings from storage to sync UI with actual values
            viewModel.loadRosenpassSettings()
            viewModel.loadPreSharedKey()
            viewModel.loadIPv6Settings()
            viewModel.loadRemoteJobsSettings()
            serverHost = Self.currentServerHost()
            showInitialState()
        }
        // Change Server is a cover over this screen, so onAppear doesn't run again.
        .onChange(of: viewModel.navigateToServerView) { _, isOpen in
            if !isOpen { serverHost = Self.currentServerHost() }
        }
    }

    // MARK: Dialogs

    @ViewBuilder
    private var dialogs: some View {
        if viewModel.showChangeServerAlert {
            TVDialog(
                title: "Change Server?",
                message: "This will disconnect from the current server and erase local configuration.",
                buttons: [
                    .init(title: "Confirm") {
                        viewModel.showChangeServerAlert = false
                        // Disarm On Demand before the disconnect and the config wipe: an
                        // armed rule would have the system restart a tunnel that can no
                        // longer log in.
                        viewModel.resetForServerChange {
                            viewModel.navigateToServerView = true
                        }
                    },
                    .init(title: "Cancel") { viewModel.showChangeServerAlert = false },
                ],
                defaultButton: 1,
                onCancel: { viewModel.showChangeServerAlert = false }
            )
        }

        if viewModel.showRosenpassChangedAlert {
            TVDialog(
                title: "Reconnect Required",
                message: "Rosenpass settings have changed. Reconnect to apply the new security settings.",
                buttons: [
                    .init(title: "Reconnect") {
                        viewModel.showRosenpassChangedAlert = false
                        // performClose(), not close(): this is an explicit reconnect, so the
                        // On Demand disconnect prompt would only interrupt the sequence.
                        viewModel.performClose()
                        // Small delay before reconnecting to allow disconnect to complete
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            viewModel.connect()
                        }
                    },
                    .init(title: "Later") { viewModel.showRosenpassChangedAlert = false },
                ],
                defaultButton: 0,
                onCancel: { viewModel.showRosenpassChangedAlert = false }
            )
        }

        if showDocs {
            TVDialog(
                title: "Documentation",
                message: "Scan this QR code to visit our docs",
                qrCode: "https://docs.netbird.io",
                buttons: [.init(title: "Close") { closeDocs() }],
                defaultButton: 0,
                onCancel: closeDocs
            )
        }
    }

    // MARK: Right column

    private var listColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            if page != .root {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 20, weight: .semibold))
                        Text("Settings · press Back")
                            .font(.system(size: 25))
                    }
                    .foregroundColor(TVPeerPalette.textSecondary)
                    Text(page.title)
                        .font(.system(size: 46, weight: .bold))
                        .foregroundColor(TVPeerPalette.textPrimary)
                }
                .padding(.leading, 18)
                .padding(.bottom, 18)
            }

            ForEach(items(on: page), id: \.self) { item in
                TVSettingsListRow(
                    item: item,
                    state: rowState(item),
                    isFocused: focusedItem == item,
                    action: { select(item) }
                )
                .focused($focusedItem, equals: item)
            }
        }
        .frame(maxHeight: .infinity)
        .focusSection()
    }

    // MARK: Rows

    private func items(on page: TVSettingsPage) -> [TVSettingsItem] {
        let advanced = !viewModel.mdmRestrictions.mdm.hidesAdvancedView
        switch page {
        case .root:
            // Trace logging and Rosenpass were the "advanced" settings: MDM can hide them.
            return [.connectOnDemand, .server, .security, .network, .troubleshoot, .about]
        case .security:
            return (advanced ? [.rosenpass, .rosenpassPermissive] : []) + [.preSharedKey]
        case .network:
            return [.disableIPv6, .forceRelay]
        case .troubleshoot:
            return (advanced ? [.traceLogging] : []) + [.remoteDebugBundles]
        case .about:
            return [.documentation, .version]
        }
    }

    private func onOff(_ on: Bool) -> String { on ? "On" : "Off" }

    private func rowState(_ item: TVSettingsItem) -> TVSettingsRowState {
        switch item {
        case .connectOnDemand:
            return .init(value: onOff(viewModel.connectOnDemand), managed: autoConnectManaged)
        case .server:
            return .init(value: serverHost, hasChevron: true, managed: serverManaged)
        case .security:
            let value = viewModel.mdmRestrictions.mdm.hidesAdvancedView
                ? (viewModel.presharedKeySecure ? "Key configured" : "")
                : "Rosenpass \(viewModel.rosenpassEnabled ? "on" : "off")"
            return .init(value: value, hasChevron: true)
        case .network, .troubleshoot:
            return .init(hasChevron: true)
        case .about:
            return .init(value: Self.appVersion, hasChevron: true)
        case .rosenpass:
            return .init(value: onOff(viewModel.rosenpassEnabled), managed: rosenpassLocked)
        case .rosenpassPermissive:
            return .init(value: onOff(viewModel.rosenpassPermissive), managed: rosenpassPermissiveLocked,
                         unavailable: !viewModel.rosenpassEnabled)
        case .preSharedKey:
            return .init(value: viewModel.presharedKeySecure ? "Configured" : "Not configured",
                         hasChevron: true, managed: pskLocked)
        case .disableIPv6:
            return .init(value: onOff(viewModel.disableIPv6), managed: disableIPv6Locked)
        case .forceRelay:
            return .init(value: onOff(viewModel.forceRelayConnection), managed: forceRelayLocked)
        case .traceLogging:
            return .init(value: onOff(viewModel.traceLogsEnabled))
        case .remoteDebugBundles:
            return .init(value: onOff(viewModel.remoteJobsAllowed), managed: remoteJobsLocked)
        case .documentation:
            return .init()
        case .version:
            return .init(value: "\(Self.appVersion) (core \(Self.goVersion))")
        }
    }

    private func select(_ item: TVSettingsItem) {
        let state = rowState(item)
        guard !state.managed, !state.unavailable else { return }
        switch item {
        case .connectOnDemand:
            viewModel.setConnectOnDemand(isEnabled: !viewModel.connectOnDemand)
        case .server:
            viewModel.showChangeServerAlert = true
        case .security:
            open(.security)
        case .network:
            open(.network)
        case .troubleshoot:
            open(.troubleshoot)
        case .about:
            open(.about)
        case .rosenpass:
            let enable = !viewModel.rosenpassEnabled
            // Permissive only means something with Rosenpass on.
            if !enable { viewModel.setRosenpassPermissive(permissive: false) }
            viewModel.setRosenpassEnabled(enabled: enable)
        case .rosenpassPermissive:
            viewModel.setRosenpassPermissive(permissive: !viewModel.rosenpassPermissive)
        case .preSharedKey:
            showPreSharedKeyEditor = true
        case .disableIPv6:
            viewModel.setDisableIPv6(disabled: !viewModel.disableIPv6)
        case .forceRelay:
            viewModel.setForcedRelayConnection(isEnabled: !viewModel.forceRelayConnection)
        case .traceLogging:
            viewModel.traceLogsEnabled.toggle()
        case .remoteDebugBundles:
            viewModel.setRemoteJobsAllowed(allowed: !viewModel.remoteJobsAllowed)
        case .documentation:
            showDocs = true
        case .version:
            break
        }
    }

    // MARK: Navigation

    private func open(_ newPage: TVSettingsPage) {
        page = newPage
        if let first = items(on: newPage).first { focus(first) }
    }

    private func goBack() {
        let parent: TVSettingsItem
        switch page {
        case .root: return
        case .security: parent = .security
        case .network: parent = .network
        case .troubleshoot: parent = .troubleshoot
        case .about: parent = .about
        }
        page = .root
        focus(parent)
    }

    /// Back leaves a sub-page; on the main list it is left to the system.
    private var exitAction: (() -> Void)? {
        if page == .root || dialogShown || showPreSharedKeyEditor { return nil }
        return { goBack() }
    }

    private func closeDocs() {
        showDocs = false
        focus(.documentation)
    }

    /// Moves the focus once the rows of the new state are on screen.
    private func focus(_ item: TVSettingsItem) {
        shownItem = item
        DispatchQueue.main.async { focusedItem = item }
    }

    private var dialogShown: Bool {
        viewModel.showChangeServerAlert || viewModel.showRosenpassChangedAlert || showDocs
    }

    // MARK: MDM

    // Locked rows keep their focus and explain the lock in the left column,
    // instead of being skipped by the focus engine.
    private var editingDisabled: Bool { viewModel.mdmRestrictions.features.disableUpdateSettings }
    private var autoConnectManaged: Bool {
        viewModel.mdmRestrictions.mdm.disableAutoConnect || editingDisabled
    }
    private var serverManaged: Bool {
        viewModel.mdmRestrictions.mdm.managesManagementURL
    }
    private var pskLocked: Bool { viewModel.mdmRestrictions.mdm.preSharedKey || editingDisabled }
    private var rosenpassLocked: Bool { viewModel.mdmRestrictions.mdm.rosenpassEnabled || editingDisabled }
    private var rosenpassPermissiveLocked: Bool {
        viewModel.mdmRestrictions.mdm.rosenpassPermissive || editingDisabled
    }
    private var disableIPv6Locked: Bool { viewModel.mdmRestrictions.mdm.disableIPv6 || editingDisabled }
    private var forceRelayLocked: Bool { viewModel.mdmRestrictions.mdm.forceRelay || editingDisabled }
    private var remoteJobsLocked: Bool { viewModel.mdmRestrictions.mdm.remoteJobsAllowed || editingDisabled }

    // MARK: Values

    private static func currentServerHost() -> String {
        // tvOS keeps the URL it hands the extension in Preferences; a Change Server that
        // could not write a config file saves it only there.
        let manager = ProfileManager.shared
        let saved = Preferences.loadManagementURL().flatMap { $0.isEmpty ? nil : $0 }
        let url = saved ?? manager.managementURL(forID: manager.getActiveProfileID()) ?? "https://api.netbird.io"
        return URL(string: url)?.host ?? url
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    /// Version of the Go client baked into NetBirdSDK.xcframework at compile time.
    private static var goVersion: String {
        let version = NetBirdSDKGoClientVersion()
        return version.isEmpty ? "unknown" : version
    }

    private func showInitialState() {
        if let first = items(on: page).first { shownItem = first }
    }
}

// MARK: - Left column

/// Explains the focused row: big icon, title, description (boards Q01, Q10).
struct TVSettingsInfoPanel: View {
    let item: TVSettingsItem
    let managed: Bool

    var body: some View {
        VStack(spacing: 30) {
            Image(systemName: item.icon)
                .font(.system(size: 92, weight: .regular))
                .foregroundColor(TVPeerPalette.connecting)
                .frame(width: 200, height: 200)
                .background(TVSurface(cornerRadius: 46))

            Text(item.title)
                .font(.system(size: 44, weight: .bold))
                .foregroundColor(TVPeerPalette.textPrimary)

            Text(managed
                 ? "Managed by your organization. This setting comes from your IT policy and cannot be changed on this device."
                 : item.description)
                .font(.system(size: 29))
                .foregroundColor(TVPeerPalette.textChip)
                .multilineTextAlignment(.center)
                .lineSpacing(8)
                .frame(maxWidth: 600)
                .fixedSize(horizontal: false, vertical: true)

            if managed {
                HStack(spacing: 12) {
                    Image(systemName: "building.2")
                    Text("Managed by your organization")
                }
                .font(.system(size: 25))
                .foregroundColor(TVPeerPalette.textSecondary)
            }
        }
        .padding(.horizontal, 30)
        .frame(maxHeight: .infinity)
        .animation(nil, value: item)
    }
}

// MARK: - Row

struct TVSettingsListRow: View {
    let item: TVSettingsItem
    let state: TVSettingsRowState
    let isFocused: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 24) {
                Image(systemName: item.icon)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(TVPeerPalette.connecting)
                    .frame(width: 52, height: 52)
                    .background(
                        RoundedRectangle(cornerRadius: 14)
                            .fill(isFocused ? TVSettingsPalette.iconTileFocused : TVSettingsPalette.iconTile)
                    )
                    .opacity(state.unavailable ? 0.5 : 1)

                Text(item.title)
                    .font(.system(size: 31))
                    .foregroundColor(titleColor)
                    .lineLimit(1)

                Spacer(minLength: 20)

                HStack(spacing: 14) {
                    if state.managed {
                        HStack(spacing: 10) {
                            Image(systemName: "lock")
                                .font(.system(size: 22))
                            Text("Managed")
                        }
                    } else if !state.value.isEmpty {
                        Text(state.value)
                            .lineLimit(1)
                    }
                    if state.hasChevron && !state.managed {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 22, weight: .semibold))
                    }
                }
                .font(.system(size: 29))
                .foregroundColor(isFocused ? TVSettingsPalette.valueOnFocus : TVPeerPalette.textSecondary)
            }
            .padding(.leading, 18)
            .padding(.trailing, 30)
            .frame(height: 88)
            .background(
                TVSurface(cornerRadius: 20, isFocused: isFocused)
            )
            .scaleEffect(isFocused ? 1.03 : 1)
            .compositingGroup() // shadow the outline, not every glyph inside
            .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
    }

    private var titleColor: Color {
        let base = isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.textPrimary
        return state.unavailable ? base.opacity(0.5) : base
    }
}

/// Suppresses the default tvOS focus highlight so only our custom style is visible.
struct TVSettingsButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? -0.1 : 0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Dialog

/// Centered dialog over a blurred screen (boards Q03, Q08, Q09): title,
/// message, optional QR code and full-width buttons stacked vertically.
/// Back runs `onCancel`, and the focus cannot leave the buttons.
struct TVDialog: View {
    struct Action {
        let title: String
        let run: () -> Void
    }

    let title: String
    let message: String
    var qrCode: String?
    let buttons: [Action]
    let defaultButton: Int
    let onCancel: () -> Void

    @FocusState private var focused: Int?
    @State private var lastFocused = 0
    @State private var qrImage: UIImage?

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(TVSettingsPalette.scrim.opacity(0.72))
                .ignoresSafeArea()

            VStack(spacing: 22) {
                if qrCode != nil {
                    Group {
                        if let qrImage {
                            Image(uiImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                        } else {
                            Color.clear
                        }
                    }
                    .padding(18)
                    .frame(width: 300, height: 300)
                    .background(RoundedRectangle(cornerRadius: 18).fill(Color.white))
                    .padding(.bottom, 10)
                }

                Text(title)
                    .font(.system(size: 38, weight: .bold))
                    .foregroundColor(TVPeerPalette.textPrimary)

                Text(message)
                    .font(.system(size: 29))
                    .foregroundColor(TVPeerPalette.textChip)
                    .multilineTextAlignment(.center)
                    .lineSpacing(8)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 24)

                ForEach(buttons.indices, id: \.self) { index in
                    TVDialogButton(title: buttons[index].title, isFocused: focused == index,
                                   action: buttons[index].run)
                        .frame(width: 620)
                        .focused($focused, equals: index)
                }
            }
            .frame(width: 760)
            .focusSection()
        }
        .onExitCommand(perform: onCancel)
        .onAppear {
            if let qrCode, qrImage == nil { qrImage = Self.qrImage(for: qrCode) }
            lastFocused = defaultButton
            DispatchQueue.main.async { focused = defaultButton }
        }
        .onChange(of: focused) { _, index in
            if let index {
                lastFocused = index
            } else {
                // Focus escaped to the tab bar - pull it back into the dialog.
                focused = lastFocused
            }
        }
    }

    static func qrImage(for string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// White when focused, dark otherwise; 84 points high (boards Q03, Q06, Q08).
struct TVDialogButton: View {
    let title: String
    let isFocused: Bool
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 29, weight: .semibold))
                .foregroundColor(isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.textPrimary)
                .opacity(isEnabled ? 1 : 0.45)
                .padding(.horizontal, 40)
                .frame(maxWidth: .infinity, minHeight: 84, maxHeight: 84)
                .background(
                    TVSurface(cornerRadius: 18, isFocused: isFocused)
                )
                .scaleEffect(isFocused ? 1.06 : 1)
                .compositingGroup() // shadow the outline, not every glyph inside
                .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
                .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
    }
}

/// Shown when the user disconnects manually while On Demand is armed. Without this the
/// tunnel would come straight back up and the disconnect would look like it failed.
struct TVOnDemandDisconnectAlert: View {
    @ObservedObject var viewModel: ViewModel
    /// Called with true once "Turn Off & Disconnect" has disarmed On Demand and started
    /// the disconnect; false for Cancel, Back, or a disarm the system refused.
    var onResolve: (Bool) -> Void = { _ in }

    var body: some View {
        TVDialog(
            title: "Connect On Demand Is Active",
            message: "NetBird will reconnect automatically. Do you want to turn Connect On Demand off and disconnect?",
            buttons: [
                .init(title: "Turn Off & Disconnect") {
                    viewModel.showOnDemandDisconnectAlert = false
                    viewModel.closeWithOnDemandDisabled(completion: onResolve)
                },
                .init(title: "Cancel") { dismiss() },
            ],
            defaultButton: 1,
            onCancel: dismiss
        )
    }

    private func dismiss() {
        viewModel.showOnDemandDisconnectAlert = false
        onResolve(false)
    }
}

// MARK: - Text entry

/// Looks like a text field (boards Q06, V06). Selecting it opens
/// `TVKeyboardEntry`, so typing never leaves the screen it belongs to.
struct TVTextFieldButton: View {
    let text: String
    let placeholder: String
    var isInvalid = false
    let isFocused: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(text.isEmpty ? placeholder : text)
                .font(.system(size: 29, design: .monospaced))
                .foregroundColor(isFocused ? TVPeerPalette.textOnFocus
                                 : (text.isEmpty ? TVPeerPalette.textSecondary : TVPeerPalette.textPrimary))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 30)
                .frame(maxWidth: .infinity, minHeight: 84, maxHeight: 84, alignment: .leading)
                .background(
                    TVSurface(cornerRadius: 16, isFocused: isFocused)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(TVSettingsPalette.error, lineWidth: isInvalid ? 3 : 0)
                )
                .scaleEffect(isFocused ? 1.02 : 1)
                .compositingGroup() // shadow the outline, not every glyph inside
                .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
                .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
    }
}

/// Typing on the spot (boards X03, Q05): the system field with its one-line
/// keyboard on top, a hint about typing on a paired iPhone and `below`
/// underneath. Back or the keyboard's Done ends the entry.
struct TVKeyboardEntry<Below: View>: View {
    @Binding var text: String
    let prompt: String
    let hint: String
    let onDone: () -> Void
    @ViewBuilder var below: () -> Below

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    HStack(spacing: 14) {
                        Image(systemName: "iphone")
                            .font(.system(size: 24))
                            .foregroundColor(TVPeerPalette.connecting)
                        Text(hint)
                            .font(.system(size: 23))
                            .foregroundColor(TVPeerPalette.textChip)
                    }
                    .padding(.horizontal, 28)
                    .frame(height: 64)
                    .background(TVSurface(cornerRadius: 16))

                    below()
                }
                .frame(width: 1200)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            }
        }
        // The only inline keyboard tvOS offers; the field is the first focusable
        // view, so it takes the focus as soon as the entry opens.
        .searchable(text: $text, prompt: prompt)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onSubmit(of: .search, onDone)
        .onExitCommand(perform: onDone)
    }
}

// MARK: - Pre-shared key

/// Key entry inside the tab (boards Q05–Q07): a field, the validation, and
/// Save / Remove / Cancel. Selecting the field opens the keyboard on the spot.
struct TVPreSharedKeyEditor: View {
    @ObservedObject var viewModel: ViewModel
    let onClose: () -> Void

    private enum Field: Hashable { case key, save, remove, cancel }

    @State private var keyText = ""
    /// The form appears again after every keyboard visit; prefill only the first time,
    /// so a draft the user cleared stays cleared.
    @State private var didPrefill = false
    @State private var isTyping = false
    @FocusState private var focused: Field?

    var body: some View {
        if isTyping {
            TVKeyboardEntry(
                text: $keyText,
                prompt: "Pre-shared key",
                hint: "Type or paste the 44-character key on your iPhone: a notification appears when this field is active.",
                onDone: finishTyping
            ) {
                if isInvalid {
                    Text("Invalid key - must be 32-byte base64 encoded")
                        .font(.system(size: 25))
                        .foregroundColor(TVSettingsPalette.error)
                }
            }
        } else {
            form
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Pre-shared key")
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundColor(TVPeerPalette.textSecondary)

                TVTextFieldButton(text: keyText, placeholder: "Select to enter the key",
                                  isInvalid: isInvalid, isFocused: focused == .key) {
                    isTyping = true
                }
                .focused($focused, equals: .key)

                if isInvalid {
                    Text("Invalid key - must be 32-byte base64 encoded")
                        .font(.system(size: 25))
                        .foregroundColor(TVSettingsPalette.error)
                }
            }

            Text("Enter a 32-byte base64-encoded key. You will only communicate with peers that use the same key.")
                .font(.system(size: 29))
                .foregroundColor(TVPeerPalette.textSecondary)
                .lineSpacing(6)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 20) {
                TVDialogButton(title: "Save", isFocused: focused == .save, isEnabled: canSave) {
                    guard canSave else { return }
                    viewModel.presharedKey = keyText
                    viewModel.updatePreSharedKey()
                    onClose()
                }
                .focused($focused, equals: .save)
                .fixedSize()

                if viewModel.presharedKeySecure {
                    TVDialogButton(title: "Remove", isFocused: focused == .remove) {
                        viewModel.removePreSharedKey()
                        onClose()
                    }
                    .focused($focused, equals: .remove)
                    .fixedSize()
                }

                TVDialogButton(title: "Cancel", isFocused: focused == .cancel, action: onClose)
                    .focused($focused, equals: .cancel)
                    .fixedSize()
            }
            .focusSection()
        }
        .frame(width: 1000)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onExitCommand(perform: onClose)
        .onAppear {
            if !didPrefill {
                didPrefill = true
                // Pre-fill with the current key when editing.
                if viewModel.presharedKeySecure { keyText = viewModel.presharedKey }
            }
            DispatchQueue.main.async { focused = canSave ? .save : .key }
        }
    }

    private func finishTyping() {
        isTyping = false
        DispatchQueue.main.async { focused = canSave ? .save : .key }
    }

    private var isInvalid: Bool { !keyText.isEmpty && !Self.isValidKey(keyText) }
    private var canSave: Bool { !keyText.isEmpty && !isInvalid }

    private static func isValidKey(_ input: String) -> Bool {
        guard let data = Data(base64Encoded: input) else { return false }
        return data.count == 32
    }
}

struct TVSettingsView_Previews: PreviewProvider {
    static var previews: some View {
        TVSettingsView()
            .environmentObject(ViewModel())
    }
}

#endif
