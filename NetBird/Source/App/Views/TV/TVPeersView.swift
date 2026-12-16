//
//  TVPeersView.swift
//  NetBird
//
//  Peers tab for Apple TV: the list with search and status filters on the
//  left, the details of the focused peer on the right. The details follow
//  the focus, so browsing peers with the remote needs no open/close step.
//
//  Layout and sizes follow the tvOS prototypes (boards X01–X05).
//

import SwiftUI
import UIKit
import CoreImage.CIFilterBuiltins

#if os(tvOS)

/// Colours of the tvOS prototypes: brand dark grey, one level per surface.
enum TVPeerPalette {
    // The iOS app's background (BgMenu, dark appearance), so both apps look the same.
    static let background = Color(red: 0x1A / 255, green: 0x1C / 255, blue: 0x1F / 255)   // #1A1C1F
    static let panel = Color(red: 0x22 / 255, green: 0x25 / 255, blue: 0x2A / 255)        // #22252A
    static let shownRow = Color(red: 0x2E / 255, green: 0x32 / 255, blue: 0x37 / 255)     // #2E3237
    static let selectedChip = Color(red: 0x3A / 255, green: 0x3F / 255, blue: 0x46 / 255) // #3A3F46
    static let textPrimary = Color(red: 0xFE / 255, green: 0xFF / 255, blue: 0xFF / 255)  // #FEFFFF
    static let textSecondary = Color(red: 0xA3 / 255, green: 0xAA / 255, blue: 0xB4 / 255) // #A3AAB4
    static let textChip = Color(red: 0xC9 / 255, green: 0xCE / 255, blue: 0xD6 / 255)     // #C9CED6
    static let textOnFocus = background
    static let subtitleOnFocus = Color(red: 0x4A / 255, green: 0x4F / 255, blue: 0x57 / 255) // #4A4F57
    static let connected = Color(red: 0x3F / 255, green: 0xB9 / 255, blue: 0x50 / 255)    // #3FB950
    static let connecting = Color(red: 0xF6 / 255, green: 0x83 / 255, blue: 0x30 / 255)   // #F68330
    static let idle = Color(red: 0x8A / 255, green: 0x91 / 255, blue: 0x9B / 255)         // #8A919B
}

// MARK: - Liquid Glass

/// Screen background: the same flat dark as the iOS app, on every tvOS version.
struct TVScreenBackground: View {
    var body: some View {
        TVPeerPalette.background
            .ignoresSafeArea()
    }
}

/// Resting surface of cards, rows, chips, fields and panels: Liquid Glass on tvOS 26
/// and later, the flat panel colour before. A focused surface is solid white on every
/// version, so the focused element stays as easy to find from the couch as before.
struct TVSurface: View {
    let cornerRadius: CGFloat
    var isFocused = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        if isFocused {
            shape.fill(TVPeerPalette.textPrimary)
        } else if #available(tvOS 26.0, *) {
            // A dark tint keeps text contrast on the glass close to the flat panel's.
            shape.fill(TVPeerPalette.panel.opacity(0.45))
                .glassEffect(.regular, in: shape)
        } else {
            shape.fill(TVPeerPalette.panel)
        }
    }
}

struct TVPeersView: View {
    @EnvironmentObject var viewModel: ViewModel

    var body: some View {
        ZStack {
            TVScreenBackground()

            liveContent
        }
    }

    @ViewBuilder
    private var liveContent: some View {
        if viewModel.extensionStateText == "Connected" &&
           viewModel.peerViewModel.peerInfo.count > 0 {
            TVPeerListContent(peers: viewModel.peerViewModel)
        } else {
            TVNoPeersView()
        }
    }
}

struct TVPeerListContent: View {
    @ObservedObject var peers: PeerViewModel

    /// Peer whose details are shown. Follows the focus while it is in the
    /// list and stays put when the focus moves to the search or filters.
    @State private var shownPeerKey: String?

    @FocusState private var focusedPeerKey: String?

    /// True while the search field and keyboard are on screen (board X03).
    @State private var isSearching = false

