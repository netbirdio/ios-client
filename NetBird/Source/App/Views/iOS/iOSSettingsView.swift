//
//  iOSSettingsView.swift
//  NetBird
//
//  Settings tab: Advanced, About, Change Server, Documentation.
//

import SwiftUI
import NetBirdSDK

#if os(iOS)

struct iOSSettingsView: View {
    @EnvironmentObject var viewModel: ViewModel
    @ObservedObject private var languageStore = AppLanguageStore.shared
    @AppStorage(QuickAction.keyShowNames) private var quickActionNames = true

    var body: some View {
        List {
            // Feature gates hide the whole section: with profile management
            // disabled there is nothing left in it to show.
            if !viewModel.mdmRestrictions.features.disableProfiles {
            Section {
                NavigationLink {
                    ProfilesListView()
                } label: {
                    HStack {
                        Image(systemName: "person.2.fill")
                            .foregroundColor(.accentColor)
                            .frame(width: 24)
                        Text("Profiles")
                            .foregroundColor(Color("TextPrimary"))
                        Spacer()
                        Text(viewModel.activeProfileName)
                            .foregroundColor(Color("TextSecondary"))
                            .font(.system(size: 14))
                    }
                }
            }
            }

            // A managed management URL removes the point of the server
            // picker: the engine targets the enforced URL regardless.
            if !viewModel.mdmRestrictions.mdm.managesManagementURL {
            Section(header: Text("Connection")) {
                    Button {
                        viewModel.showChangeServerAlert = true
                    } label: {
                        HStack {
                            Image(systemName: "server.rack")
                                .foregroundColor(.accentColor)
                                .frame(width: 24)
                            Text("Change Server")
                                .foregroundColor(Color("TextPrimary"))
                        }
                    }
                }
                }

                Section(
                    header: Text("Home Screen"),
                    footer: Text("Touch and hold the NetBird icon for quick actions. They can show exit node and profile names without unlocking the app.")
                ) {
                    Toggle("Names in Quick Actions", isOn: $quickActionNames)
                        .foregroundColor(Color("TextPrimary"))
                        .onChange(of: quickActionNames) { _ in viewModel.updateQuickActions() }
                }

                Section(header: Text("Settings")) {
                    NavigationLink {
                        VPNOnDemandView()
                    } label: {
                        HStack {
                            Image(systemName: "arrow.trianglehead.2.clockwise")
                                .foregroundColor(.accentColor)
                                .frame(width: 24)
                            Text("VPN On Demand")
                                .foregroundColor(Color("TextPrimary"))
                        }
                    }

                    NavigationLink {
                        LanguagePickerView()
                    } label: {
                        HStack {
                            Image(systemName: "globe")
                                .foregroundColor(.accentColor)
                                .frame(width: 24)
                            Text("Display Language")
                                .foregroundColor(Color("TextPrimary"))
                            Spacer()
                            Text(languageStore.selectionName)
                                .foregroundColor(Color("TextSecondary"))
                                .font(.system(size: 14))
                        }
                    }

                    if !viewModel.mdmRestrictions.mdm.hidesAdvancedView {
                        NavigationLink {
                            AdvancedView()
                        } label: {
                            HStack {
                                Image(systemName: "gearshape.2")
                                    .foregroundColor(.accentColor)
                                    .frame(width: 24)
                                Text("Advanced")
                                    .foregroundColor(Color("TextPrimary"))
                            }
                        }
                    }

                    NavigationLink {
                        TroubleshootView()
                    } label: {
                        HStack {
                            Image(systemName: "stethoscope")
                                .foregroundColor(.accentColor)
                                .frame(width: 24)
                            Text("Troubleshoot")
                                .foregroundColor(Color("TextPrimary"))
                        }
                    }
                }

                Section(header: Text("Information")) {
                    NavigationLink {
                        AboutView()
                    } label: {
                        HStack {
                            Image(systemName: "info.circle")
                                .foregroundColor(.accentColor)
                                .frame(width: 24)
                            Text("About")
                                .foregroundColor(Color("TextPrimary"))
                        }
                    }

                    if let docsURL = URL(string: "https://docs.netbird.io") {
                        Link(destination: docsURL) {
                            HStack {
                                Image(systemName: "book")
                                    .foregroundColor(.accentColor)
                                    .frame(width: 24)
                                Text("Documentation")
                                    .foregroundColor(Color("TextPrimary"))
                                Spacer()
                                Image(systemName: "arrow.up.right.square")
                                    .foregroundColor(Color("TextSecondary"))
                                    .font(.system(size: 14))
                            }
                        }
                    }
                }

                Section {
                    HStack {
                        Spacer()
                        Text("Version: \(appVersion) (core \(goVersion))")
                            .font(.system(size: 14))
                            .foregroundColor(Color("TextSecondary"))
                        Spacer()
                    }
                }
            }
        .onAppear {
            viewModel.refreshMDMRestrictions()
        }
        .listStyle(InsetGroupedListStyle())
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    /// Version of the Go client baked into NetBirdSDK.xcframework at compile time.
    private var goVersion: String {
        let version = NetBirdSDKGoClientVersion()
        return version.isEmpty ? "unknown" : version
    }
}

#endif
