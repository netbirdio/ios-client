//
//  TVMainView.swift
//  NetBird
//
//  Main navigation structure for tvOS.
//
//  Key differences from iOS:
//  - Uses TabView at the top (tvOS standard)
//  - No swipe gestures (uses Siri Remote focus navigation)
//  - Larger text and touch targets for "10-foot experience"
//  - No side drawer (replaced with Settings tab)
//

import SwiftUI
import Combine
import UIKit
import NetworkExtension
import Network
import NetBirdSDK
import os

#if os(tvOS)

private let buttonLogger = Logger(subsystem: "io.netbird.app", category: "TVConnectionButton")

struct TVMainView: View {
    @EnvironmentObject var viewModel: ViewModel

    @State private var selectedTab = 0
    /// Change Server was chosen on the sign-in screen and waits for the tunnel to go
    /// down, which can include an On Demand confirmation of any length.
    @State private var changeServerPending = false

    var body: some View {
        TabView(selection: $selectedTab) {
            TVConnectionView(onDemandAlertResolved: onDemandAlertResolved)
                .tabItem {
                    Label("Connection", systemImage: "network")
                }
                .tag(0)

            TVPeersView()
                .tabItem {
                    Label("Peers", systemImage: "person.3.fill")
                }
                .tag(1)

            if !viewModel.mdmRestrictions.features.disableNetworks {
                TVNetworksView()
                    .tabItem {
                        Label("Resources", systemImage: "globe")
                    }
                    .tag(2)
            }

            TVSettingsView()
                .tabItem {
                    Label("Settings", systemImage: "gear")
                }
                .tag(3)
        }
        .onChange(of: viewModel.mdmRestrictions.features.disableNetworks) { _, hidden in
            // Leaving the selection on a tab that no longer exists shows a
            // blank screen; the iOS side does the same.
            if hidden && selectedTab == 2 {
                selectedTab = 0
            }
        }
        .overlay(alignment: .topLeading) {
            // The Connection tab carries the logo in its own layout (board W01).
            Image("netbird-logo-menu")
                .resizable()
                .scaledToFit()
                .frame(width: 160)
                .opacity(selectedTab == 0 ? 0 : 1)
                .allowsHitTesting(false)
        }
        .environmentObject(viewModel)
        .onChange(of: viewModel.extensionState) { openChangeServerIfReady() }
        // Server configuration sheet (change server)
        .fullScreenCover(isPresented: $viewModel.navigateToServerView) {
            TVServerView(isPresented: $viewModel.navigateToServerView)
                .environmentObject(viewModel)
        }
        // Authentication Sheet (QR Code + Device Code)
        .fullScreenCover(isPresented: $viewModel.networkExtensionAdapter.showBrowser) {
            if let loginURL = viewModel.networkExtensionAdapter.loginURL {
                TVAuthView(
                    loginURL: loginURL,
                    userCode: viewModel.networkExtensionAdapter.userCode,
                    isPresented: $viewModel.networkExtensionAdapter.showBrowser,
                    onCancel: cancelLogin,
                    onComplete: {
                        #if DEBUG
                        print("Login completed, transferring config to extension...")
                        #endif
                        viewModel.networkExtensionAdapter.showBrowser = false

                        // The extension already holds the post-login config (loginAsync
                        // saved it and loaded it into the client) and continues the
                        // parked startTunnel by itself. Only push the config and start
                        // the tunnel if it isn't already coming up — calling
                        // startVPNTunnel on a .connecting session can disrupt it.
                        guard viewModel.extensionState == .disconnected else { return }

                        // On tvOS, shared UserDefaults doesn't work, so we must send via IPC
                        if let configJSON = Preferences.loadConfigFromUserDefaults(), !configJSON.isEmpty {
                            #if DEBUG
                            print("Sending config to extension before starting VPN...")
                            #endif
                            viewModel.networkExtensionAdapter.sendConfigToExtension(configJSON) { success in
                                #if DEBUG
                                print("Config transfer \(success ? "succeeded" : "failed"), starting VPN connection...")
                                #endif
                                // Start VPN only after config transfer completes
                                viewModel.networkExtensionAdapter.startVPNConnection()
                            }
                        } else {
                            #if DEBUG
                            print("No config found in UserDefaults, starting VPN anyway...")
                            #endif
                            // Fallback - try to connect anyway (will likely fail but better than hanging)
                            viewModel.networkExtensionAdapter.startVPNConnection()
                        }
                    },
                    onError: { errorMessage in
                        #if DEBUG
                        print("Login error: \(errorMessage)")
                        #endif
                        // Error is displayed in the auth view - user can dismiss manually
                    },
                    onChangeServer: {
                        cancelLogin()
                        changeServerPending = true
                        openChangeServerIfReady()
                    },
                    checkLoginDiagnostics: { completion in
                        viewModel.networkExtensionAdapter.checkLoginDiagnostics { diagnostics in
                            if let diagnostics, diagnostics.isComplete {
                                viewModel.networkExtensionAdapter.persistLoginConfiguration(from: diagnostics)
                            }
                            #if DEBUG
                            print("TVMainView: checkLoginDiagnostics returned isComplete=\(diagnostics?.isComplete ?? false)")
                            #endif
                            completion(diagnostics)
                        }
                    }
                )
            }
        }
    }

