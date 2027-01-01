//
//  SSHTerminalView.swift
//  NetBird
//
//  The SSH terminal: xterm.js in a WKWebView, the key bar below it, and the
//  prompts a session can pause on. Mirrors the Android client's terminal
//  screen, including when the screen clears, when it does not, and what each
//  state prints.
//
//  The session itself belongs to `SSHSessionRegistry`, so dismissing this view
//  leaves the connection running and re-opening it replays the scrollback.
//

import SwiftUI
import WebKit

#if os(iOS)
import SafariServices

struct SSHTerminalView: View {
    let sessionID: String

    @ObservedObject private var registry = SSHSessionRegistry.shared
    @Environment(\.presentationMode) private var presentationMode

    @StateObject private var terminal = SSHTerminalController()

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                SSHTerminalWebViewHost(controller: terminal)
                    .background(Color.black)

                if terminal.showsReconnectBar {
                    reconnectBar
                }

                SSHKeyboardAccessoryView(
                    ctrlArmed: terminal.ctrlArmed,
                    altArmed: terminal.altArmed,
                    onKey: { terminal.send($0) },
                    onCursor: { terminal.sendCursorKey($0) },
                    onToggleCtrl: { terminal.toggleCtrl() },
                    onToggleAlt: { terminal.toggleAlt() },
                    onCopy: { terminal.copySelection() },
                    onPaste: { terminal.pasteClipboard() }
                )
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(terminal.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    // Leaves the session running, as backing out of the Android
                    // terminal does; the list still offers Disconnect.
                    Button("Done") { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
        .onAppear {
            terminal.bind(sessionID: sessionID, registry: registry)
            // A terminal earns landscape: it roughly doubles the column count,
            // which is what long command lines and full-screen programs need.
            // The session belongs to the registry, not to this view, so it
            // survives the rotation and replays its scrollback afterwards.
            AppOrientation.allowLandscape(true)
        }
        .onDisappear {
            terminal.unbind()
            AppOrientation.allowLandscape(false)
        }
        .sheet(isPresented: $terminal.showsPasswordPrompt) {
            SSHPasswordPrompt(
                target: terminal.target,
                rejected: terminal.passwordRejected,
                onSubmit: { terminal.submitPassword($0) },
                onCancel: { terminal.cancelPrompt() }
            )
        }
        .sheet(isPresented: $terminal.showsHostKeyPrompt) {
            SSHHostKeyPrompt(
                target: terminal.target,
                fingerprint: terminal.hostKeyFingerprint,
                onTrust: { terminal.trustHostKey() },
                onCancel: { terminal.cancelPrompt() }
            )
        }
        .alert("Open this link?", isPresented: $terminal.showsLinkPrompt, presenting: terminal.linkToConfirm) { url in
            Button("Open") { terminal.openLink(url) }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text(url.absoluteString)
        }
        .toast(terminal.toast)
    }

    private var reconnectBar: some View {
        HStack(spacing: 10) {
            Text(terminal.reconnectMessage)
                .font(.system(size: 14))
                .foregroundColor(Color(white: 0.90))
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Reconnect") { terminal.reconnect() }
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.orange)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(red: 0.16, green: 0.13, blue: 0.09))
    }
}

// MARK: - Controller

/// Owns the web view bridge and the terminal-side state for one session.
/// Separate from the session handle on purpose: the session outlives this
/// screen, the xterm instance does not.
@MainActor
final class SSHTerminalController: ObservableObject, SSHSessionListener {

    @Published var showsReconnectBar = false
    @Published var reconnectMessage = ""
    @Published var showsPasswordPrompt = false
    @Published var passwordRejected = false
    @Published var showsHostKeyPrompt = false
    @Published var hostKeyFingerprint = ""
    @Published var ctrlArmed = false
    @Published var altArmed = false
    @Published var toast: String?
    @Published var showsLinkPrompt = false

    private(set) var title = "SSH"
    private(set) var target = ""
    private(set) var linkToConfirm: URL?

    fileprivate weak var webView: SSHTerminalWebView?
    /// What the selection menu on screen was offered for.
    private var selectedText = ""
    private weak var registry: SSHSessionRegistry?
    private var sessionID: String?
    private var handle: SSHSessionHandle? {
        guard let sessionID else { return nil }
        return registry?.handle(id: sessionID)
    }