    var body: some View {
        if isSearching {
            TVPeerSearchMode(peers: peers, onClose: closeSearch)
        } else {
            browser
        }
    }

    private var browser: some View {
        HStack(alignment: .top, spacing: 60) {
            listColumn
                .frame(width: 760)

            detailColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(.horizontal, 90)
        .padding(.top, 10)
        .onAppear(perform: showInitialPeer)
        // Only a starting point: assigning the focus on appear would pull it out of
        // the tab bar while the user is just moving across the tabs.
        .defaultFocus($focusedPeerKey, shownPeerKey)
        .onChange(of: focusedPeerKey) { _, key in
            if let key { shownPeerKey = key }
        }
        .onChange(of: displayedKeys) { _, keys in
            // A filter or a refresh dropped the shown peer: show the first one left.
            if let shown = shownPeerKey, keys.contains(shown) { return }
            shownPeerKey = keys.first
        }
    }

    // MARK: - Left column

    private var listColumn: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                TVPeerSearchField(text: peers.peerFilter) { isSearching = true }
                    .frame(minWidth: 150)
                HStack(spacing: 8) {
                    ForEach(["All", "Connected", "Connecting", "Idle"], id: \.self) { option in
                        TVPeerFilterChip(
                            title: option,
                            isSelected: peers.selectionFilter == option,
                            action: { peers.selectionFilter = option }
                        )
                    }
                }
                .fixedSize()
            }

            if displayedPeers.isEmpty {
                Text("No peers match the search or filter.")
                    .font(.system(size: 25))
                    .foregroundColor(TVPeerPalette.textSecondary)
                    .padding(.horizontal, 28)
                    .padding(.top, 20)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(displayedPeers, id: \.stableKey) { peer in
                            TVPeerRow(
                                peer: peer,
                                isShown: shownPeerKey == peer.stableKey,
                                isFocused: focusedPeerKey == peer.stableKey
                            )
                            .focused($focusedPeerKey, equals: peer.stableKey)
                        }
                    }
                    // Room for the focused row's lift and shadow.
                    .padding(.vertical, 12)
                    .padding(.horizontal, 16)
                }
                .padding(.horizontal, -16)
            }
        }
    }

    // MARK: - Right column

    @ViewBuilder
    private var detailColumn: some View {
        if let peer = shownPeer {
            TVPeerDetailPanel(peer: peer)
        } else {
            TVSurface(cornerRadius: 28)
        }
    }

    // MARK: - Data

    private var displayedPeers: [PeerInfo] { peers.displayedPeers }

    private var displayedKeys: [String] { displayedPeers.map(\.stableKey) }

    private var shownPeer: PeerInfo? {
        guard let key = shownPeerKey else { return nil }
        // Look up the current object: a refresh replaces PeerInfo instances.
        return peers.peerInfo.first { $0.stableKey == key }
    }

    private func closeSearch(_ pickedKey: String?) {
        isSearching = false
        // The search may have left a filter that hides the shown peer.
        let keys = displayedKeys
        let key = [pickedKey, shownPeerKey].compactMap { $0 }.first(where: keys.contains) ?? keys.first
        shownPeerKey = key
        if let key {
            // Wait for the list to be back on screen before moving focus to it.
            DispatchQueue.main.async { focusedPeerKey = key }
        }
    }

    private func showInitialPeer() {
        guard shownPeerKey == nil else { return }
        shownPeerKey = displayedKeys.first
    }
}

// MARK: - Search and filters

/// Looks like the filter chips. Selecting it switches the tab to search
/// mode (board X03), so typing never leaves the Peers tab.
struct TVPeerSearchField: View {
    let text: String
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 24, weight: .medium))
                Text(text.isEmpty ? "Search" : text)
                    .font(.system(size: 25))
                    .foregroundColor(isFocused ? TVPeerPalette.textOnFocus
                                     : (text.isEmpty ? TVPeerPalette.textSecondary : TVPeerPalette.textPrimary))
                    .lineLimit(1)
            }
            .foregroundColor(isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.textSecondary)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, minHeight: 64, maxHeight: 64, alignment: .leading)
            .background(
                TVSurface(cornerRadius: 16, isFocused: isFocused)
            )
            .scaleEffect(isFocused ? 1.06 : 1)
            .compositingGroup() // shadow the outline, not every glyph inside
            .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
        .focused($isFocused)
    }
}

