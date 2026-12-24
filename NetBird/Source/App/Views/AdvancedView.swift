//
//  AdvancedView.swift
//  NetBirdiOS
//
//  Created by Pascal Fischer on 01.08.23.
//

import SwiftUI

struct AdvancedView: View {
    @EnvironmentObject var viewModel: ViewModel

    /// `disableUpdateSettings` gates editing across the whole screen: the
    /// values stay readable, every control that would write is locked.
    private var editingDisabled: Bool {
        viewModel.mdmRestrictions.features.disableUpdateSettings
    }

    /// The policy carries a pre-shared key, so the local one is irrelevant -
    /// the field is replaced by a locked "Configured" row.
    private var pskManaged: Bool {
        viewModel.mdmRestrictions.mdm.preSharedKey
    }

    /// ML-KEM and Rosenpass cannot run together: the one a policy turns on
    /// holds the other off, whatever this profile says. ML-KEM wins when both are.
    private var mlkemExcluded: Bool {
        viewModel.mdmRestrictions.mdm.rosenpassKeepsMLKEMOff
    }

    private var rosenpassExcluded: Bool {
        viewModel.mdmRestrictions.mdm.mlkemForcedOn
    }

    private var mlkemLocked: Bool {
        viewModel.mdmRestrictions.mdm.mlkemEnabled || mlkemExcluded || editingDisabled
    }

    private var mlkemStrictLocked: Bool {
        viewModel.mdmRestrictions.mdm.mlkemStrict || viewModel.mdmRestrictions.mdm.mlkemForcedOff
            || mlkemExcluded || editingDisabled
    }

    private var rosenpassLocked: Bool {
        viewModel.mdmRestrictions.mdm.rosenpassEnabled || rosenpassExcluded || editingDisabled
    }

    private var rosenpassPermissiveLocked: Bool {
        viewModel.mdmRestrictions.mdm.rosenpassPermissive || viewModel.mdmRestrictions.mdm.rosenpassForcedOff
            || rosenpassExcluded || editingDisabled
    }

    private var forceRelayLocked: Bool {
        viewModel.mdmRestrictions.mdm.forceRelay || editingDisabled
    }

    private var disableIPv6Locked: Bool {
        viewModel.mdmRestrictions.mdm.disableIPv6 || editingDisabled
    }