    /// Set once xterm has reported its size; nothing may be written before.
    private var terminalReady = false
    private var pendingSize: (cols: Int, rows: Int)?

    /// Terminal writes issued before the page finished loading. Attaching to a
    /// session replays its scrollback immediately, and a live session keeps
    /// sending while the web view is still loading, so those bytes arrive
    /// before `window.writeFromHost` exists. Evaluating them then throws and
    /// the output is gone for good, so they wait here instead.
    private var pendingScripts: [String] = []
    /// Caps the queue so a page that never loads cannot grow it without limit;
    /// the oldest go first, as they would have scrolled away anyway.
    private static let maxPendingScripts = 256

    func bind(sessionID: String, registry: SSHSessionRegistry) {
        self.sessionID = sessionID
        self.registry = registry
        guard let handle = registry.handle(id: sessionID) else {
            printStatus(String(localized: "Session not found (it may have been closed)."))
            return
        }
        title = handle.target
        target = handle.target
        handle.attach(self)
        // xterm can report ready before this view's onAppear runs, in which
        // case terminalDidBecomeReady found no session to act on. Replay it
        // here with the size it reported.
        if terminalReady, let size = pendingSize {
            startIfIdle(handle: handle, cols: size.cols, rows: size.rows)
        }
    }

    func unbind() {
        handle?.detach(self)
    }

    // MARK: Web view bridge

    func terminalDidBecomeReady(cols: Int, rows: Int) {
        terminalReady = true
        pendingSize = (cols, rows)
        flushPendingScripts()
        guard let handle else {
            printStatus(String(localized: "Session not found (it may have been closed)."))
            return
        }
        startIfIdle(handle: handle, cols: cols, rows: rows)
    }

    /// Dials a session that has never been connected. A session restored from
    /// the store arrives closed with nothing to replay, and this is where it
    /// gets its first dial, now that the grid size is known. One that is already
    /// dialling, connected, or closed with output to read is left alone: the
    /// reconnect bar is what redials those.
    private func startIfIdle(handle: SSHSessionHandle, cols: Int, rows: Int) {
        handle.resize(cols: cols, rows: rows)
        guard handle.state == .closed,
              !handle.hasScrollback,
              handle.stateMessage.isEmpty,
              !handle.hasEverConnected else { return }
        handle.open(cols: cols, rows: rows)
    }

    func terminalDidResize(cols: Int, rows: Int) {
        pendingSize = (cols, rows)
        handle?.resize(cols: cols, rows: rows)
    }

    /// Input from xterm. An armed Ctrl folds a letter into its control code, as
    /// a hardware keyboard would.
    func terminalDidInput(_ text: String) {
        var payload = Data(text.utf8)
        if ctrlArmed, payload.count == 1 {
            let b = payload[0]
            if b >= UInt8(ascii: "a"), b <= UInt8(ascii: "z") {
                payload = Data([b - UInt8(ascii: "a") + 1])
            } else if b >= UInt8(ascii: "A"), b <= UInt8(ascii: "Z") {
                payload = Data([b - UInt8(ascii: "A") + 1])
            }
            ctrlArmed = false
            syncModifierArmed()
        }
        send(payload)
    }

    // MARK: Keys

    /// Sends bytes, applying an armed Alt as the ESC prefix a terminal expects.
    func send(_ data: Data) {
        guard !data.isEmpty else { return }
        var payload = data
        if altArmed {
            payload = Data([0x1b]) + payload
            altArmed = false
            syncModifierArmed()
        }
        handle?.write(payload)
    }

    /// Arrow keys go through the page rather than straight to the session: only
    /// xterm knows whether the application asked for application cursor keys
    /// mode, and the sequence differs between the two. The page routes the
    /// chosen sequence back through the input bridge, so armed modifiers apply
    /// the same way as to typed characters.
    func sendCursorKey(_ ch: Character) {
        evaluate("window.sendCursorKey('\(ch)');")
    }

    func toggleCtrl() {
        ctrlArmed.toggle()
        syncModifierArmed()
    }

    func toggleAlt() {
        altArmed.toggle()
        syncModifierArmed()
    }