/// Search mode of the Peers tab (board X03): the system search field with
/// its one-line keyboard on top, matching peers below, all inside the tab.
/// The list filters on every letter. Picking a peer, or Back, leaves the mode.
struct TVPeerSearchMode: View {
    @ObservedObject var peers: PeerViewModel
    /// Called with the picked peer's key, or nil when the user backs out.
    let onClose: (String?) -> Void

    @State private var closed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    HStack(spacing: 14) {
                        Image(systemName: "iphone")
                            .font(.system(size: 24))
                            .foregroundColor(TVPeerPalette.connecting)
                        Text("Type on your iPhone: a notification appears when this field is active.")
                            .font(.system(size: 23))
                            .foregroundColor(TVPeerPalette.textChip)
                    }
                    .padding(.horizontal, 28)
                    .frame(height: 64)
                    .background(TVSurface(cornerRadius: 16))
                    .padding(.bottom, 20)

                    if peers.displayedPeers.isEmpty {
                        Text("No peers match the search or filter.")
                            .font(.system(size: 25))
                            .foregroundColor(TVPeerPalette.textSecondary)
                            .padding(.top, 20)
                    } else {
                        ForEach(peers.displayedPeers, id: \.stableKey) { peer in
                            TVPeerSearchResultRow(peer: peer) { close(peer.stableKey) }
                        }
                    }
                }
                .frame(width: 1200)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            }
        }
        // tvOS has no programmatic activation; the field is the first focusable
        // view here, so it takes the focus when search mode opens.
        .searchable(text: $peers.peerFilter, prompt: "Name or IP address")
        .autocorrectionDisabled()
        .onExitCommand { close(nil) }
    }

    private func close(_ key: String?) {
        guard !closed else { return }
        closed = true
        onClose(key)
    }
}

/// One search result: status, name and IP on one line.
struct TVPeerSearchResultRow: View {
    let peer: PeerInfo
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 18) {
                TVPeerStatusIcon(status: peer.connStatus)
                Text(peer.shortName)
                    .font(.system(size: 29, weight: .semibold))
                    .foregroundColor(isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 20)
                Text(peer.ip)
                    .font(.system(size: 27, design: .monospaced))
                    .foregroundColor(isFocused ? TVPeerPalette.subtitleOnFocus : TVPeerPalette.textSecondary)
            }
            .padding(.horizontal, 26)
            .frame(height: 70)
            .background(
                TVSurface(cornerRadius: 14, isFocused: isFocused)
            )
            .scaleEffect(isFocused ? 1.03 : 1)
            .compositingGroup() // shadow the outline, not every glyph inside
            .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
        .focused($isFocused)
    }
}

struct TVPeerFilterChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 25, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
                .foregroundColor(isFocused ? TVPeerPalette.textOnFocus
                                 : (isSelected ? TVPeerPalette.textPrimary : TVPeerPalette.textChip))
                .padding(.horizontal, 26)
                .frame(height: 64)
                .background(
                    RoundedRectangle(cornerRadius: 16)
                        .fill(isFocused ? TVPeerPalette.textPrimary
                              : (isSelected ? TVPeerPalette.selectedChip : Color.clear))
                )
                .scaleEffect(isFocused ? 1.06 : 1)
                .compositingGroup() // shadow the outline, not every glyph inside
                .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
                .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
        .focused($isFocused)
    }
}

// MARK: - Peer row

struct TVPeerRow: View {
    let peer: PeerInfo
    /// The row whose details are on the right; marked while focus is elsewhere.
    let isShown: Bool
    let isFocused: Bool

