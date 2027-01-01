import Foundation

/// What a tap on the widget's toggle does. Kept apart from the views so the
/// order of the cases can be unit tested.
enum WidgetTapAction: Equatable {
    /// Open the app to log in.
    case openLogin
    /// Open the app to set up and connect.
    case openConnect
    /// Open the app to disconnect, so the app can ask about On Demand first.
    case openDisconnect
    /// Mid-transition: show progress, no tap.
    case progress
    /// Connect or disconnect in place.
    case toggle(connect: Bool)

    static func resolve(
        isConnected: Bool,
        isTransitioning: Bool,
        needsAppSetup: Bool,
        loginRequired: Bool,
        onDemandEnabled: Bool
    ) -> WidgetTapAction {
        if loginRequired && !isConnected {
            // Even while transitioning, so the user is never stuck on a spinner
            // waiting for re-auth.
            return .openLogin
        }
        if isTransitioning {
            return .progress
        }
        if needsAppSetup && !isConnected {
            return .openConnect
        }
        if isConnected && onDemandEnabled {
            // A stop in place leaves the On Demand rules armed and iOS starts the
            // tunnel again. The app's disconnect offers to turn On Demand off.
            return .openDisconnect
        }
        return .toggle(connect: !isConnected)
    }
}