    /// Mirrors the armed state into the page, which needs it to know when a
    /// letter must be pulled out of a keyboard's pending word composition
    /// instead of waiting for a commit that may never come.
    private func syncModifierArmed() {
        evaluate("window.setModifierArmed(\(ctrlArmed || altArmed));")
    }

    func copySelection() {
        webView?.evaluateJavaScript("window.getTerminalSelection ? window.getTerminalSelection() : ''") { [weak self] value, _ in
            Task { @MainActor in self?.copyText(value as? String ?? "") }
        }
    }

    /// Puts text on the clipboard, or says why there is nothing to put there.
    private func copyText(_ text: String) {
        guard !text.isEmpty else {
            show(toast: String(localized: "Select text in the terminal first"))
            return
        }
        UIPasteboard.general.string = text
        show(toast: String(localized: "Copied to clipboard"))
    }

    /// Sends the clipboard text through xterm's paste path so bracketed paste
    /// is honoured when the remote program asked for it.
    func pasteClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            show(toast: String(localized: "Clipboard is empty"))
            return
        }
        guard let encoded = try? JSONEncoder().encode(text),
              let literal = String(data: encoded, encoding: .utf8) else { return }
        evaluate("window.pasteText(\(literal));")
    }

    // MARK: Selection

    /// A long press took hold of a word or link. The tick says so before the
    /// finger moves on to stretch the selection.
    func terminalDidStartSelection() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// Offers what can be done with a finished selection, next to it. The text
    /// is empty for a long press on blank space, which still takes a paste.
    func terminalDidSelect(_ text: String, rect: CGRect) {
        selectedText = text
        var items: [SSHTerminalWebView.MenuItem] = []
        if !text.isEmpty {
            items.append(.copy)
        }
        if Self.link(from: text) != nil {
            items.append(.openLink)
        }
        if UIPasteboard.general.hasStrings {
            items.append(.paste)
        }
        guard !items.isEmpty else {
            webView?.hideMenu()
            return
        }
        webView?.showMenu(items, at: rect)
    }

    /// The page dropped the selection, on a new touch or because it is gone.
    func terminalDidClearSelection() {
        webView?.hideMenu()
    }

    /// An OSC 8 hyperlink was tapped. Its label can say anything, so the real
    /// target is shown and confirmed before it opens.
    func terminalDidActivateLink(_ address: String) {
        guard let url = Self.link(from: address) else { return }
        confirmLink(url)
    }

    /// Carries out the item picked from the selection menu.
    fileprivate func performMenuItem(_ item: SSHTerminalWebView.MenuItem) {
        switch item {
        case .copy:
            copyText(selectedText)
        case .openLink:
            guard let url = Self.link(from: selectedText) else { return }
            // An address pieced together from several rows is not what any one
            // of them shows, so it is confirmed like a hidden target.
            if selectedText.trimmingCharacters(in: .whitespacesAndNewlines).contains("\n") {
                confirmLink(url)
            } else {
                openLink(url)
            }
        case .paste:
            pasteClipboard()
        }
    }

    /// Drops the highlight once the user is done with the selection menu.
    fileprivate func clearSelection() {
        evaluate("window.clearTerminalSelection && window.clearTerminalSelection();")
    }

    /// Hands a link to the system, which picks the browser or the app for it.
    func openLink(_ url: URL) {
        UIApplication.shared.open(url)
    }

    /// Shows the full address and opens it only once the user agrees.
    private func confirmLink(_ url: URL) {
        linkToConfirm = url
        showsLinkPrompt = true
    }

    /// The http(s) address a selection spells out, if it is one and nothing
    /// else. A link the remote program broke over several rows is selected
    /// with the line breaks in it, so the rows are joined; whitespace left
    /// after that means text that merely contains a link.
    private static func link(from text: String) -> URL? {
        let joined = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined()
        guard joined.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: joined),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    // MARK: Prompts

    func submitPassword(_ password: String) {
        showsPasswordPrompt = false
        handle?.retryWithPassword(password)
    }

    func trustHostKey() {
        showsHostKeyPrompt = false
        handle?.retryWithHostKeyTrust(hostKeyFingerprint)
    }

    /// Cancelling ends the session; otherwise it would be parked waiting for an
    /// answer with no way forward.
    func cancelPrompt() {
        showsPasswordPrompt = false
        showsHostKeyPrompt = false
        handle?.cancelPrompt()
    }

    func reconnect() {
        guard let sessionID, let registry else { return }
        let size = pendingSize
        if !registry.reconnect(id: sessionID, cols: size?.cols, rows: size?.rows) {
            printStatus(String(localized: "NetBird is not running"))
        }
    }

    // MARK: SSHSessionListener

    nonisolated func sshSessionDidReplayScrollback(_ data: Data) {
        Task { @MainActor in
            self.clearTerminal()
            self.replay(data)
        }
    }

    nonisolated func sshSessionDidReceive(_ data: Data) {
        Task { @MainActor in self.write(data) }
    }

    nonisolated func sshSessionDidChangeState(_ state: SSHSessionState, message: String) {
        Task { @MainActor in self.apply(state: state, message: message) }
    }

    private func apply(state: SSHSessionState, message: String) {
        switch state {
        case .connecting:
            // A reconnect starts here rather than in the create path, so this
            // is the only notice the user gets for it.
            if let handle { printStatus(String(localized: "Connecting to \(handle.target) …")) }
            showsReconnectBar = false

        case .connected:
            // Drop the connect chatter so the prompt starts clean, but only on
            // the very first connect: a reconnect keeps the earlier output so
            // it stays scrollable, and a re-attach would otherwise wipe the
            // history it just restored.
            if terminalReady, let handle, !handle.hasEverConnected {
                clearTerminal()
            }
            showsReconnectBar = false
            // A sign-in page still up has nothing left to do. The extension
            // says so itself once the token is in; this covers a signal that
            // did not make it across.
            SSHAuthBrowser.dismiss()

        case .needsPassword:
            guard !showsPasswordPrompt else { return }
            passwordRejected = !message.isEmpty
            // Only a rejection is worth a terminal line, since it stays
            // readable in the scrollback afterwards. The plain request needs
            // none: the prompt on screen already says it.
            if passwordRejected { printStatus(String(localized: "Wrong password")) }
            showsHostKeyPrompt = false
            showsPasswordPrompt = true

        case .needsHostKeyConfirm:
            guard !showsHostKeyPrompt else { return }
            hostKeyFingerprint = message
            showsPasswordPrompt = false
            showsHostKeyPrompt = true

        case .closed:
            let text = message.isEmpty
                ? String(localized: "Session closed")
                : String(localized: "Session closed: \(message)")
            printStatus(text)
            reconnectMessage = text
            showsReconnectBar = true
            SSHAuthBrowser.dismiss()

        case .error:
            let text = String(localized: "Error: \(message)")
            printStatus(text)
            reconnectMessage = text
            showsReconnectBar = true
            SSHAuthBrowser.dismiss()
        }
    }

    // MARK: Terminal writes

    private func write(_ data: Data) {
        evaluate("window.writeFromHost('\(data.base64EncodedString())');")
    }

    /// Shows the scrollback without letting xterm's answers to the terminal
    /// queries in it reach the session as input.
    private func replay(_ data: Data) {
        evaluate("window.replayFromHost('\(data.base64EncodedString())');")
    }

    private func clearTerminal() {
        evaluate("window.resetTerminal && window.resetTerminal();")
    }

    /// Server errors arrive with newlines in them, which a hand-rolled escape
    /// turns into a broken statement that drops the status line entirely, so
    /// the text is JSON-encoded rather than quoted by hand.
    private func printStatus(_ text: String) {
        guard let encoded = try? JSONEncoder().encode(text),
              let literal = String(data: encoded, encoding: .utf8) else { return }
        evaluate("window.printStatus(\(literal));")
    }

    private func evaluate(_ script: String) {
        guard terminalReady else {
            if pendingScripts.count >= Self.maxPendingScripts {
                pendingScripts.removeFirst()
            }
            pendingScripts.append(script)
            return
        }
        webView?.evaluateJavaScript(script)
    }

    /// Replays what arrived before the page was ready, in order.
    private func flushPendingScripts() {
        let queued = pendingScripts
        pendingScripts.removeAll()
        for script in queued {
            webView?.evaluateJavaScript(script)
        }
    }

    private func show(toast message: String) {
        toast = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toast == message { toast = nil }
        }
    }
}

