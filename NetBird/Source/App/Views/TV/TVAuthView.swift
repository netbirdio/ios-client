//
//  TVAuthView.swift
//  NetBird
//
//  Sign-in screen for tvOS (boards V02, V03).
//  Apple TV has no browser, so the user scans a QR code or opens the
//  verification address on another device and confirms the device code there.
//

import SwiftUI
import CoreImage.CIFilterBuiltins

#if os(tvOS)

struct TVAuthView: View {
    /// The URL users should visit to authenticate.
    let loginURL: String

    /// The user code from the device auth flow. If nil, it is read from the URL.
    var userCode: String?

    @Binding var isPresented: Bool

    /// Called when the user cancels sign-in.
    var onCancel: (() -> Void)?

    /// Called when authentication completes (detected via polling).
    var onComplete: (() -> Void)?

    /// Called when authentication fails (e.g. the device code expired).
    var onError: ((String) -> Void)?

    /// Leaves sign-in for the Change Server screen.
    var onChangeServer: (() -> Void)?

    /// Fetches login diagnostics; the completion gets nil on IPC failure.
    var checkLoginDiagnostics: (@escaping (LoginDiagnostics?) -> Void) -> Void

    private enum Phase: Equatable {
        case waiting
        case expired
        case failed(String)
    }

    private enum Action: Hashable { case changeServer, cancel }

    @State private var pollTimer: Timer?
    @State private var qrCodeImage: UIImage?
    @State private var phase: Phase = .waiting
    @FocusState private var focused: Action?

    var body: some View {
        ZStack {
            TVScreenBackground()

            HStack(alignment: .center, spacing: 100) {
                instructions
                    .frame(maxWidth: .infinity, alignment: .leading)
                codePanel
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 140)
            .padding(.vertical, 60)
        }
        .onAppear {
            generateQRCode()
            if phase == .waiting { startPollingForCompletion() }
            focused = .cancel
        }
        .defaultFocus($focused, .cancel)
        .onDisappear(perform: stopPolling)
        .onChange(of: phase) { _, newPhase in
            if newPhase != .waiting { focused = .cancel }
        }
        .onExitCommand(perform: cancel)
    }

