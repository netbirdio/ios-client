//
//  FilesViewModel.swift
//  NetBird
//
//  Application-side view of the file drop state. All reads and writes go
//  through the extension when its provider session answers, since the engine
//  and the authoritative transfer state live there; when the extension is not
//  running (tunnel down), the same persisted state is read directly through
//  NetBirdSDK so history and settings stay visible offline.
//

#if os(iOS)

import Foundation
import Combine
import UIKit
import NetBirdSDK
import UniformTypeIdentifiers

class FilesViewModel: ObservableObject {

    /// One instance backs the Files tab, the send sheet, the settings screen and
    /// the notification actions, so they share a single poller and one view of
    /// the receiving mode instead of each holding a copy that drifts.
    static let shared = FilesViewModel()

    @Published var transfers: [FileDropTransferInfo] = []
    @Published var searchText: String = ""
    @Published var mode: FileDropMode = .ask

    private weak var adapter: NetworkExtensionAdapter?
    private var timer: Timer?
    private var polling = false
    /// Screens currently asking for fresh data. Two tabs can overlap while the
    /// TabView swaps them, so one leaving must not stop the other's polling.
    private var pollers = 0
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var queuedAnswers: [(verb: String, id: String)] = []
    private let directQueue = DispatchQueue(label: "io.netbird.filedrop.direct")

    static let outboxSubdir = "filedrop-outbox"

    init() {
        observeLifecycle()
        observeExtensionChanges()
    }