    var body: some View {
        Button(action: {}) {
            HStack(spacing: 22) {
                TVPeerStatusIcon(status: peer.connStatus)

                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.shortName)
                        .font(.system(size: 29, weight: .semibold))
                        .foregroundColor(isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.textPrimary)
                        .lineLimit(1)

                    Text("\(peer.connStatus) · \(peer.ip)")
                        .font(.system(size: 23))
                        .foregroundColor(isFocused ? TVPeerPalette.subtitleOnFocus : TVPeerPalette.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 28)
            .frame(height: 88)
            .background(
                RoundedRectangle(cornerRadius: 18)
                    .fill(isFocused ? TVPeerPalette.textPrimary
                          : (isShown ? TVPeerPalette.shownRow : Color.clear))
            )
            .scaleEffect(isFocused ? 1.04 : 1)
            .compositingGroup() // shadow the outline, not every glyph inside
            .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
    }
}

/// Filled dot = connected, ring = connecting, square = idle: the shape
/// carries the status too, not only the colour.
struct TVPeerStatusIcon: View {
    let status: String

    var body: some View {
        Group {
            switch status {
            case "Connected":
                Circle().fill(TVPeerPalette.connected)
            case "Connecting":
                Circle().strokeBorder(TVPeerPalette.connecting, lineWidth: 4)
            default:
                RoundedRectangle(cornerRadius: 4).strokeBorder(TVPeerPalette.idle, lineWidth: 4)
            }
        }
        .frame(width: 22, height: 22)
    }
}

// MARK: - Detail panel

/// Read-only: nothing here takes focus, so moving the focus right does not
/// leave the list and the details keep following it.
struct TVPeerDetailPanel: View {
    let peer: PeerInfo

    private let columns = [GridItem(.flexible(), spacing: 48, alignment: .topLeading),
                           GridItem(.flexible(), spacing: 48, alignment: .topLeading)]

    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            VStack(alignment: .leading, spacing: 6) {
                Text(peer.shortName)
                    .font(.system(size: 46, weight: .bold))
                    .foregroundColor(TVPeerPalette.textPrimary)
                    .lineLimit(1)
                Text(peer.fqdn)
                    .font(.system(size: 27, design: .monospaced))
                    .foregroundColor(TVPeerPalette.textSecondary)
                    .lineLimit(1)
            }

            LazyVGrid(columns: columns, alignment: .leading, spacing: 26) {
                field("Status", peer.connStatus)
                field("Connection", connectionType)
                field("IP Address", peer.ip, mono: true)
                field("Latency", latency)
                // Re-read every second: the age moves on even when no poll changes the peer.
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    field("Last handshake", lastHandshake)
                }
                field("Quantum resistance", quantumResistance)
                field("Routes", routes, mono: true)
            }

            Spacer(minLength: 0)

