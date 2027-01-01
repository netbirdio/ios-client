//
//  MainView.swift
//  NetBirdiOS
//
//  Created by Pascal Fischer on 01.08.23.
//

import SwiftUI
import Lottie
import NetworkExtension

// MARK: - Main Entry Point
/// The root view that switches between iOS and tvOS layouts.
struct MainView: View {
    @EnvironmentObject var viewModel: ViewModel

    var body: some View {
        #if os(tvOS)
        // tvOS uses a completely different navigation structure
        TVMainView()
        #else
        // iOS uses tab bar navigation
        iOSMainView()
        #endif
    }
}

#if os(iOS)

enum MainAlertType: String, Identifiable {
    case changeServer
    case serverChanged
    case preSharedKeyChanged
    case authenticationRequired
    case onDemandConflict
    case onDemandDisconnect
    case settingsRejected

    var id: String { rawValue }
}

struct iOSMainView: View {
    @EnvironmentObject var viewModel: ViewModel
    @ObservedObject private var sshRegistry = SSHSessionRegistry.shared
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @State private var selectedTab = 0
    @State private var activeAlert: MainAlertType?

    init() {
        let navAppearance = UINavigationBarAppearance()
        navAppearance.configureWithOpaqueBackground()
        navAppearance.backgroundColor = UIColor(named: "BgNavigationBar")
        navAppearance.titleTextAttributes = [.foregroundColor: UIColor(named: "TextPrimary") ?? .white]
        navAppearance.largeTitleTextAttributes = [.foregroundColor: UIColor(named: "TextPrimary") ?? .white]
        UINavigationBar.appearance().standardAppearance = navAppearance
        UINavigationBar.appearance().compactAppearance = navAppearance
        UINavigationBar.appearance().scrollEdgeAppearance = navAppearance

        let tabAppearance = UITabBarAppearance()
        tabAppearance.configureWithOpaqueBackground()
        tabAppearance.backgroundColor = UIColor(named: "BgNavigationBar")
        UITabBar.appearance().standardAppearance = tabAppearance
        UITabBar.appearance().scrollEdgeAppearance = tabAppearance
    }