    /// Cancel, Back or a refused disarm on the On Demand confirmation withdraws a pending
    /// Change Server. This runs only after the disarm finished; the tunnel may already
    /// be down then, with no state change left to wait for, so check right away.
    private func onDemandAlertResolved(_ confirmed: Bool) {
        guard changeServerPending else { return }
        if confirmed {
            openChangeServerIfReady()
        } else {
            changeServerPending = false
        }
    }

    /// Opens Change Server once the tunnel is down, so the cancelled login can't finish
    /// against the old server, and never over the On Demand confirmation.
    private func openChangeServerIfReady() {
        guard changeServerPending, viewModel.extensionState == .disconnected,
              !viewModel.showOnDemandDisconnectAlert else { return }
        changeServerPending = false
        // One full-screen cover has to finish leaving before the next arrives.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            viewModel.navigateToServerView = true
        }
    }

    private func cancelLogin() {
        viewModel.networkExtensionAdapter.showBrowser = false
        viewModel.connectPressed = false
        // The extension is parked in startTunnel waiting for this login —
        // tear it down so it doesn't linger until the watchdog fires. Not close()
        // there: with On Demand saved as on it only asks for a confirmation and
        // leaves the login running, and the login disarmed On Demand already.
        // If the login won the race and the tunnel is up with On Demand re-armed,
        // this is an ordinary disconnect and gets the same confirmation as any other.
        if viewModel.extensionState == .connected {
            viewModel.close()
        } else {
            viewModel.performClose()
        }
        viewModel.updateVPNDisplayState()
    }

}

/// Connection tab (boards W01–W09, V01, V04, V05): the toggle and its status on the
/// left, this device and the network at a glance on the right.
struct TVConnectionView: View {
    @EnvironmentObject var viewModel: ViewModel
    var onDemandAlertResolved: (Bool) -> Void = { _ in }
    @StateObject private var network = TVNetworkMonitor()

    private enum Field: Hashable { case toggle, device, exitNode }
    private enum Panel { case exitNode, addresses }

    @FocusState private var focus: Field?
    @State private var panel: Panel? = nil
    /// False while another tab is on screen. Delayed focus requests check it: moving
    /// the focus into a tab that is no longer shown fights the tab bar and can leave
    /// the focus stuck.
    @State private var isVisible = false
    // Optimistic override, set on Select so the knob moves without waiting for the
    // OS to report the new tunnel state.
    @State private var optimisticIsOn: Bool?

