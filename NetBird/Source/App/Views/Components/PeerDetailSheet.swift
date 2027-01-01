//
//  PeerDetailSheet.swift
//  NetBird
//

import SwiftUI

struct PeerDetailSheet: View {
    @ObservedObject var peer: PeerInfo
    @Environment(\.presentationMode) var presentationMode

    @State private var relativeDateText: String = ""
    @State private var showSSHConnect = false
    @State private var showSSHUnavailable = false

    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    var body: some View {
        NavigationView {
            List {
                Section {
                    detailRow("IPv4", peer.ip)
                    if let ipv6 = peer.ipv6, !ipv6.isEmpty {
                        detailRow("IPv6", ipv6)
                    }
                    detailRow("Status", peer.localizedConnStatus)
                    detailRow("Last status update", relativeDateText)
                    detailRow("Connection type", peer.relayed ? String(localized: "Relayed") : "P2P")
                    detailRow("Direct", yesNo(peer.direct))
                    detailRow("Latency", peer.latency)
                    detailRow("Quantum resistance", yesNo(peer.rosenpassEnabled))
                }

                Section(header: Text("ICE")) {
                    detailRow("Candidate (Local/Remote)", "\(peer.localIceCandidateType)/\(peer.remoteIceCandidateType)")
                    detailRow("Local endpoint", peer.localIceCandidateEndpoint)
                    detailRow("Remote endpoint", peer.remoteIceCandidateEndpoint)
                }

                if !peer.routes.isEmpty {
                    Section(header: Text("Routes")) {
                        ForEach(peer.routes, id: \.self) { route in
                            Text(route)
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                }

                Section {
                    detailRow("Public key", peer.pubKey)
                }

                #if os(iOS)
                Section {
                    Button {
                        showSSHConnect = true
                    } label: {
                        Label {
                            Text(verbatim: "SSH")
                        } icon: {
                            Image(systemName: "terminal")
                        }
                    }
                    .disabled(peer.ip.isEmpty || peer.connStatus != "Connected")
                }
                #endif
            }
            .listStyle(.insetGrouped)
            .navigationTitle(peer.fqdn)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
        .onAppear { updateRelativeDate() }
        #if os(iOS)
        .sheet(isPresented: $showSSHConnect) {
            // The terminal belongs to the SSH tab, and opening it from here
            // would bury it under this sheet. So the session is handed to the
            // tab, which comes forward and shows it once this sheet is gone —
            // the user ends up in the terminal, as on Android.
            SSHConnectSheet(request: .peer(name: peer.fqdn, ip: peer.ip)) { host, port, user in
                // The peer's status said it was reachable when this sheet
                // opened; the tunnel can still be gone by the time the form is
                // confirmed. Storing a session that could not be dialled would
                // leave it stuck reporting "connecting" forever.
                guard SSHSessionRegistry.shared.canConnect else {
                    showSSHUnavailable = true
                    return false
                }
                let session = SSHSessionRegistry.shared.create(host: host, port: port, user: user)
                SSHSessionRegistry.shared.requestOpen(id: session.id)
                presentationMode.wrappedValue.dismiss()
                return true
            }
        }
        .alert(isPresented: $showSSHUnavailable) {
            Alert(
                title: Text("NetBird is not running"),
                message: Text("Connect to NetBird before starting an SSH session."),
                dismissButton: .default(Text("OK"))
            )
        }
        #endif
    }

    @ViewBuilder
    private func detailRow(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack {
            Text(label)
                .foregroundColor(Color("TextPrimary"))
            Spacer()
            Text(value)
                .foregroundColor(.gray)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func yesNo(_ value: Bool) -> String {
        value ? String(localized: "Yes") : String(localized: "No")
    }

    private func updateRelativeDate() {
        if peer.connStatusUpdate == "0001-01-01 00:00:00" {
            relativeDateText = String(localized: "never")
            return
        }
        if let date = dateFormatter.date(from: peer.connStatusUpdate) {
            relativeDateText = relativeFormatter.localizedString(for: date, relativeTo: Date())
        } else {
            relativeDateText = peer.connStatusUpdate
        }
    }
}