    var body: some View {
        ZStack {
            if !hasCompletedOnboarding {
                FirstLaunchView(
                    hasCompletedOnboarding: $hasCompletedOnboarding,
                    // With a management URL enforced by policy the server
                    // choice is not the user's to make, so the onboarding
                    // drops the "change server" step rather than offering a
                    // route that would be rejected.
                    // Also pointless under disableUpdateSettings: the link
                    // leads to a form the policy has already locked.
                    serverPickerAvailable: !viewModel.mdmRestrictions.mdm.managesManagementURL
                        && !viewModel.mdmRestrictions.features.disableUpdateSettings,
                    onChangeServer: {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            activeAlert = .changeServer
                        }
                    }
                )
            } else {
                mainContent
            }
        }
        .onAppear {
            viewModel.refreshMDMRestrictions()
        }
        .alert(item: $activeAlert) { alertType in
            switch alertType {
            case .changeServer:
                return Alert(
                    title: Text("Change server"),
                    message: Text("Changing server will erase the local config and disconnect this device from the current NetBird account."),
                    primaryButton: .destructive(Text("Confirm")) {
                        viewModel.handleServerChanged()
                        viewModel.navigateToServerView = true
                    },
                    secondaryButton: .cancel()
                )
            case .serverChanged:
                return Alert(
                    title: Text("Server was changed"),
                    message: Text("Click on the connect button to continue."),
                    dismissButton: .default(Text("OK"))
                )
            case .preSharedKeyChanged:
                return Alert(
                    title: Text("Preshared key was set"),
                    message: Text("Click on the connect button to continue."),
                    dismissButton: .default(Text("OK"))
                )
            case .authenticationRequired:
                if viewModel.connectOnDemand {
                    return Alert(
                        title: Text("Authentication required"),
                        message: Text("The server requires a new authentication."),
                        primaryButton: .default(Text("Connect")) {
                            viewModel.connect()
                        },
                        secondaryButton: .cancel(Text("Later"))
                    )
                }
                return Alert(
                    title: Text("Authentication required"),
                    message: Text("The server requires a new authentication."),
                    primaryButton: .default(Text("Login")) {
                        viewModel.connect()
                    },
                    secondaryButton: .cancel(Text("Later"))
                )
            case .onDemandConflict:
                return Alert(
                    title: Text("VPN On Demand Conflict"),
                    message: Text("Your current On Demand rules prevent connecting on this network. Would you like to disable VPN On Demand and connect?"),
                    primaryButton: .default(Text("Disable & Connect")) {
                        viewModel.connectWithOnDemandDisabled()
                    },
                    secondaryButton: .cancel(Text("Edit Rules")) {
                        selectedTab = 4
                    }
                )
            case .settingsRejected:
                return Alert(
                    title: Text("Setting not applied"),
                    message: Text(viewModel.settingsRejectedMessage),
                    dismissButton: .default(Text("OK"))
                )
            case .onDemandDisconnect:
                return Alert(
                    title: Text("VPN On Demand Active"),
                    message: Text("VPN On Demand is enabled and will automatically reconnect the VPN based on your rules. Do you want to disable On Demand and disconnect?"),
                    primaryButton: .destructive(Text("Disable & Disconnect")) {
                        viewModel.closeWithOnDemandDisabled()
                    },
                    secondaryButton: .default(Text("Cancel")) {
                        
                    }
                )
            }
        }
    }

    private var mainContent: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                NavigationView {
                    iOSConnectionView()
                }
                .navigationViewStyle(StackNavigationViewStyle())
                .tabItem {
                    Label("Connection", systemImage: "network")
                }
                .tag(0)

                NavigationView {
                    iOSPeersView()
                }
                .navigationViewStyle(StackNavigationViewStyle())
                .tabItem {
                    Label("Peers", systemImage: "person.3.fill")
                }
                .tag(1)

                if !viewModel.mdmRestrictions.features.disableNetworks {
                    NavigationView {
                        iOSNetworksView()
                    }
                    .navigationViewStyle(StackNavigationViewStyle())
                    .tabItem {
                        Label("Resources", systemImage: "globe")
                    }
                    .tag(2)
                }

                NavigationView {
                    iOSSSHView()
                }
                .navigationViewStyle(StackNavigationViewStyle())
                .tabItem {
                    Label {
                        Text(verbatim: "SSH")
                    } icon: {
                        Image(systemName: "terminal")
                    }
                }
                .tag(3)
                // Counts only what is dialled or dialling: a stored entry
                // waiting to be redialled is not something to chase.
                .badge(sshRegistry.liveSessionCount)

                NavigationView {
                    iOSSettingsView()
                }
                .navigationViewStyle(StackNavigationViewStyle())
                .tabItem {
                    Label("Settings", systemImage: "gear")
                }
                .tag(4)
            }
            .onChange(of: viewModel.navigateToServerView) { newValue in
                if newValue {
                    selectedTab = 0
                }
            }
            .onChange(of: sshRegistry.pendingOpenSessionID) { id in
                // A session started elsewhere wants its terminal, which the
                // SSH tab owns.
                if id != nil {
                    selectedTab = 3
                }
            }
            .onChange(of: viewModel.showChangeServerAlert) { show in
                if show { activeAlert = .changeServer; viewModel.showChangeServerAlert = false }
            }
            .onChange(of: viewModel.showServerChangedInfo) { show in
                if show { activeAlert = .serverChanged; viewModel.showServerChangedInfo = false }
            }
            .onChange(of: viewModel.showPreSharedKeyChangedInfo) { show in
                if show { activeAlert = .preSharedKeyChanged; viewModel.showPreSharedKeyChangedInfo = false }
            }
            .onChange(of: viewModel.showAuthenticationRequired) { show in
                if show { activeAlert = .authenticationRequired; viewModel.showAuthenticationRequired = false }
            }
            .onChange(of: viewModel.showOnDemandConflictAlert) { show in
                if show { activeAlert = .onDemandConflict; viewModel.showOnDemandConflictAlert = false }
            }
            .onChange(of: viewModel.showOnDemandDisconnectAlert) { show in
                if show { activeAlert = .onDemandDisconnect; viewModel.showOnDemandDisconnectAlert = false }
            }
            .onChange(of: viewModel.mdmRestrictions.features.disableNetworks) { hidden in
                // Removing the tab tagged 2 while it is selected leaves the
                // TabView with a selection no tab matches, and the screen goes
                // blank. Move off it first.
                if hidden && selectedTab == 2 {
                    selectedTab = 0
                }
            }
            .onChange(of: viewModel.showSettingsRejectedAlert) { show in
                if show { activeAlert = .settingsRejected; viewModel.showSettingsRejectedAlert = false }
            }

            // Toast alerts
            VStack {
                Spacer()
                if viewModel.showFqdnCopiedAlert {
                    HStack {
                        Image("logo-onboarding")
                            .resizable()
                            .frame(width: 20, height: 15)
                        Text("Domain name copied!")
                            .foregroundColor(.white)
                            .font(.headline)
                    }
                    .padding(5)
                    .background(Color.black.opacity(0.5))
                    .cornerRadius(8)
                    .transition(AnyTransition.opacity.combined(with: .move(edge: .top)))
                    .animation(.default, value: viewModel.showFqdnCopiedAlert)
                    .zIndex(1)
                }

                if viewModel.showIpCopiedAlert {
                    HStack {
                        Image("logo-onboarding")
                            .resizable()
                            .frame(width: 20, height: 15)
                        Text("IP address copied!")
                            .foregroundColor(.white)
                            .font(.headline)
                    }
                    .padding(5)
                    .background(Color.black.opacity(0.5))
                    .cornerRadius(8)
                    .transition(AnyTransition.opacity.combined(with: .move(edge: .top)))
                    .animation(.default, value: viewModel.showIpCopiedAlert)
                    .zIndex(1)
                }

                if viewModel.showMDMPolicyAppliedToast {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.fill")
                            .foregroundColor(.white)
                        Text("NetBird configuration was updated by your IT policy.")
                            .foregroundColor(.white)
                            .font(.subheadline)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(10)
                    .background(Color.black.opacity(0.7))
                    .cornerRadius(8)
                    .padding(.horizontal, 24)
                    .transition(AnyTransition.opacity.combined(with: .move(edge: .top)))
                    .animation(.default, value: viewModel.showMDMPolicyAppliedToast)
                    .zIndex(1)
                }
                Spacer().frame(height: 80)
            }
        }
    }
}

struct MainView_Previews: PreviewProvider {
    static var previews: some View {
        MainView()
    }
}

#endif  // os(iOS)