    var body: some View {
        ZStack {
            TVScreenBackground()

            VStack(spacing: 40) {
                if isOffline {
                    TVNetworkIssuesBanner()
                }

                HStack(alignment: .center, spacing: 80) {
                    statusColumn
                        .frame(maxWidth: .infinity)
                    detailsColumn
                        .frame(maxWidth: .infinity)
                }
                .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 90)
            .padding(.bottom, 40)
            .disabled(panel != nil)

            switch panel {
            case .exitNode:
                TVExitNodePanel(routeViewModel: routes) { closePanel(returningTo: .exitNode) }
            case .addresses:
                TVAddressPanel(ipv4: ip, ipv6: ipv6, name: fqdn) { closePanel(returningTo: .device) }
            case nil:
                EmptyView()
            }

            // A manual disconnect while On Demand is armed needs a confirmation:
            // the system would otherwise bring the tunnel straight back up.
            if viewModel.showOnDemandDisconnectAlert {
                TVOnDemandDisconnectAlert(viewModel: viewModel, onResolve: onDemandAlertResolved)
            }
        }
        .animation(.easeOut(duration: 0.25), value: panel)
        .defaultFocus($focus, .toggle)
        .onAppear {
            // Coming back to this tab doesn't go through applyExtensionStatus, so refresh
            // the network map here to keep the exit node row current. Unconditional: a
            // read with no tunnel session fails instead of answering "zero routes", and a
            // failed read leaves the cached list alone (see RoutesViewModel.getRoutes).
            isVisible = true
            viewModel.routeViewModel.getRoutes()
            // At launch the focus starts on the toggle (board W01). Only then: later
            // visits come from the tab bar, and taking the focus there would stop the
            // user from moving across the tabs. The delay lets the tab bar let go first.
            if !Self.didFocusAtLaunch, panel == nil {
                Self.didFocusAtLaunch = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    // The user may already have moved to another tab.
                    guard isVisible, focus == nil else { return }
                    focus = .toggle
                }
            }
        }
        // Closing the sign-in screen hands focus to the tab bar; bring it back to the
        // toggle, where the user is watching the tunnel come up.
        .onReceive(viewModel.networkExtensionAdapter.$showBrowser.removeDuplicates().dropFirst()) { showing in
            guard !showing, panel == nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard isVisible else { return }
                focus = .toggle
            }
        }
        .onDisappear { isVisible = false }
        // Clear the override as soon as the OS confirms any state change.
        .onChange(of: viewModel.vpnDisplayState) { optimisticIsOn = nil }
        // Bounded fallback. A disconnect does not always move vpnDisplayState: when the
        // extension is .connected or .connecting, updateVPNDisplayState() maps back to
        // the same state, so onChange never fires. If stop() is silently dropped the
        // override would hold the knob in the wrong place forever — expire it.
        .task(id: optimisticIsOn) {
            guard optimisticIsOn != nil else { return }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            optimisticIsOn = nil
        }
    }

    // MARK: - Left column

    private var statusColumn: some View {
        VStack(spacing: 30) {
            Image("netbird-logo-menu")
                .resizable()
                .scaledToFit()
                .frame(height: 56)
                .padding(.bottom, 10)

            TVVPNToggleView(state: displayState, isFocused: focus == .toggle, action: toggle)
                .focused($focus, equals: .toggle)

            Text(statusTitle)
                .font(.system(size: 48, weight: .bold))
                .foregroundColor(displayState == .disconnected ? TVPeerPalette.textChip : TVPeerPalette.textPrimary)

            Text(statusHint)
                .font(.system(size: 29))
                .foregroundColor(TVPeerPalette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(minHeight: 72, alignment: .top)
        }
    }

    // MARK: - Right column

    private var detailsColumn: some View {
        VStack(spacing: 24) {
            TVDeviceCard(name: fqdn.isEmpty ? (isSignedIn ? "—" : "Not signed in") : fqdn,
                         address: isConnected && !ip.isEmpty ? ip : "—",
                         isFocused: focus == .device) { panel = .addresses }
                .focused($focus, equals: .device)

            TVPeerStatTiles(peers: peers, isConnected: isConnected)

            TVExitNodeButton(routeViewModel: routes, isFocused: focus == .exitNode) { panel = .exitNode }
                .focused($focus, equals: .exitNode)
        }
        .focusSection()
    }

    // MARK: - State

    private var displayState: VPNDisplayState {
        if let optimisticIsOn { return optimisticIsOn ? .connecting : .disconnecting }
        return viewModel.vpnDisplayState
    }

    private var isConnected: Bool { displayState == .connected }

    private var statusTitle: String {
        switch displayState {
        case .connected: return "Connected"
        case .connecting: return "Connecting..."
        case .disconnecting: return "Disconnecting..."
        case .disconnected: return "Disconnected"
        }
    }

    private var statusHint: String {
        switch displayState {
        case .connected: return "Press Select to disconnect"
        case .connecting: return "Setting up the tunnel"
        case .disconnecting: return "Closing the tunnel"
        case .disconnected:
            return isSignedIn ? "Press Select to connect" : "Press Select to connect. You will sign in with your phone."
        }
    }

    /// tvOS keeps no per-profile cache of the device name, so a saved config is what
    /// tells a device that has signed in before from a fresh one.
    private var isSignedIn: Bool {
        return !viewModel.fqdn.isEmpty || !(Preferences.loadConfigFromUserDefaults() ?? "").isEmpty
    }

    /// viewModel.networkUnavailable is fed only on iOS; tvOS watches the path itself.
    private var isOffline: Bool {
        network.isOffline
    }

    private var fqdn: String {
        return viewModel.fqdn
    }

    private var ip: String {
        return viewModel.ip
    }

    private var ipv6: String {
        return viewModel.ipv6
    }

    private var peers: PeerViewModel {
        return viewModel.peerViewModel
    }

    private var routes: RoutesViewModel {
        return viewModel.routeViewModel
    }

    private func toggle() {
        buttonLogger.info("toggle: isLocked=\(viewModel.buttonLock), vpnState=\(String(describing: viewModel.vpnDisplayState))")
        // The lock lives here rather than in .disabled(): a disabled view drops out of
        // the focus tree, which would throw focus up into the tab bar mid-connect.
        guard !viewModel.buttonLock else { return }
        switch viewModel.vpnDisplayState {
        case .disconnected:
            optimisticIsOn = true
            viewModel.connect()
        case .connected, .connecting:
            optimisticIsOn = false
            viewModel.close()
        case .disconnecting:
            break
        }
    }

    private func closePanel(returningTo field: Field) {
        panel = nil
        DispatchQueue.main.async { focus = field }
    }

    private static var didFocusAtLaunch = false
}