    var body: some View {
        Form {
            Section {
                if pskManaged || viewModel.presharedKeySecure {
                    // The stored key is not readable through the bridge, so
                    // show that one is set rather than an empty secure field.
                    HStack {
                        Text("Pre-shared key")
                        Spacer()
                        Text("Configured")
                            .foregroundColor(Color("TextSecondary"))
                        if pskManaged {
                            MDMManagedBadge()
                        }
                    }
                } else {
                    TextField("Pre-shared key", text: $viewModel.presharedKey)
                        .disableAutocorrection(true)
                        .autocapitalization(.none)
                        .onChange(of: viewModel.presharedKey) { value in
                            checkForValidPresharedKey(text: value)
                        }
                        .mdmLocked(editingDisabled)
                }

                if viewModel.showInvalidPresharedKeyAlert && !pskManaged {
                    Text("Invalid key")
                        .foregroundColor(.red)
                        .font(.footnote)
                }

                // With a policy-supplied key there is nothing to save or
                // remove - the engine uses the managed value either way.
                if !pskManaged {
                    Button(viewModel.presharedKeySecure ? "Remove" : "Save") {
                        if !viewModel.showInvalidPresharedKeyAlert {
                            if viewModel.presharedKeySecure {
                                viewModel.removePreSharedKey()
                            } else {
                                viewModel.updatePreSharedKey()
                            }
                        }
                    }
                    .mdmLocked(editingDisabled)
                }
            } header: {
                Text("Pre-shared Key")
            } footer: {
                if pskManaged || editingDisabled {
                    MDMManagedFooter()
                } else {
                    Text("You will only communicate with peers that use the same key.")
                }
            }

            Section {
                Toggle("Enable ML-KEM", isOn: mlkemExcluded ? .constant(false) : $viewModel.mlkemEnabled)
                    .toggleStyle(SwitchToggleStyle(tint: .accentColor))
                    .onChange(of: viewModel.mlkemEnabled) { value in
                        viewModel.setMLKEMEnabled(enabled: value)
                    }
                    .mdmLocked(mlkemLocked)

                Toggle("Strict mode", isOn: mlkemExcluded ? .constant(false) : $viewModel.mlkemStrict)
                    .toggleStyle(SwitchToggleStyle(tint: .accentColor))
                    .onChange(of: viewModel.mlkemStrict) { value in
                        viewModel.setMLKEMStrict(strict: value)
                    }
                    .disabled(!viewModel.mlkemEnabled)
                    .mdmLocked(mlkemStrictLocked)
            } header: {
                Text("ML-KEM")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Adds a post-quantum key exchange (ML-KEM-1024) to connections with other peers. Cannot run together with Rosenpass.")
                    Text("Strict mode blocks traffic to a peer until the post-quantum key is established. Peers without ML-KEM become unreachable.")
                    if mlkemLocked || mlkemStrictLocked {
                        MDMManagedFooter()
                    }
                }
            }
            // A second .alert on the view that holds the Force Relay one would hide it.
            .alert(isPresented: $viewModel.showMLKEMChangedAlert) {
                Alert(
                    title: Text("ML-KEM"),
                    message: Text("To apply the setting, you will need to reconnect."),
                    dismissButton: .default(Text("OK"))
                )
            }

            Section {
                Toggle("Enable Rosenpass", isOn: rosenpassExcluded ? .constant(false) : $viewModel.rosenpassEnabled)
                    .toggleStyle(SwitchToggleStyle(tint: .accentColor))
                    .onChange(of: viewModel.rosenpassEnabled) { value in
                        if !value {
                            viewModel.rosenpassPermissive = false
                        }
                        viewModel.setRosenpassEnabled(enabled: value)
                    }
                    .mdmLocked(rosenpassLocked)

                Toggle("Permissive mode", isOn: rosenpassExcluded ? .constant(false) : $viewModel.rosenpassPermissive)
                    .toggleStyle(SwitchToggleStyle(tint: .accentColor))
                    .onChange(of: viewModel.rosenpassPermissive) { value in
                        if value {
                            viewModel.rosenpassEnabled = true
                        }
                        viewModel.setRosenpassPermissive(permissive: value)
                    }
                    .mdmLocked(rosenpassPermissiveLocked)
            } header: {
                Text("Rosenpass")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Deprecated: Rosenpass support may be removed in a future release.")
                    Text("Cannot run together with ML-KEM.")
                    if rosenpassLocked || rosenpassPermissiveLocked {
                        MDMManagedFooter()
                    }
                }
            }

            Section {
                Toggle("Force relay connection", isOn: $viewModel.forceRelayConnection)
                    .toggleStyle(SwitchToggleStyle(tint: .accentColor))
                    .onChange(of: viewModel.forceRelayConnection) { value in
                        viewModel.setForcedRelayConnection(isEnabled: value)
                    }
                    .mdmLocked(forceRelayLocked)

                Toggle("Disable IPv6", isOn: $viewModel.disableIPv6)
                    .toggleStyle(SwitchToggleStyle(tint: .accentColor))
                    .onChange(of: viewModel.disableIPv6) { value in
                        viewModel.setDisableIPv6(disabled: value)
                    }
                    .mdmLocked(disableIPv6Locked)
            } header: {
                Text("Network & Security")
            } footer: {
                if editingDisabled || disableIPv6Locked || forceRelayLocked {
                    MDMManagedFooter()
                }
            }
        }
        .onAppear {
            viewModel.refreshMDMRestrictions()
            viewModel.loadRosenpassSettings()
            viewModel.loadMLKEMSettings()
            viewModel.loadPreSharedKey()
            viewModel.loadIPv6Settings()
            viewModel.forceRelayConnection = viewModel.getForcedRelayConnectionEnabled()
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .alert(isPresented: $viewModel.showForceRelayAlert) {
            Alert(
                title: Text("Force Relay"),
                message: Text("To apply the setting, you will need to reconnect."),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    func checkForValidPresharedKey(text: String) {
        if isValidBase64EncodedString(text) {
            viewModel.showInvalidPresharedKeyAlert = false
        } else {
            viewModel.showInvalidPresharedKeyAlert = true
        }
    }

    func isValidBase64EncodedString(_ input: String) -> Bool {
        if input.isEmpty {
            return true
        }
        guard let data = Data(base64Encoded: input) else {
            return false
        }
        return data.count == 32
    }
}

struct AdvancedView_Previews: PreviewProvider {
    static var previews: some View {
        AdvancedView()
    }
}