            Text("Details follow focus in the list.")
                .font(.system(size: 23))
                .foregroundColor(TVPeerPalette.textSecondary)
        }
        .padding(.vertical, 44)
        .padding(.horizontal, 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            TVSurface(cornerRadius: 28)
        )
    }

    private func field(_ label: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 23))
                .foregroundColor(TVPeerPalette.textSecondary)
            Text(value)
                .font(.system(size: 29, design: mono ? .monospaced : .default))
                .foregroundColor(TVPeerPalette.textPrimary)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
        }
    }

    // MARK: Formatting

    private var isConnected: Bool { peer.connStatus == "Connected" }

    /// "P2P" is the term the other NetBird apps use for a direct connection.
    private var connectionType: String {
        guard isConnected else { return "—" }
        return peer.relayed ? "Relayed" : "P2P"
    }

    private var latency: String {
        guard isConnected, !peer.latency.isEmpty, peer.latency != "0ms", peer.latency != "0s" else { return "—" }
        // "18ms" → "18 ms", as in the prototypes.
        if let range = peer.latency.range(of: #"^[0-9.]+"#, options: .regularExpression) {
            return peer.latency[range] + " " + peer.latency[range.upperBound...]
        }
        return peer.latency
    }

    private var quantumResistance: String {
        guard isConnected else { return "—" }
        return peer.rosenpassEnabled ? "On" : "Off"
    }

    private var routes: String {
        guard !peer.routes.isEmpty else { return "—" }
        let sorted = peer.routes.sorted()
        let shown = sorted.prefix(3).joined(separator: ", ")
        return sorted.count > 3 ? "\(shown) +\(sorted.count - 3)" : shown
    }

    private var lastHandshake: String {
        guard isConnected else { return "—" }
        return Self.ago(peer.lastWireguardHandshake)
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }

    private static let zonedFormatter = formatter("yyyy-MM-dd HH:mm:ss Z")
    private static let plainFormatter = formatter("yyyy-MM-dd HH:mm:ss")

    /// The SDK sends the handshake as Go's `time.Time.String()`:
    /// "2026-12-16 12:00:00.123456789 +0000 UTC". The fraction is dropped (the age is
    /// shown in whole seconds) and the offset is kept, so a non-UTC time reads right.
    /// A bare "yyyy-MM-dd HH:mm:ss" is read as UTC.
    static func handshakeDate(_ value: String) -> Date? {
        let parts = value.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let time = parts[1].split(separator: ".").first.map(String.init) ?? String(parts[1])
        if parts.count >= 3, parts[2].hasPrefix("+") || parts[2].hasPrefix("-") {
            return zonedFormatter.date(from: "\(parts[0]) \(time) \(parts[2])")
        }
        return plainFormatter.date(from: "\(parts[0]) \(time)")
    }

    /// "0001-01-01 …" means never. Short form for reading at a distance:
    /// "12 s ago", "5 min ago".
    private static func ago(_ value: String) -> String {
        if value.isEmpty || value.hasPrefix("0001-01-01") { return "—" }
        guard let date = handshakeDate(value) else { return value }
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "\(seconds) s ago"
        case ..<3600: return "\(seconds / 60) min ago"
        case ..<86_400: return "\(seconds / 3600) h ago"
        default: return "\(seconds / 86_400) d ago"
        }
    }
}

// MARK: - Helpers

extension PeerInfo {
    /// Survives the refreshes that replace PeerInfo objects (their `id` is
    /// new each time), so focus and the shown peer stay on the same peer.
    var stableKey: String { pubKey.isEmpty ? ip : pubKey }

    /// Host label without the domain, e.g. "nas-home" for "nas-home.netbird.cloud".
    var shortName: String {
        fqdn.split(separator: ".").first.map(String.init) ?? fqdn
    }
}

/// Shown when the tunnel is down or the network has no other peers (board X05).
struct TVNoPeersView: View {
    var body: some View {
        TVEmptyStateView(
            title: "No Peers Available",
            message: "It looks like there are no machines that you can connect to."
        )
    }
}

/// Empty state shared by Peers and Resources (boards X05, Z04): text on the
/// left, a QR code to the docs on the right. No docs button: on a TV it could
/// only open the same QR code again.
struct TVEmptyStateView: View {
    private static let docsURL = "https://docs.netbird.io"

    let title: String
    let message: String

    @State private var qrImage: UIImage?

    var body: some View {
        HStack(alignment: .center, spacing: 100) {
            VStack(alignment: .leading, spacing: 24) {
                Image(systemName: "tray")
                    .font(.system(size: 64, weight: .regular))
                    .foregroundColor(TVPeerPalette.textChip)

                Text(title)
                    .font(.system(size: 46, weight: .bold))
                    .foregroundColor(TVPeerPalette.textPrimary)

                Text(message)
                    .font(.system(size: 29))
                    .foregroundColor(TVPeerPalette.textChip)
                    .lineSpacing(8)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 640, alignment: .leading)

            VStack(spacing: 18) {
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
                .padding(20)
                .frame(width: 340, height: 340)
                .background(RoundedRectangle(cornerRadius: 20).fill(Color.white))

                Text("Scan this QR code to visit our docs")
                    .font(.system(size: 25))
                    .foregroundColor(TVPeerPalette.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if qrImage == nil { qrImage = Self.qrCode(for: Self.docsURL) }
        }
    }

    private static func qrCode(for string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}


struct TVPeersView_Previews: PreviewProvider {
    static var previews: some View {
        TVPeersView()
            .environmentObject(ViewModel())
    }
}

#endif