/// The big pill toggle (boards W01, W05, W06). The knob rests where the tunnel is
/// now; while it is changing the track dims and the knob carries a spinner.
struct TVVPNToggleView: View {
    let state: VPNDisplayState
    let isFocused: Bool
    let action: () -> Void

    private static let width: CGFloat = 260
    private static let height: CGFloat = 136
    private static let knob: CGFloat = 116
    private static let offGray = Color(red: 0x4A / 255, green: 0x4F / 255, blue: 0x57 / 255) // #4A4F57

    private var knobOnRight: Bool { state == .connected || state == .disconnecting }
    private var isTransitioning: Bool { state == .connecting || state == .disconnecting }

    private var trackColor: Color {
        switch state {
        case .connected: return TVPeerPalette.connecting
        case .connecting, .disconnecting: return TVPeerPalette.connecting.opacity(0.25)
        case .disconnected: return Self.offGray
        }
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Capsule()
                    .fill(trackColor)

                Circle()
                    .fill(Color.white)
                    .frame(width: Self.knob, height: Self.knob)
                    .shadow(color: .black.opacity(0.35), radius: 4, y: 3)
                    .overlay {
                        if isTransitioning { spinner }
                    }
                    .offset(x: knobOnRight ? (Self.width - Self.knob) / 2 - 10 : -(Self.width - Self.knob) / 2 + 10)
            }
            .frame(width: Self.width, height: Self.height)
            .scaleEffect(isFocused ? 1.08 : 1)
            .compositingGroup()
            .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 20, y: 18)
            .animation(.spring(response: 0.38, dampingFraction: 0.75), value: knobOnRight)
            .animation(.easeOut(duration: 0.2), value: state)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
        .accessibilityLabel("VPN connection")
        .accessibilityValue(state == .connected ? "On" : "Off")
    }

    private var spinner: some View {
        TimelineView(.animation) { context in
            let turns = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
            Circle()
                .trim(from: 0, to: 0.75)
                .stroke(TVPeerPalette.connecting, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .frame(width: Self.knob - 60, height: Self.knob - 60)
                .rotationEffect(.degrees(turns * 360))
        }
    }
}

/// "This Apple TV": name and address; Select opens the address panel (board W04).
private struct TVDeviceCard: View {
    let name: String
    let address: String
    let isFocused: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 14) {
                Text("THIS APPLE TV")
                    .font(.system(size: 25, weight: .semibold))
                    .tracking(1.5)
                    .foregroundColor(isFocused ? TVPeerPalette.subtitleOnFocus : TVPeerPalette.textSecondary)
                Text(name)
                    .font(.system(size: 29, design: .monospaced))
                    .foregroundColor(isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(address)
                    .font(.system(size: 29, design: .monospaced))
                    .foregroundColor(isFocused ? TVPeerPalette.subtitleOnFocus : TVPeerPalette.textSecondary)
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TVConnectionCardBackground(isFocused: isFocused))
            .scaleEffect(isFocused ? 1.03 : 1)
            .compositingGroup()
            .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
        .accessibilityLabel("This Apple TV, \(name), \(address)")
        .accessibilityHint("Shows IP addresses")
    }
}