// MARK: - Web view

/// Hosts xterm.js in a WKWebView and bridges it to the controller.
/// JS -> Swift: WKScriptMessageHandler, under the names in `messageNames`.
/// Swift -> JS: evaluateJavaScript against the `window.*` functions terminal.html defines.
private struct SSHTerminalWebViewHost: UIViewRepresentable {
    let controller: SSHTerminalController

    private static let messageNames = [
        "terminalReady", "terminalInput", "terminalResize",
        "terminalSelectionStarted", "terminalSelection", "terminalSelectionCleared",
        "terminalOpenLink",
    ]

    func makeUIView(context: Context) -> SSHTerminalWebView {
        let contentController = WKUserContentController()
        for name in Self.messageNames {
            contentController.add(context.coordinator, name: name)
        }

        let config = WKWebViewConfiguration()
        config.userContentController = contentController

        let webView = SSHTerminalWebView(frame: .zero, configuration: config)
        webView.controller = controller
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = false
        webView.backgroundColor = .black
        // The page handles the keyboard inset itself by refitting xterm to the
        // shrunken view; letting the web view scroll instead would slide the
        // grid out from under the cursor.
        webView.scrollView.isScrollEnabled = false

        if let url = Bundle.main.url(forResource: "terminal", withExtension: "html", subdirectory: "Terminal") {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }

        controller.webView = webView
        return webView
    }

