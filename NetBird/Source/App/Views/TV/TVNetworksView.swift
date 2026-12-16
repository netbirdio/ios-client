//
//  TVNetworksView.swift
//  NetBird
//
//  Resources tab for Apple TV (boards Z01–Z04): a grid of resource cards,
//  each toggled with Select, and an All / Enabled / Disabled filter.
//

import SwiftUI
import Combine
import UIKit

#if os(tvOS)

/// Displays the network resources in a tvOS-friendly grid.
struct TVNetworksView: View {
    @EnvironmentObject var viewModel: ViewModel

    var body: some View {
        ZStack {
            TVScreenBackground()

            liveContent
        }
        .onAppear {
            viewModel.routeViewModel.getRoutes()
        }
    }

    private var liveContent: some View {
        TVNetworksGate(routeViewModel: viewModel.routeViewModel,
                       isConnected: viewModel.extensionStateText == "Connected")
    }
}

/// Chooses between the grid and the empty state. It observes the routes itself:
/// a refresh publishes only on RoutesViewModel, so a parent that doesn't observe it
/// would keep showing the empty state after the first resource arrives.
private struct TVNetworksGate: View {
    @ObservedObject var routeViewModel: RoutesViewModel
    let isConnected: Bool

    var body: some View {
        // Exit nodes are left out: they get their own selector on the connection screen.
        if isConnected && !routeViewModel.resourceRouteInfo.isEmpty {
            TVNetworkListContent(routeViewModel: routeViewModel)
        } else {
            TVNoNetworksView()
        }
    }
}

struct TVNetworkListContent: View {
    @ObservedObject var routeViewModel: RoutesViewModel

    @FocusState private var focusedRoute: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 40), count: 3)

    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            HStack {
                Text("Resources")
                    .font(.system(size: 46, weight: .bold))
                    .foregroundColor(TVPeerPalette.textPrimary)

                Spacer()

                HStack(spacing: 8) {
                    ForEach(["All", "Enabled", "Disabled"], id: \.self) { option in
                        TVPeerFilterChip(
                            title: option,
                            isSelected: routeViewModel.selectionFilter == option,
                            action: { routeViewModel.selectionFilter = option }
                        )
                    }
                }
                .fixedSize()
            }

            if routes.isEmpty {
                Text("No resources match the filter.")
                    .font(.system(size: 25))
                    .foregroundColor(TVPeerPalette.textSecondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 40) {
                        // Keyed by name: the core addresses routes by name, and the
                        // UUIDs are regenerated on every read.
                        ForEach(routes, id: \.name) { route in
                            TVNetworkCard(
                                route: route,
                                routeViewModel: routeViewModel,
                                isFocused: focusedRoute == route.name
                            )
                            .focused($focusedRoute, equals: route.name)
                        }
                    }
                    // Room for the focused card's lift and shadow.
                    .padding(20)
                }
                .padding(-20)
            }
        }
        .padding(.horizontal, 90)
        .padding(.top, 10)
        // Only a starting point: assigning the focus on appear would pull it out of
        // the tab bar while the user is just moving across the tabs.
        .defaultFocus($focusedRoute, routes.first?.name)
    }

    private var routes: [RoutesSelectionInfo] { routeViewModel.filteredResourceRoutes }
}

/// One resource: name, switch, address and what Select will do.
struct TVNetworkCard: View {
    // Must be @ObservedObject: `selected` is a plain var on RoutesSelectionInfo,
    // so the view only re-renders when objectWillChange fires.
    @ObservedObject var route: RoutesSelectionInfo
    @ObservedObject var routeViewModel: RoutesViewModel
    let isFocused: Bool

    var body: some View {
        Button(action: toggleRoute) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 16) {
                    Text(route.name)
                        .font(.system(size: 33, weight: .bold))
                        .foregroundColor(isFocused ? TVPeerPalette.textOnFocus : TVPeerPalette.textPrimary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    TVResourceSwitch(isOn: route.selected, isFocused: isFocused)
                }

                Spacer(minLength: 12)

                VStack(alignment: .leading, spacing: 6) {
                    Text(address)
                        .font(.system(size: 25, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(route.selected ? "Enabled · Press Select to disable"
                                        : "Disabled · Press Select to enable")
                        .font(.system(size: 23))
                        .lineLimit(1)
                }
                .foregroundColor(isFocused ? TVPeerPalette.subtitleOnFocus : TVPeerPalette.textSecondary)
            }
            .padding(.vertical, 30)
            .padding(.horizontal, 34)
            .frame(maxWidth: .infinity, minHeight: 200, maxHeight: 200, alignment: .topLeading)
            .background(
                TVSurface(cornerRadius: 24, isFocused: isFocused)
            )
            .scaleEffect(isFocused ? 1.05 : 1)
            .compositingGroup() // shadow the outline, not every glyph inside
            .shadow(color: .black.opacity(isFocused ? 0.55 : 0), radius: 17, y: 16)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .buttonStyle(TVSettingsButtonStyle())
    }

    private var address: String {
        if let domains = route.domains, !domains.isEmpty {
            if domains.count > 2 { return "\(domains.count) domains" }
            return domains.map(\.domain).joined(separator: ", ")
        }
        return route.network ?? ""
    }

    private func toggleRoute() {
        if route.selected {
            routeViewModel.deselectRoute(route: route)
        } else {
            routeViewModel.selectRoute(route: route)
        }
    }
}

/// The switch drawn on a resource card. It is not focusable itself: the
/// whole card is the button.
struct TVResourceSwitch: View {
    let isOn: Bool
    let isFocused: Bool

    private static let off = Color(red: 0x4A / 255, green: 0x4F / 255, blue: 0x57 / 255)        // #4A4F57
    private static let offFocused = TVPeerPalette.idle                                            // #8A919B

    var body: some View {
        Capsule()
            .fill(isOn ? TVPeerPalette.connecting : (isFocused ? Self.offFocused : Self.off))
            .frame(width: 84, height: 48)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(Color.white)
                    .frame(width: 40, height: 40)
                    .padding(4)
            }
            .animation(.easeInOut(duration: 0.2), value: isOn)
    }
}

/// Shown when the tunnel is down or there is no resource to toggle (board Z04).
struct TVNoNetworksView: View {
    var body: some View {
        TVEmptyStateView(
            title: "No Resources Available",
            message: "It looks like there are no resources that you can connect to."
        )
    }
}



struct TVNetworksView_Previews: PreviewProvider {
    static var previews: some View {
        TVNetworksView()
            .environmentObject(ViewModel())
    }
}

#endif