private struct TVConnectionCardBackground: View {
    let isFocused: Bool

    var body: some View {
        TVSurface(cornerRadius: 24, isFocused: isFocused)
    }
}

/// "12 of 18 peers connected" and "9 over P2P". Dashes while the tunnel is down,
/// when the counts would describe a network the device isn't on.
private struct TVPeerStatTiles: View {
    @ObservedObject var peers: PeerViewModel
    let isConnected: Bool

    var body: some View {
        let connected = peers.peerInfo.filter { $0.connStatus == "Connected" }
        HStack(spacing: 24) {
            tile(isConnected ? "\(connected.count) of \(peers.peerInfo.count)" : "—", "peers connected")
            tile(isConnected ? "\(connected.filter { !$0.relayed }.count)" : "—", "over P2P")
        }
    }

    private func tile(_ value: String, _ caption: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 57, weight: .bold))
                .foregroundColor(TVPeerPalette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(caption)
                .font(.system(size: 25))
                .foregroundColor(TVPeerPalette.textSecondary)
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 28)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TVSurface(cornerRadius: 24))
        .accessibilityElement(children: .combine)
    }
}

/// Exit node row; Select opens the exit node panel (board W03). It keeps its place
/// with no exit nodes to pick, so the screen doesn't reflow as routes come and go.
private struct TVExitNodeButton: View {
    @ObservedObject var routeViewModel: RoutesViewModel
    let isFocused: Bool
    let action: () -> Void

    private var isAvailable: Bool { !routeViewModel.exitNodes.isEmpty }
    private var subtitle: String { routeViewModel.selectedExitNode?.name ?? "None" }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 24) {
                Image(systemName: "signpost.right")
                    .font(.system(size: 40))
                    .foregroundColor(TVPeerPalette.connecting)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Exit node")
                        .font(.system(size: 29, weight: .semibold))
                        .foregroundColor(isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.textPrimary)
                    Text(subtitle)
                        .font(.system(size: 25))
                        .foregroundColor(isFocused ? TVPeerPalette.subtitleOnFocus : TVPeerPalette.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 12)
                Image(systemName: "chevron.right")
                    .font(.system(size: 27, weight: .semibold))
                    .foregroundColor(isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.textSecondary)
                    .opacity(isAvailable ? 1 : 0)
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 28)
            .background(TVConnectionCardBackground(isFocused: isFocused))
            .scaleEffect(isFocused ? 1.03 : 1)
            .compositingGroup()
            .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
        // Nothing to choose from: keep the row on screen but out of the focus path.
        .disabled(!isAvailable)
        .accessibilityLabel("Exit node")
        .accessibilityValue(subtitle)
    }
}

/// Shown while the device has no network (board W08).
private struct TVNetworkIssuesBanner: View {
    var body: some View {
        HStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 32))
                .foregroundColor(TVPeerPalette.connecting)
            (Text("Network Issues. ").bold()
                + Text("You’re currently offline. The tunnel will reconnect once your network is stable."))
                .font(.system(size: 29))
                .foregroundColor(TVPeerPalette.textPrimary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 22)
        .background(
            RoundedRectangle(cornerRadius: 20)
                .fill(TVPeerPalette.connecting.opacity(0.16))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(TVPeerPalette.connecting, lineWidth: 2))
        )
        .accessibilityElement(children: .combine)
    }
}


struct TVMainView_Previews: PreviewProvider {
    static var previews: some View {
        TVMainView()
            .environmentObject(ViewModel())
    }
}

/// Whether this Apple TV has a network path at all, for the Network Issues banner.
final class TVNetworkMonitor: ObservableObject {
    @Published private(set) var isOffline = false
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            DispatchQueue.main.async {
                if self?.isOffline != offline { self?.isOffline = offline }
            }
        }
        monitor.start(queue: DispatchQueue(label: "io.netbird.tv.networkMonitor"))
    }

    deinit {
        monitor.cancel()
    }
}

#endif