    func updateUIView(_ uiView: SSHTerminalWebView, context: Context) {}

    static func dismantleUIView(_ uiView: SSHTerminalWebView, coordinator: Coordinator) {
        uiView.hideMenu()
        // Script handlers retain the coordinator, which retains the controller;
        // without this the whole terminal leaks on every dismissal.
        for name in messageNames {
            uiView.configuration.userContentController.removeScriptMessageHandler(forName: name)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        private let controller: SSHTerminalController

        init(controller: SSHTerminalController) {
            self.controller = controller
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            switch message.name {
            case "terminalReady":
                guard let cols = body["cols"] as? Int, let rows = body["rows"] as? Int else { return }
                Task { @MainActor in controller.terminalDidBecomeReady(cols: cols, rows: rows) }

            case "terminalInput":
                guard let text = body["data"] as? String else { return }
                Task { @MainActor in controller.terminalDidInput(text) }

            case "terminalResize":
                guard let cols = body["cols"] as? Int, let rows = body["rows"] as? Int else { return }
                Task { @MainActor in controller.terminalDidResize(cols: cols, rows: rows) }

            case "terminalSelectionStarted":
                Task { @MainActor in controller.terminalDidStartSelection() }

            case "terminalSelection":
                guard let text = body["text"] as? String,
                      let x = body["x"] as? Double, let y = body["y"] as? Double,
                      let width = body["width"] as? Double, let height = body["height"] as? Double else { return }
                let rect = CGRect(x: x, y: y, width: width, height: height)
                Task { @MainActor in controller.terminalDidSelect(text, rect: rect) }

            case "terminalSelectionCleared":
                Task { @MainActor in controller.terminalDidClearSelection() }

            case "terminalOpenLink":
                guard let address = body["url"] as? String else { return }
                Task { @MainActor in controller.terminalDidActivateLink(address) }

            default:
                break
            }
        }
    }
}

// MARK: - Selection menu

/// The terminal's web view, with the menu for a touch selection. The page
/// selects inside xterm, which the system knows nothing about, so the menu a
/// web view shows for selected text never appears and this one stands in.
private final class SSHTerminalWebView: WKWebView {
    enum MenuItem: CaseIterable {
        case copy, openLink, paste

        var title: String {
            switch self {
            case .copy: return String(localized: "Copy")
            case .openLink: return String(localized: "Open link")
            case .paste: return String(localized: "Paste")
            }
        }
    }

    weak var controller: SSHTerminalController?

    private var menuItems: [MenuItem] = []
    private var menuRect = CGRect.zero
    private var menuVisible = false
    /// The UIEditMenuInteraction, which a stored property cannot name while
    /// the app still deploys to iOS 15.
    private var editMenuStorage: Any?
    private var observesLegacyMenu = false

