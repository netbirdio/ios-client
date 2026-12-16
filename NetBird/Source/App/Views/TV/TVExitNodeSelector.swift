//
//  TVExitNodeSelector.swift
//  NetBird
//
//  Side panels of the tvOS connection screen: exit node choice (board W03)
//  and the device's addresses (board W04).
//

import SwiftUI

#if os(tvOS)

/// Panel that slides in over the right of the connection screen. The screen stays
/// visible behind a scrim, so the user keeps their place; Back closes it.
struct TVConnectionSidePanel<Content: View>: View {
    let title: String
    let onClose: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.5)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 22) {
                Text(title)
                    .font(.system(size: 46, weight: .bold))
                    .foregroundColor(TVPeerPalette.textPrimary)
                    .padding(.bottom, 10)
                content
            }
            .padding(.horizontal, 70)
            .padding(.vertical, 90)
            .frame(width: 760, alignment: .topLeading)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .background(TVSidePanelSurface().ignoresSafeArea())
            .focusSection()
        }
        .onExitCommand(perform: onClose)
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }
}

/// The side panel's sheet: Liquid Glass on tvOS 26 and later, flat #202327 before.
private struct TVSidePanelSurface: View {
    private static let flat = Color(red: 0x20 / 255, green: 0x23 / 255, blue: 0x27 / 255) // #202327

    var body: some View {
        Group {
            if #available(tvOS 26.0, *) {
                Rectangle()
                    .fill(Self.flat.opacity(0.55))
                    .glassEffect(.regular, in: Rectangle())
            } else {
                Self.flat
            }
        }
        .shadow(color: .black.opacity(0.5), radius: 30, x: -30)
    }
}

/// "None" plus every exit node in the network map, single selection (board W03).
/// Shares the model rules of the iOS `ExitNodeSelectorCard`: only one node can be
/// active, and "None" clears it.
struct TVExitNodePanel: View {
    @ObservedObject var routeViewModel: RoutesViewModel
    let onClose: () -> Void

    @FocusState private var focused: String?
    private static let noneKey = "\u{0}none"

    var body: some View {
        TVConnectionSidePanel(title: "Exit node", onClose: onClose) {
            // Short lists keep the note right under them (board W03); long ones scroll.
            ViewThatFits(in: .vertical) {
                rows
                ScrollView { rows }
            }
            .padding(.horizontal, -14)

            Text("Only one exit node can be active at a time.")
                .font(.system(size: 25))
                .foregroundColor(TVPeerPalette.textSecondary)
                .padding(.top, 10)
        }
        .onAppear {
            focused = routeViewModel.selectedExitNode?.name ?? Self.noneKey
        }
        // A disconnect clears the routes. "None" would then have no selection to clear
        // in the core, which keeps it for the reconnect, so close instead.
        .onChange(of: routeViewModel.exitNodes.isEmpty) { _, isEmpty in
            if isEmpty { onClose() }
        }
    }

    private var rows: some View {
            VStack(spacing: 12) {
                TVExitNodeRow(title: "None",
                              isSelected: routeViewModel.selectedExitNode == nil,
                              isFocused: focused == Self.noneKey) { select(nil) }
                    .focused($focused, equals: Self.noneKey)

                ForEach(routeViewModel.exitNodes) { node in
                    TVExitNodeRow(title: node.name,
                                  isSelected: node.selected,
                                  isFocused: focused == node.name) { select(node) }
                        .focused($focused, equals: node.name)
                }
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 14)
    }

    private func select(_ node: RoutesSelectionInfo?) {
        routeViewModel.setExitNode(node)
        onClose()
    }
}

/// One entry in the exit node list.
struct TVExitNodeRow: View {
    let title: String
    let isSelected: Bool
    let isFocused: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 20) {
                Text(title)
                    .font(.system(size: 29, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 12)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 27, weight: .bold))
                        .foregroundColor(isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.connecting)
                        // The selection is carried as a trait, so VoiceOver reads
                        // "<name>, selected" rather than "<name>, checkmark".
                        .accessibilityHidden(true)
                }
            }
            .foregroundColor(isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.textPrimary)
            .padding(.horizontal, 32)
            .frame(height: 88)
            .background(
                TVSurface(cornerRadius: 18, isFocused: isFocused)
            )
            .scaleEffect(isFocused ? 1.03 : 1)
            .compositingGroup()
            .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The device's NetBird addresses (board W04). Read-only: tvOS has no pasteboard,
/// so there is nothing to copy them into.
struct TVAddressPanel: View {
    let ipv4: String
    let ipv6: String
    let name: String
    let onClose: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        TVConnectionSidePanel(title: "IP addresses", onClose: onClose) {
            Text("Addresses assigned to this device on the NetBird network.")
                .font(.system(size: 29))
                .foregroundColor(TVPeerPalette.textChip)
                .lineSpacing(6)

            // The fields are read-only, so the block takes focus as a whole:
            // something in the panel has to hold it for Back to reach onExitCommand.
            VStack(spacing: 22) {
                field("IPv4", ipv4)
                field("IPv6", ipv6)
                field("Name", name)
            }
            .focusable()
            .focusEffectDisabled()
            .focused($isFocused)

            Spacer(minLength: 0)

            Text("Press Back to close.")
                .font(.system(size: 25))
                .foregroundColor(TVPeerPalette.textSecondary)
        }
        .onAppear { isFocused = true }
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 25))
                .foregroundColor(TVPeerPalette.textSecondary)
            Text(value.isEmpty ? "Not assigned" : value)
                .font(.system(size: 29, design: .monospaced))
                .foregroundColor(value.isEmpty ? TVPeerPalette.textSecondary : TVPeerPalette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TVSurface(cornerRadius: 18))
    }
}

#endif
