import SwiftUI
import AppIntents

/// Resolves what the widget's action area should show based on VPN state.
/// Extracts the shared transitioning / needsSetup / normal branching logic
/// so Small and Medium views stay focused on layout.
@available(iOS 17.0, *)
struct WidgetActionButton<TransitionContent: View, Label: View>: View {
    let entry: VPNStatusEntry
    let transitionContent: () -> TransitionContent
    let label: (_ isConnected: Bool) -> Label

    var body: some View {
        switch entry.tapAction {
        case .openLogin:
            openAppLink(url: WidgetConstants.deepLinkLogin) {
                label(false)
            }
        case .progress:
            transitionContent()
        case .openConnect:
            // VPN profile not configured yet — open the app for initial setup.
            openAppLink(url: WidgetConstants.deepLinkConnect) {
                label(false)
            }
        case .openDisconnect:
            openAppLink(url: WidgetConstants.deepLinkDisconnect) {
                label(true)
            }
        case .toggle(let connect):
            Button(intent: ToggleVPNIntent(action: connect ? "connect" : "disconnect")) {
                label(!connect)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func openAppLink<Content: View>(
        url: URL?,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if let url {
            Link(destination: url, label: content)
        } else {
            content()
        }
    }
}