    /// Shows the menu next to a rect the page measured.
    func showMenu(_ items: [MenuItem], at pageRect: CGRect) {
        let wasVisible = menuVisible
        menuItems = items
        // The page is neither zoomed nor scrolled, so its coordinates are the
        // scroll view's content coordinates. Going through the scroll view
        // keeps the menu in place should WebKit shift the content for the
        // keyboard.
        menuRect = scrollView.convert(pageRect, to: self)
        menuVisible = true
        if #available(iOS 16.0, *) {
            presentEditMenu(updating: wasVisible)
        } else {
            presentLegacyMenu()
        }
    }

    /// Takes the menu down without reporting it as dismissed by the user.
    func hideMenu() {
        guard menuVisible else { return }
        menuVisible = false
        if #available(iOS 16.0, *) {
            editMenu.dismissMenu()
        } else {
            UIMenuController.shared.hideMenu()
        }
    }

    /// The user closed the menu, by picking an item or by tapping elsewhere.
    @objc private func terminalMenuDidClose() {
        guard menuVisible else { return }
        menuVisible = false
        controller?.clearSelection()
    }

    // MARK: iOS 16 and later

    @available(iOS 16.0, *)
    private var editMenu: UIEditMenuInteraction {
        if let interaction = editMenuStorage as? UIEditMenuInteraction {
            return interaction
        }
        let interaction = UIEditMenuInteraction(delegate: self)
        addInteraction(interaction)
        editMenuStorage = interaction
        return interaction
    }

    @available(iOS 16.0, *)
    private func presentEditMenu(updating: Bool) {
        if updating {
            editMenu.reloadVisibleMenu()
            editMenu.updateVisibleMenuPosition(animated: false)
            return
        }
        let anchor = CGPoint(x: menuRect.midX, y: menuRect.midY)
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: anchor))
    }

    // MARK: iOS 15

    /// UIMenuController builds its menu by asking the responder chain, which
    /// starts at the first responder. That is WebKit's content view while the
    /// keyboard is up, and nothing before it first came up.
    private func presentLegacyMenu() {
        if !observesLegacyMenu {
            observesLegacyMenu = true
            NotificationCenter.default.addObserver(self, selector: #selector(terminalMenuDidClose),
                                                   name: UIMenuController.didHideMenuNotification, object: nil)
        }
        if !scrollView.subviews.contains(where: { $0.isFirstResponder }) {
            becomeFirstResponder()
        }
        let menu = UIMenuController.shared
        menu.menuItems = menuItems.map { UIMenuItem(title: $0.title, action: legacyAction(for: $0)) }
        menu.showMenu(from: self, rect: menuRect)
    }

    /// UIMenuController names its items by selector, one per item here.
    private func legacyAction(for item: MenuItem) -> Selector {
        switch item {
        case .copy: return #selector(terminalMenuCopy(_:))
        case .openLink: return #selector(terminalMenuOpenLink(_:))
        case .paste: return #selector(terminalMenuPaste(_:))
        }
    }

    @objc private func terminalMenuCopy(_ sender: Any?) {
        controller?.performMenuItem(.copy)
    }

    @objc private func terminalMenuOpenLink(_ sender: Any?) {
        controller?.performMenuItem(.openLink)
    }

    @objc private func terminalMenuPaste(_ sender: Any?) {
        controller?.performMenuItem(.paste)
    }

    /// Answers UIMenuController on iOS 15: the terminal's items while its menu
    /// is up, and none of the web view's own next to them.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if #available(iOS 16.0, *) {
            return super.canPerformAction(action, withSender: sender)
        }
        if let item = MenuItem.allCases.first(where: { legacyAction(for: $0) == action }) {
            return menuVisible && menuItems.contains(item)
        }
        return !menuVisible && super.canPerformAction(action, withSender: sender)
    }
}