    // MARK: - Left column

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 34) {
            Image("netbird-logo-menu")
                .resizable()
                .scaledToFit()
                .frame(height: 52)

            Text("Scan to Sign In")
                .font(.system(size: 57, weight: .bold))
                .foregroundColor(TVPeerPalette.textPrimary)

            VStack(alignment: .leading, spacing: 18) {
                step(1, "Scan with your phone camera.")
                step(2, "Sign in to your NetBird account.")
                step(3, "Check that the device code matches.")
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Or open on any device")
                    .font(.system(size: 25))
                    .foregroundColor(TVPeerPalette.textSecondary)
                Text(verificationAddress)
                    .font(.system(size: 33, design: .monospaced))
                    .foregroundColor(TVPeerPalette.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }

            HStack(spacing: 20) {
                button("Change server", .changeServer) {
                    stopPolling()
                    onChangeServer?()
                }
                button("Cancel", .cancel, action: cancel)
            }
            .focusSection()
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("\(number).")
                .monospacedDigit()
            Text(text)
        }
        .font(.system(size: 29))
        .foregroundColor(TVPeerPalette.textChip)
    }

    private func button(_ title: String, _ action: Action, action perform: @escaping () -> Void) -> some View {
        TVDialogButton(title: title, isFocused: focused == action, action: perform)
            .fixedSize()
            .focused($focused, equals: action)
    }

    // MARK: - Right column

    private var codePanel: some View {
        VStack(spacing: 30) {
            ZStack {
                qrCode
                    .opacity(phase == .waiting ? 1 : 0.25)

                if phase != .waiting {
                    Text(expiredOverlayText)
                        .font(.system(size: 33, weight: .semibold))
                        .foregroundColor(TVPeerPalette.textPrimary)
                        .multilineTextAlignment(.center)
                        .padding(40)
                        .frame(width: 480, height: 480)
                        .background(
                            RoundedRectangle(cornerRadius: 28)
                                .fill(TVPeerPalette.background.opacity(0.82))
                        )
                }
            }

            if let code = displayUserCode {
                HStack(alignment: .firstTextBaseline, spacing: 18) {
                    Text("Device code:")
                        .font(.system(size: 25))
                        .foregroundColor(TVPeerPalette.textSecondary)
                    Text(code)
                        .font(.system(size: 57, design: .monospaced))
                        .tracking(7)
                        .foregroundColor(TVPeerPalette.textPrimary)
                }
                .opacity(phase == .waiting ? 1 : 0.25)
            }

            status
                .frame(width: 480)
        }
    }

    private var qrCode: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 29)
                .fill(Color.white)
            if let qrImage = qrCodeImage {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(29)
            } else {
                ProgressView().tint(TVPeerPalette.background)
            }
        }
        .frame(width: 480, height: 480)
        .accessibilityLabel("Sign-in QR code")
    }

    @ViewBuilder
    private var status: some View {
        switch phase {
        case .waiting:
            HStack(spacing: 16) {
                ProgressView().tint(TVPeerPalette.textSecondary)
                statusText("Waiting for sign-in...")
            }
        case .expired:
            statusText("The code is no longer valid")
        case .failed(let message):
            Text(message)
                .font(.system(size: 25))
                .foregroundColor(TVSettingsPalette.error)
                .multilineTextAlignment(.center)
        }
    }

    private func statusText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 25))
            .foregroundColor(TVPeerPalette.textSecondary)
    }

    private var expiredOverlayText: String {
        switch phase {
        case .expired: return "Code expired.\nCancel and connect again."
        default: return "Sign-in failed.\nCancel and connect again."
        }
    }

    // MARK: - Helpers

    /// The address to type by hand: the verification URL without its scheme and query.
    private var verificationAddress: String {
        guard let components = URLComponents(string: loginURL), let host = components.host else {
            return loginURL
        }
        let path = components.path == "/" ? "" : components.path
        return host + path
    }

    private var displayUserCode: String? {
        if let code = userCode, !code.isEmpty { return code }
        return extractUserCode(from: loginURL)
    }

    private func cancel() {
        stopPolling()
        onCancel?()
        isPresented = false
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func generateQRCode() {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(loginURL.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        if let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) {
            qrCodeImage = UIImage(cgImage: cgImage)
        }
    }

    /// Reads `user_code` (or, failing that, `code`) from the verification URL.
    private func extractUserCode(from url: String) -> String? {
        guard let items = URLComponents(string: url)?.queryItems else { return nil }
        return items.first { $0.name.lowercased() == "user_code" }?.value
            ?? items.first { $0.name.lowercased() == "code" }?.value
    }

    private static func phase(for error: String) -> Phase {
        error.lowercased().contains("expired") ? .expired : .failed(error)
    }

    /// Polls the extension every 2 seconds until sign-in completes or fails.
    private func startPollingForCompletion() {
        pollTimer?.invalidate()

        let checkDiagnostics = self.checkLoginDiagnostics
        let onCompleteHandler = self.onComplete
        let onErrorHandler = self.onError

        let timer = Timer(timeInterval: 2.0, repeats: true) { timer in
            checkDiagnostics { diag in
                DispatchQueue.main.async {
                    // nil means a transient IPC failure: try again on the next tick.
                    guard let diag = diag, timer.isValid else { return }
                    if let errorMsg = diag.friendlyError {
                        timer.invalidate()
                        self.pollTimer = nil
                        self.phase = TVAuthView.phase(for: errorMsg)
                        onErrorHandler?(errorMsg)
                    } else if diag.isComplete {
                        timer.invalidate()
                        self.pollTimer = nil
                        onCompleteHandler?()
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer

        // Check once right away: the login may already be done.
        checkDiagnostics { diag in
            DispatchQueue.main.async {
                guard diag?.isComplete == true, timer.isValid else { return }
                timer.invalidate()
                self.pollTimer = nil
                onCompleteHandler?()
            }
        }
    }
}

struct TVAuthView_Previews: PreviewProvider {
    static var previews: some View {
        TVAuthView(
            loginURL: "https://app.netbird.io/device?user_code=ABCD-1234",
            isPresented: .constant(true),
            checkLoginDiagnostics: { completion in completion(nil) }
        )
    }
}

#endif
