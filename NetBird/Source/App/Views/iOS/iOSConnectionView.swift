//
//  iOSConnectionView.swift
//  NetBird
//
//  Connection tab: VPN toggle, FQDN/IP display, status indicator.
//

import SwiftUI
import NetworkExtension

#if os(iOS)

struct iOSConnectionView: View {
    @EnvironmentObject var viewModel: ViewModel
    @ObservedObject private var filesVM = FilesViewModel.shared
    var onOpenFiles: () -> Void = {}
    @State private var fqdnCopied = false
    @State private var ipv4Copied = false
    @State private var ipv6Copied = false
    @State private var showAddressDetails = false

    var body: some View {
        ZStack {
            if viewModel.statusDetailsValid {
                Color("BgMenu")
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    // Profile selector
                    ProfileBadge(profileName: viewModel.activeProfileName) {
                        viewModel.navigateToProfilesView = true
                    }
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity, alignment: .center)

                    Spacer()

                    // Logo + toggle + status text + device info — all in one centered block
                    VStack(spacing: 24) {
                        Image("netbird-logo-menu")
                            .resizable()
                            .scaledToFit()
                            .frame(height: 44)

                        VPNToggleView(
                            vpnState: viewModel.vpnDisplayState,
                            isLocked: viewModel.buttonLock,
                            onConnect: { viewModel.connect() },
                            onDisconnect: { viewModel.close() }
                        )
                        .padding(.vertical, 12)

                        Text(viewModel.localizedExtensionStateText)
                            .font(.custom("InterVariable", size: 18))
                            .fontWeight(.bold)
                            .foregroundColor(Color("TextPrimary"))

                        VStack(spacing: 15) {
                            Text(fqdnCopied ? String(localized: "Copied") : viewModel.fqdn)
                                .font(.custom("JetBrainsMono-Regular", size: 15))
                                .foregroundColor(Color("TextPrimary"))
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                                .opacity(fqdnCopied ? 0.7 : 1.0)
                                .animation(.easeInOut(duration: 0.2), value: fqdnCopied)
                                .padding(.horizontal, 16)
                                .contentShape(Rectangle().inset(by: -12))
                                .onTapGesture { copy(viewModel.fqdn, into: $fqdnCopied) }
                            
                            // Expandable IP details: tap to reveal IPv4 + IPv6 with copy actions.
                            // The dropdown is an overlay (not part of the VStack flow) so it doesn't
                            // change this block's height and shift the centered content above it.
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showAddressDetails.toggle()
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(viewModel.ip)
                                        .font(.custom("JetBrainsMono-Regular", size: 15))
                                        .foregroundColor(Color("TextSecondary"))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.5)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(Color("TextSecondary"))
                                        .rotationEffect(.degrees(showAddressDetails ? 0 : 180))
                                }
                                .contentShape(Rectangle().inset(by: -12))
                            }
                            .padding(.top, 4)
                            .overlay(alignment: .top) {
                                if showAddressDetails {
                                    VStack(spacing: 0) {
                                        addressRow(value: viewModel.ip, copied: $ipv4Copied)
                                        Divider().background(Color("TextSecondary").opacity(0.2))
                                        addressRow(value: viewModel.ipv6, copied: $ipv6Copied)
                                    }
                                    .frame(width: UIScreen.main.bounds.width - 92)
                                    .background(Color("BgMenu"))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color("TextSecondary").opacity(0.2)))
                                    .offset(y: 36)
                                    .padding(.top, 10)
                                    .transition(.opacity)
                                }
                            }
                        }
                    }

                    Spacer()

                    // Pinned above the tab bar: the offline warning (when connected but
                    // without internet) stacked on top of the always-present exit node
                    // selector. Both live in the layout flow rather than an overlay so the
                    // banner can never cover the selector.
                    VStack(spacing: 12) {
                        if !filesVM.unansweredOffers.isEmpty {
                            FileDropOffersCard(offers: filesVM.unansweredOffers, onOpen: onOpenFiles)
                                .padding(.horizontal, 16)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }

                        if viewModel.vpnDisplayState == .connected && !viewModel.isInternetConnected {
                            NetworkWarningBanner()
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }

                        // With client routes disabled by policy the engine
                        // installs none, so the selector would be a control
                        // that cannot do anything - drop it rather than show
                        // it dead.
                        if !viewModel.mdmRestrictions.mdm.disableClientRoutes {
                            ExitNodeSelectorCard(routeViewModel: viewModel.routeViewModel)
                                .padding(.horizontal, 16)
                        }
                    }
                    .padding(.bottom, 16)
                    .animation(.easeInOut(duration: 0.3), value: viewModel.isInternetConnected)
                }

                NavigationLink("", destination: ProfilesListView(), isActive: $viewModel.navigateToProfilesView)
                    .hidden()

                NavigationLink("", destination: ServerView(), isActive: $viewModel.navigateToServerView)
                    .hidden()
                    .onChange(of: viewModel.navigateToServerView) { newValue in
                        if !newValue {
                            viewModel.startPollingDetails()
                        }
                    }

            } else {
                // Loading placeholder while extension state is unknown
                ZStack {
                    Color("BgMenu").ignoresSafeArea()
                    Image("netbird-logo-menu")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 200)
                }
            }

            // System auth session — started regardless of statusDetailsValid. It
            // presents its own modal window, so this view only hosts the launcher.
            if viewModel.networkExtensionAdapter.showBrowser,
               let loginURLString = viewModel.networkExtensionAdapter.loginURL,
               let loginURL = URL(string: loginURLString)
            {
                SafariView(
                    isPresented: $viewModel.networkExtensionAdapter.showBrowser,
                    url: loginURL,
                    didFinish: loginBrowserDidFinish
                )
            } else if viewModel.networkExtensionAdapter.showBrowser {
                // A login was started but its authorize URL is missing or unparsable,
                // so no browser can be presented. Nothing would ever report an
                // outcome, leaving the SDK flow pending until it expires — cancel it
                // here instead.
                Color.clear.onAppear {
                    // The URL never goes to the log: it carries the OAuth state, the
                    // redirect target and the login_hint — the user's email address.
                    // Which of the two failure modes it was is the diagnostic part.
                    let reason = viewModel.networkExtensionAdapter.loginURL == nil ? "missing" : "unparsable"
                    AppLogger.shared.log("Login browser: \(reason) authorize URL — cancelling")
                    viewModel.cancelPendingLogin()
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarHidden(true)
        .alert("Login failed", isPresented: Binding(
            get: { viewModel.networkExtensionAdapter.loginErrorMessage != nil },
            set: { if !$0 { viewModel.networkExtensionAdapter.loginErrorMessage = nil } }
        )) {
            Button("OK") { viewModel.networkExtensionAdapter.loginErrorMessage = nil }
        } message: {
            Text(viewModel.networkExtensionAdapter.loginErrorMessage ?? "")
        }
        .onAppear {
            // Returning to this tab doesn't go through applyExtensionStatus, so refresh the
            // network map here to keep the exit node selector current. Unconditional: a read
            // with no tunnel session fails instead of answering "zero routes", and a failed
            // read leaves the cached list alone (see RoutesViewModel.getRoutes).
            viewModel.routeViewModel.getRoutes()
            filesVM.bind(adapter: viewModel.networkExtensionAdapter)
            filesVM.startPolling()
        }
        .onDisappear {
            filesVM.stopPolling()
        }
    }

    /// Resolves what the login browser's end means for the VPN.
    private func loginBrowserDidFinish(_ outcome: LoginBrowserOutcome) {
        let adapter = viewModel.networkExtensionAdapter

        switch outcome {
        case .failed(let error):
            print("Login browser failed: \(error.localizedDescription)")
            AppLogger.shared.log("Login browser failed: \(error.localizedDescription)")
            viewModel.cancelPendingLogin()

        case .redirectCaptured:
            // The authorization code was handed to the SDK; the rest of the login
            // runs there. The adapter starts the VPN once it reports success.
            print("Login redirect captured - waiting for the SDK to finish")
            adapter.resolveLoginAfterBrowserClose {
                print("Login did not complete after redirect - resetting")
                viewModel.cancelPendingLogin()
            }

        case .closed:
            // The adapter closes the browser and starts the VPN when the SDK reports
            // success, so a success seen here has nothing left to do.
            if adapter.loginSucceeded { return }
            // Ambiguous: the user may have cancelled, or closed the SDK's success
            // page while registration was still running. Never start the VPN here —
            // that would launch the extension, trip its needs-login path and pop a
            // spurious "Login required" alert. Let the adapter decide, and only
            // reset the UI if it concludes the login is not in flight.
            print("Login browser closed without a reported success - resolving")
            adapter.resolveLoginAfterBrowserClose {
                print("Login cancelled or failed - resetting")
                viewModel.cancelPendingLogin()
            }
        }
    }

    @ViewBuilder
    private func addressRow(value: String, copied: Binding<Bool>) -> some View {
        HStack {
            Text(copied.wrappedValue ? String(localized: "Copied") : (value.isEmpty ? "—" : value))
                .font(.custom("JetBrainsMono-Regular", size: 14))
                .foregroundColor(Color("TextPrimary"))
                .lineLimit(1)
                .truncationMode(.middle)
                .opacity(copied.wrappedValue ? 0.7 : 1.0)
                .animation(.easeInOut(duration: 0.2), value: copied.wrappedValue)

            Spacer()

            Button {
                copy(value, into: copied)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 14))
                    .foregroundColor(Color("TextSecondary"))
                    .contentShape(Rectangle().inset(by: -10))
            }
            .disabled(value.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func copy(_ value: String, into flag: Binding<Bool>) {
        guard !value.isEmpty else { return }
        UIPasteboard.general.string = value
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.easeInOut(duration: 0.2)) { flag.wrappedValue = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            withAnimation(.easeInOut(duration: 0.2)) { flag.wrappedValue = false }
        }
    }
}