@available(iOS 16.0, *)
extension SSHTerminalWebView: UIEditMenuInteractionDelegate {
    func editMenuInteraction(_ interaction: UIEditMenuInteraction,
                             menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        UIMenu(children: menuItems.map { item in
            UIAction(title: item.title) { [weak self] _ in
                self?.controller?.performMenuItem(item)
            }
        })
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction,
                             targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        menuRect
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction,
                             willDismissMenuFor configuration: UIEditMenuConfiguration,
                             animator: UIEditMenuInteractionAnimating) {
        terminalMenuDidClose()
    }
}

// MARK: - Prompts

/// Asks for a password once the server has told us the NetBird key is not
/// enough. Reached only from the `needsPassword` state.
private struct SSHPasswordPrompt: View {
    let target: String
    let rejected: Bool
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    @State private var password = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationView {
            Form {
                Section {
                    SecureField("Password", text: $password)
                        .focused($focused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { onSubmit(password) }
                } header: {
                    // The title says what is being asked, so this line only has
                    // to name the target. A rejection replaces it, because the
                    // reason matters more than repeating the target.
                    if rejected {
                        Text("The password was rejected. Try again.")
                    } else {
                        Text(verbatim: target)
                    }
                }
            }
            .navigationTitle("Password required")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") { onSubmit(password) }
                }
            }
        }
        .onAppear { focused = true }
    }
}

/// Shows the presented host-key fingerprint for a regular server and, on
/// confirmation, retries with it trusted. Only regular (non-NetBird) servers
/// reach this: NetBird peers verify against the peer registry.
private struct SSHHostKeyPrompt: View {
    let target: String
    let fingerprint: String
    let onTrust: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationView {
            Form {
                Section {
                    // Selectable so the value can be compared out of band.
                    Text(fingerprint)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundColor(Color("TextPrimary"))
                        .textSelection(.enabled)
                } header: {
                    Text("The server \(target) is not yet trusted. Verify its fingerprint before connecting:")
                        .textCase(nil)
                }
            }
            .navigationTitle("Unknown host key")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Trust", action: onTrust)
                }
            }
        }
    }
}

// MARK: - Browser sign-in

/// Shows the sign-in page a NetBird SSH server asks for, inside the app, and
/// takes it down again once the sign-in is over — what the Custom Tab does on
/// Android. Handing the address to Safari instead left the user in another app
/// with nothing to bring them back.
///
/// Presented from whatever is on top rather than from a view: the request
/// comes from the extension and can arrive with the terminal, a prompt, or
/// only the session list on screen.
@MainActor
enum SSHAuthBrowser {
    private static weak var browser: SFSafariViewController?

    private static let presentAttempts = 8
    private static let retryDelay: UInt64 = 400_000_000

    static func present(_ url: URL) {
        // SFSafariViewController raises an exception for anything else.
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            AppLogger.shared.log("SSHAuthBrowser: not a web address, ignoring it")
            return
        }
        if let current = browser, current.presentingViewController != nil {
            browser = nil
            current.dismiss(animated: false) {
                Task { @MainActor in show(url, attemptsLeft: presentAttempts) }
            }
            return
        }
        show(url, attemptsLeft: presentAttempts)
    }

    static func dismiss() {
        guard let current = browser else { return }
        browser = nil
        current.dismiss(animated: true)
    }

    /// The request often lands while the terminal is still sliding in, and a
    /// presentation started during another one is dropped without a word, so
    /// this waits the transition out.
    private static func show(_ url: URL, attemptsLeft: Int) {
        guard let top = topViewController() else {
            UIApplication.shared.open(url)
            return
        }
        if top.isBeingPresented || top.isBeingDismissed || top.transitionCoordinator != nil {
            guard attemptsLeft > 0 else {
                UIApplication.shared.open(url)
                return
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: retryDelay)
                show(url, attemptsLeft: attemptsLeft - 1)
            }
            return
        }
        let safari = SFSafariViewController(url: url)
        safari.dismissButtonStyle = .cancel
        browser = safari
        top.present(safari, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}

// MARK: - Toast

private struct ToastModifier: ViewModifier {
    let message: String?

    func body(content: Content) -> some View {
        ZStack {
            content
            if let message {
                VStack {
                    Spacer()
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Color.black.opacity(0.8)))
                        .padding(.bottom, 120)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: message)
    }
}

extension View {
    func toast(_ message: String?) -> some View {
        modifier(ToastModifier(message: message))
    }
}

#endif