    deinit {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            CFNotificationName(GlobalConstants.darwinNotificationFileDropChanged as CFString),
            nil
        )
    }

    func bind(adapter: NetworkExtensionAdapter) {
        self.adapter = adapter

        let queued = queuedAnswers
        queuedAnswers = []
        for answer in queued {
            action(answer.verb, id: answer.id)
        }
    }

    // MARK: - Derived rows

    var filteredTransfers: [FileDropTransferInfo] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return transfers }
        return transfers.filter { matches($0, query: query) }
    }

    /// Incoming offers waiting for an answer, pinned above the log.
    var pendingOffers: [FileDropTransferInfo] {
        filteredTransfers.filter { $0.isAnswerable }
    }

    /// Every incoming offer waiting for an answer, regardless of the search.
    var unansweredOffers: [FileDropTransferInfo] {
        transfers.filter { $0.isAnswerable }
    }

    /// The transfer log grouped by day, newest first, offers excluded.
    var dayGroups: [(label: String, items: [FileDropTransferInfo])] {
        var groups: [(label: String, items: [FileDropTransferInfo])] = []
        for transfer in filteredTransfers where !transfer.isAnswerable {
            let label = FilesViewModel.dayLabel(for: transfer.createdAt)
            if let last = groups.indices.last, groups[last].label == label {
                groups[last].items.append(transfer)
            } else {
                groups.append((label: label, items: [transfer]))
            }
        }
        return groups
    }

    private func matches(_ transfer: FileDropTransferInfo, query: String) -> Bool {
        if transfer.peerName.lowercased().contains(query) { return true }
        if transfer.isText && !transfer.secret && transfer.text.lowercased().contains(query) { return true }
        return transfer.entries.contains { $0.lowercased().contains(query) }
    }

    static func dayLabel(for date: Date?) -> String {
        guard let date = date else {
            return NSLocalizedString("file_drop_group_earlier", value: "Earlier", comment: "")
        }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return NSLocalizedString("file_drop_group_today", value: "Today", comment: "")
        }
        if calendar.isDateInYesterday(date) {
            return NSLocalizedString("file_drop_group_yesterday", value: "Yesterday", comment: "")
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        return formatter.string(from: date)
    }

    // MARK: - Refresh & polling

    func refresh() {
        if let adapter = adapter {
            adapter.fileDropTransfers { [weak self] list in
                if let list = list {
                    DispatchQueue.main.async { self?.apply(list) }
                } else {
                    self?.refreshDirect()
                }
            }
        } else {
            refreshDirect()
        }
        cleanupOutbox()
    }

    private func apply(_ list: [FileDropTransferInfo]) {
        transfers = list
        relocateReceived(list)
        scheduleTick()
    }

    func refreshMode() {
        if let adapter = adapter {
            adapter.fileDropGetMode { [weak self] value in
                if let value = value, let mode = FileDropMode(rawValue: value) {
                    DispatchQueue.main.async { self?.mode = mode }
                } else {
                    self?.refreshModeDirect()
                }
            }
        } else {
            refreshModeDirect()
        }
    }

    func setMode(_ newMode: FileDropMode) {
        mode = newMode
        if let adapter = adapter {
            adapter.fileDropSetMode(newMode.rawValue) { [weak self] ok in
                if !ok {
                    self?.setModeDirect(newMode)
                }
            }
        } else {
            setModeDirect(newMode)
        }
    }

    /// The extension announces offers and outcomes (see
    /// `observeExtensionChanges`), so only a transfer still under way is
    /// polled, to move its progress bar and catch the step from pending to
    /// transferring. An idle log is not polled at all, and nothing is polled
    /// outside the foreground.
    private static let activeInterval: TimeInterval = 2

    func startPolling() {
        pollers += 1
        polling = true
        refresh()
        refreshMode()
        scheduleTick()
    }

    func stopPolling() {
        pollers = max(0, pollers - 1)
        guard pollers == 0 else { return }
        polling = false
        timer?.invalidate()
        timer = nil
    }

    private func scheduleTick() {
        timer?.invalidate()
        guard polling else { return }

        guard transfers.contains(where: { !$0.isTerminal }) else { return }

        timer = Timer.scheduledTimer(withTimeInterval: FilesViewModel.activeInterval, repeats: false) { [weak self] _ in
            self?.refresh()
            self?.scheduleTick()
        }
    }

    /// Reads the list back when the extension announces a change, while some
    /// screen is showing it. The observer holds an unretained pointer, which is
    /// safe for the shared instance and released in deinit otherwise.
    private func observeExtensionChanges() {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                Unmanaged<FilesViewModel>.fromOpaque(observer).takeUnretainedValue().extensionChanged()
            },
            GlobalConstants.darwinNotificationFileDropChanged as CFString,
            nil,
            .deliverImmediately
        )
    }

    func extensionChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.polling else { return }
            self.refresh()
        }
    }

    /// Backgrounding only parks the timer; `polling` stays set so returning to
    /// the foreground resumes without the screen having to reappear.
    private func observeLifecycle() {
        let center = NotificationCenter.default

        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main) { [weak self] _ in
                self?.timer?.invalidate()
                self?.timer = nil
            })

        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main) { [weak self] _ in
                guard let self = self, self.polling else { return }
                self.refresh()
                self.scheduleTick()
            })
    }

    // MARK: - Actions

    func accept(_ transfer: FileDropTransferInfo) { accept(id: transfer.id) }
    func decline(_ transfer: FileDropTransferInfo) { decline(id: transfer.id) }
    func stop(_ transfer: FileDropTransferInfo) { action("Stop", id: transfer.id) }
    func remove(_ transfer: FileDropTransferInfo) { action("Remove", id: transfer.id) }

    /// Answering by ID alone: a notification action carries the transfer ID and
    /// nothing else, and the log may not even be loaded when it arrives.
    func accept(id: String) { action("Accept", id: id) }
    func decline(id: String) { action("Decline", id: id) }

    /// A notification action can land before the app has an adapter at all, on
    /// a cold launch straight into Accept. Those answers wait for the binding
    /// instead of falling back to a second handle on the same store, which the
    /// running engine would never see.
    func answerFromNotification(verb: String, id: String) {
        guard adapter != nil else {
            queuedAnswers.append((verb: verb, id: id))
            return
        }
        action(verb, id: id)
    }

    private func action(_ verb: String, id: String) {
        if let adapter = adapter {
            adapter.fileDropAction(verb, id: id) { [weak self] ok in
                if !ok {
                    self?.actionDirect(verb, id: id)
                } else {
                    self?.refresh()
                }
            }
        } else {
            actionDirect(verb, id: id)
        }
    }

    // MARK: - Sending

    /// Starts a transfer through the extension and reports the transfer ID the
    /// row can follow. Sending needs the engine, so there is no direct path.
    func send(_ request: FileDropSendRequest, completion: @escaping (Result<String, Error>) -> Void) {
        guard let adapter = adapter else {
            completion(.failure(FilesError.notRunning))
            return
        }
        adapter.fileDropSend(request) { response in
            DispatchQueue.main.async {
                guard let response = response else {
                    completion(.failure(FilesError.notRunning))
                    return
                }
                if !response.error.isEmpty {
                    completion(.failure(FilesError.sendFailed(response.error)))
                    return
                }
                completion(.success(response.transferID))
            }
        }
    }

    enum FilesError: LocalizedError {
        case notRunning
        case sendFailed(String)
        case unreadable

        var errorDescription: String? {
            switch self {
            case .notRunning:
                return NSLocalizedString("file_drop_share_not_running", value: "NetBird is not running", comment: "")
            case .sendFailed(let message):
                return message
            case .unreadable:
                return NSLocalizedString("file_drop_share_unreadable", value: "The selected files could not be read", comment: "")
            }
        }
    }

    // MARK: - Outgoing staging

    /// Copies the picked files into the shared outbox so the extension can read
    /// them by path for as long as the upload runs: the picker's own access to
    /// the originals ends with the sheet, and the extension could never reach
    /// them anyway. Files picked from different folders can share a name; each
    /// gets its own.
    static func stageFiles(_ urls: [URL], into outbox: URL? = outboxURL()) -> [FileDropSendFile] {
        guard let outbox else { return [] }
        let batchDir = outbox.appendingPathComponent(UUID().uuidString, isDirectory: true)

        let fileManager = FileManager.default
        guard (try? fileManager.createDirectory(at: batchDir, withIntermediateDirectories: true)) != nil else {
            return []
        }

        var staged: [FileDropSendFile] = []
        var taken: Set<String> = []
        for url in urls {
            let secured = url.startAccessingSecurityScopedResource()
            defer { if secured { url.stopAccessingSecurityScopedResource() } }

            let name = uniqueName(url.lastPathComponent, taken: taken)
            let destination = batchDir.appendingPathComponent(name)
            do {
                try fileManager.copyItem(at: url, to: destination)
            } catch {
                continue
            }
            taken.insert(name.lowercased())

            let attrs = try? fileManager.attributesOfItem(atPath: destination.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            staged.append(FileDropSendFile(
                name: name,
                size: size,
                contentType: contentType(for: url),
                path: destination.path
            ))
        }
        return staged
    }

    /// Numbers a name that is already in `taken`: `photo (1).jpg`. `taken`
    /// holds lowercased names, so two copies never meet on a file system that
    /// ignores case. A long name is shortened to fit the number, as the sender
    /// refuses a transfer with a name over 255 bytes.
    static func uniqueName(_ name: String, taken: Set<String>) -> String {
        let ext = (name as NSString).pathExtension
        var candidate = name
        var counter = 1
        while taken.contains(candidate.lowercased()) {
            var base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
            let suffix = ext.isEmpty ? " (\(counter))" : " (\(counter)).\(ext)"
            while !base.isEmpty, base.utf8.count + suffix.utf8.count > 255 {
                base.removeLast()
            }
            candidate = base + suffix
            counter += 1
        }
        return candidate
    }

    static func outboxURL() -> URL? {
        sharedContainerURL()?.appendingPathComponent(outboxSubdir, isDirectory: true)
    }

    static func contentType(for url: URL) -> String {
        if let type = UTType(filenameExtension: url.pathExtension),
           let mime = type.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    /// Staged copies must outlive the sheet that created them, so they are
    /// swept by age instead of on dismiss: a day is far beyond any plausible
    /// transfer, while a crashed send never strands its copies forever.
    private func cleanupOutbox() {
        directQueue.async {
            guard let outbox = FilesViewModel.outboxURL() else { return }
            let fileManager = FileManager.default
            guard let entries = try? fileManager.contentsOfDirectory(
                at: outbox, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }

            let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
            for entry in entries {
                let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modified = modified, modified < cutoff {
                    try? fileManager.removeItem(at: entry)
                }
            }
        }
    }

    // MARK: - Received file relocation

    /// Received files land in the app group container, which nothing outside
    /// the app can browse. They are therefore moved into the app's Documents
    /// directory, which Info.plist exposes in the Files app as the NetBird
    /// folder.
    ///
    /// What to move is read from the container itself: everything the SDK
    /// reports as finished there, however many entries a transfer had and
    /// however it ended. The transfer history only lists the first few
    /// entries of a transfer and is not consulted for that. It is used for one
    /// thing, remembering per transfer where its listed entries went, since
    /// the history keeps pointing at the old places.
    private static let relocatedKey = "netbird.filedrop.relocatedEntries"

    private static func relocatedEntries() -> [String: [String: String]] {
        UserDefaults.standard.dictionary(forKey: relocatedKey) as? [String: [String: String]] ?? [:]
    }

    /// Returns where a transfer's received files live now: the relocated
    /// copies when the move already happened, the original delivery paths
    /// otherwise.
    /// Paths that no longer resolve are dropped: a preview or a share sheet
    /// handed a missing file shows an empty page rather than an error.
    func deliveredURLs(for transfer: FileDropTransferInfo) -> [URL] {
        let moved = FilesViewModel.relocatedEntries()[transfer.id] ?? [:]
        return transfer.deliveredPaths
            .map { URL(fileURLWithPath: moved[$0] ?? $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// True when the transfer has something a preview can actually open.
    func isPreviewable(_ transfer: FileDropTransferInfo) -> Bool {
        !transfer.outgoing && !transfer.isText
            && transfer.isTerminal
            && !deliveredURLs(for: transfer).isEmpty
    }

    private func relocateReceived(_ list: [FileDropTransferInfo]) {
        directQueue.async {
            guard let container = FilesViewModel.sharedContainerURL() else { return }
            let fileManager = FileManager.default
            guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }

            let profileID = ProfileManager.shared.getActiveProfileID()
            let waiting = NetBirdSDKFileDropReceivedEntries(container.path, profileID)
                .split(separator: "\n")
                .map(String.init)

            let received = list.filter { !$0.outgoing && !$0.isText }
            let receiving = received.contains { !$0.isTerminal }

            var map = FilesViewModel.relocatedEntries()
            var changed = false

            for path in waiting {
                let owner = FilesViewModel.owner(of: path, among: received, relocated: map)
                // An entry no transfer lists may belong to one still in
                // flight whose history has not caught up. Moving it now would
                // lose the link to its row, so it waits for a later pass.
                if owner == nil && receiving { continue }

                let source = URL(fileURLWithPath: path)
                let destination = FilesViewModel.uniqueDestination(for: source.lastPathComponent, in: documents)
                do {
                    try fileManager.moveItem(at: source, to: destination)
                } catch {
                    AppLogger.shared.log("file drop relocation failed for \(source.lastPathComponent): \(error.localizedDescription)")
                    continue
                }

                if let owner = owner {
                    map[owner.id, default: [:]][path] = destination.path
                    changed = true
                }
            }

            let ids = Set(list.map { $0.id })
            let pruned = map.filter { ids.contains($0.key) }
            if pruned.count != map.count {
                map = pruned
                changed = true
            }

            if changed {
                UserDefaults.standard.set(map, forKey: FilesViewModel.relocatedKey)
            }
        }
    }

    /// The transfer a waiting entry belongs to. The same name can be received
    /// again once the earlier file has been moved away, so among the transfers
    /// listing the path only those whose entry is still unaccounted for
    /// qualify, and the most recent of them wins.
    private static func owner(of path: String,
                              among received: [FileDropTransferInfo],
                              relocated: [String: [String: String]]) -> FileDropTransferInfo? {
        received
            .filter { $0.deliveredPaths.contains(path) && relocated[$0.id]?[path] == nil }
            .max { $0.createdAtMillis < $1.createdAtMillis }
    }

    private static func uniqueDestination(for name: String, in directory: URL) -> URL {
        let fileManager = FileManager.default
        var candidate = directory.appendingPathComponent(name)
        if !fileManager.fileExists(atPath: candidate.path) {
            return candidate
        }

        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var counter = 2
        repeat {
            let numbered = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(numbered)
            counter += 1
        } while fileManager.fileExists(atPath: candidate.path)
        return candidate
    }

    // MARK: - Direct (extension not running)

    static func sharedContainerURL() -> URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: GlobalConstants.userPreferencesSuiteName)
    }

    private func withDirectHandle(_ work: @escaping (NetBirdSDKFileDrop) -> Void) {
        directQueue.async {
            guard let container = FilesViewModel.sharedContainerURL() else { return }
            let profileID = ProfileManager.shared.getActiveProfileID()
            var error: NSError?
            guard let handle = NetBirdSDKNewFileDrop(container.path, profileID, &error) else {
                if let error = error {
                    AppLogger.shared.log("file drop direct handle failed: \(error.localizedDescription)")
                }
                return
            }
            work(handle)
            try? handle.close()
        }
    }

    private func refreshDirect() {
        withDirectHandle { [weak self] handle in
            guard let array = handle.transfers() else { return }
            var list: [FileDropTransferInfo] = []
            for i in 0..<array.length() {
                guard let t = array.get(i) else { continue }
                list.append(FileDropTransferInfo(sdk: t))
            }
            DispatchQueue.main.async { self?.apply(list) }
        }
    }

    private func refreshModeDirect() {
        withDirectHandle { [weak self] handle in
            let value = handle.mode()
            guard let mode = FileDropMode(rawValue: value) else { return }
            DispatchQueue.main.async { self?.mode = mode }
        }
    }

    private func setModeDirect(_ newMode: FileDropMode) {
        withDirectHandle { handle in
            try? handle.setMode(newMode.rawValue)
        }
    }

    private func actionDirect(_ verb: String, id: String) {
        withDirectHandle { [weak self] handle in
            switch verb {
            case "Accept":
                try? handle.accept(id)
            case "Decline":
                try? handle.decline(id)
            case "Stop":
                handle.cancel(id)
            case "Remove":
                handle.deleteTransfer(id)
            default:
                break
            }
            DispatchQueue.main.async { self?.refresh() }
        }
    }

}

#endif
