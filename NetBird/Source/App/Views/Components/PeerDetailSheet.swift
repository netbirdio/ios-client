//
//  PeerDetailSheet.swift
//  NetBird
//

import SwiftUI

struct PeerDetailSheet: View {
    @ObservedObject var peer: PeerInfo
    @Environment(\.presentationMode) var presentationMode

    @State private var relativeDateText: String = ""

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