#endif

/// Incoming file offers still waiting for an answer, so they are seen without
/// opening the Files tab. One offer is named; several are counted.
struct FileDropOffersCard: View {
    let offers: [FileDropTransferInfo]
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 14) {
                Image(systemName: "arrow.down.doc")
                    .foregroundColor(Color(.systemGreen))

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(Color("TextPrimary"))
                    Text(verbatim: detail)
                        .font(.system(size: 14))
                        .foregroundColor(Color("TextSecondary"))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color("TextSecondary"))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color("BgPeerCard"))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color("TextSecondary").opacity(0.2))
            )
        }
        .buttonStyle(.plain)
    }

    private var title: String {
        if offers.count == 1 {
            return NSLocalizedString("file_drop_home_offer", value: "1 incoming offer", comment: "")
        }
        let format = NSLocalizedString("file_drop_home_offers", value: "%d incoming offers",
                                       comment: "count of offers waiting for an answer")
        return String(format: format, offers.count)
    }

    private var detail: String {
        guard offers.count == 1, let offer = offers.first else {
            return NSLocalizedString("file_drop_home_review", value: "Tap to review", comment: "")
        }
        let format = NSLocalizedString("file_drop_home_offer_from", value: "%1$@ wants to send %2$@",
                                       comment: "peer name, what is being offered")
        return String(format: format, offer.peerName, FileDropFormat.title(for: offer))
    }
}
