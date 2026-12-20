//
//  BatchInstallQueue.swift
//  AltStore
//
//  Batch sideloading: several .ipa files picked at once (or opened while a
//  batch is running) are copied to a private folder and installed one after
//  another through the regular install pipeline, so every app keeps its own
//  handling (permissions review, extensions, App ID checks).
//
//  The queue is observable: My Apps shows a "Queue" button while it has
//  entries (BatchQueueView: per-app state and percentage, overall progress,
//  Pause / Resume / Retry Failed / Cancel & Clear), and a percentage label
//  next to the sideloading progress bar.
//
//  On cellular (Cellular Refresh), every install opens the "turn data off/on" shortcuts, which sends
//  SideStore to the background. Before each app the queue waits until SideStore is active again and the
//  device connection is ready (posting a notification so the user can come back), and retries an app once
//  if it failed while the connection was coming back. If SideStore doesn't come back, the queue pauses
//  (nothing is lost) and Resume continues from that app.
//
//  needs proper testing (free-account App ID / active app limits during long queues, Cellular Refresh)
//
//  Battery: the percentage timer stops when nothing is installing (an install that failed without
//  finishing its Progress used to keep it firing every 0.3 s), skips work in the background and gives
//  up after 30 min; the wait for SideStore to come back polls every 2 s instead of 0.5 s.
//

import UIKit
import SwiftUI
import UserNotifications

@MainActor
final class BatchInstallQueue: ObservableObject
{
    static let shared = BatchInstallQueue()

    enum State: Equatable
    {
        case waiting
        case installing
        case retrying
        case installed
        case failed(String)
        case skipped
        case cancelled

        var isFinished: Bool {
            switch self {
            case .installed, .failed, .skipped, .cancelled: return true
            case .waiting, .installing, .retrying: return false
            }
        }
    }

    struct Entry: Identifiable, Equatable
    {
        let id = UUID()
        let fileURL: URL
        let name: String
        var state: State = .waiting
        /// 0...1 for the install of this app
        var progress: Double = 0
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var isRunning = false
    /// Waiting for the user's answer (Continue / Pause): the keepalive must not wait for it (fork, battery)
    private(set) var waitingForUser = false
    /// Used by BackgroundServiceManager: the queue still needs SideStore awake
    var needsKeepalive: Bool { isRunning && !waitingForUser }
    /// Stopped with apps still waiting (Resume continues with them)
    @Published private(set) var isPaused = false
    @Published private(set) var pauseReason: String? = nil
    /// Cancel & Clear was requested while an app was installing
    @Published private(set) var isCancelling = false

    private var stopRequested = false
    private weak var presenter: MyAppsViewController?
    private var progressTimer: Timer?
    private weak var trackedProgress: Progress?
    private static let queueButtonTag = 0xBA7C

    private init() {}

    private var queueDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("BatchInstallQueue", isDirectory: true)
    }

    // MARK: - Derived

    var hasEntries: Bool { !entries.isEmpty }
    var waitingCount: Int { entries.filter { $0.state == .waiting }.count }
    var failedCount: Int { entries.filter { if case .failed = $0.state { return true } else { return false } }.count }
    var finishedCount: Int { entries.filter { $0.state.isFinished }.count }
    var currentEntry: Entry? { entries.first { $0.state == .installing || $0.state == .retrying } }

    /// Overall 0...1: finished apps count as complete, the current one by its own progress
    var overallProgress: Double {
        guard !entries.isEmpty else { return 0 }
        let done = Double(finishedCount)
        let current = currentEntry?.progress ?? 0
        return min(1, (done + current) / Double(entries.count))
    }

    /// 1-based position of the current (or next) app
    var currentPosition: Int {
        if let current = currentEntry, let i = entries.firstIndex(of: current) { return i + 1 }
        return min(entries.count, finishedCount + 1)
    }

    // MARK: - Public

    /// Asks once for confirmation, then installs every IPA in order.
    func confirmAndStart(urls: [URL], from viewController: MyAppsViewController)
    {
        let names = urls.map { $0.deletingPathExtension().lastPathComponent }
        let list = names.prefix(12).map { "• " + $0 }.joined(separator: "\n") + (names.count > 12 ? "\n…" : "")
        let extensionsNote: String
        if UserDefaults.standard.customizeAppExtensions == .promptUser {
            extensionsNote = NSLocalizedString("Apps with extensions will still ask what to do with them. To skip that question, set Settings › Advanced › User Customizations › Customize Extensions to \"Use Main Profile\".", comment: "")
        } else {
            extensionsNote = String(format: NSLocalizedString("App extensions: %@ (from Settings).", comment: ""), UserDefaults.standard.customizeAppExtensions.displayName)
        }
        let message = list + "\n\n" + NSLocalizedString("They will be installed one at a time. If one fails, the rest continue. Tap Queue to see their progress.", comment: "") + "\n\n" + extensionsNote

        let alert = UIAlertController(
            title: String(format: NSLocalizedString("Install %d Apps?", comment: ""), urls.count),
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel) { [weak self] _ in
            self?.discardPickedFiles(urls)
        })
        alert.addAction(UIAlertAction(title: NSLocalizedString("Install All", comment: ""), style: .default) { [weak self] _ in
            self?.enqueue(urls: urls, from: viewController)
        })
        viewController.present(alert, animated: true)
    }

    /// Adds IPAs to the queue (starts it if it is idle and not paused).
    func enqueue(urls: [URL], from viewController: MyAppsViewController)
    {
        presenter = viewController
        var failedCopies: [String] = []
        let newEntries: [Entry] = urls.compactMap { url in
            if let entry = copyToQueue(url) { return entry }
            failedCopies.append(url.deletingPathExtension().lastPathComponent)
            return nil
        }
        if !failedCopies.isEmpty
        {
            ToastView(text: NSLocalizedString("Could not read some IPAs", comment: ""),
                      detailText: failedCopies.joined(separator: ", ")).show(in: viewController)
        }
        guard !newEntries.isEmpty else { return }

        // a new batch after a finished one starts with a clean list
        if !isRunning && !isPaused && entries.allSatisfy({ $0.state.isFinished })
        {
            entries.removeAll()
        }
        entries.append(contentsOf: newEntries)
        refreshQueueButton()

        if isRunning || isPaused
        {
            ToastView(text: String(format: NSLocalizedString("Added %d to the install queue", comment: ""), newEntries.count),
                      detailText: isPaused ? NSLocalizedString("The queue is paused: open Queue to resume.", comment: "") : nil).show(in: viewController)
            return
        }

        start()
    }

    /// Stops after the app being installed; the rest stay waiting.
    func pause()
    {
        guard isRunning else { return }
        stopRequested = true
        pauseReason = NSLocalizedString("Paused by you.", comment: "")
    }

    /// Continues with the first waiting app.
    func resume()
    {
        guard !isRunning, waitingCount > 0 else { return }
        start()
    }

    /// Puts failed apps back in line (their IPAs are kept until the queue is cleared).
    func retryFailed()
    {
        for i in entries.indices
        {
            if case .failed = entries[i].state
            {
                entries[i].state = .waiting
                entries[i].progress = 0
            }
        }
        if !isRunning { isPaused = true; pauseReason = nil; resume() }
    }

    /// Removes one app that hasn't started yet.
    func remove(_ entry: Entry)
    {
        guard let i = entries.firstIndex(where: { $0.id == entry.id }), entries[i].state != .installing, entries[i].state != .retrying else { return }
        deleteFile(of: entries[i])
        entries.remove(at: i)
        if entries.allSatisfy({ $0.state.isFinished }) { isPaused = false; pauseReason = nil }
        refreshQueueButton()
    }

    /// Stops the queue and deletes it. An app that is already installing finishes first.
    func cancelAndClear()
    {
        for i in entries.indices where entries[i].state == .waiting
        {
            entries[i].state = .cancelled
        }
        if isRunning
        {
            stopRequested = true
            isCancelling = true
            return
        }
        clearAll()
    }

    /// Removes finished apps from the list.
    func clearFinished()
    {
        for entry in entries where entry.state.isFinished { deleteFile(of: entry) }
        entries.removeAll { $0.state.isFinished }
        if entries.isEmpty { isPaused = false; pauseReason = nil }
        refreshQueueButton()
    }

    /// Opens the queue screen.
    func presentQueue(from viewController: UIViewController)
    {
        let host = UIHostingController(rootView: BatchQueueView(queue: self))
        let navigation = UINavigationController(rootViewController: host)
        host.navigationItem.title = NSLocalizedString("Install Queue", comment: "")
        if let sheet = navigation.sheetPresentationController
        {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        (viewController.presentedViewController ?? viewController).present(navigation, animated: true)
    }

    // MARK: - Queue

    private func start()
    {
        guard !isRunning else { return }
        isPaused = false
        pauseReason = nil
        Task { await self.run() }
    }

    private func run() async
    {
        isRunning = true
        stopRequested = false
        var installedThisRun = 0
        refreshQueueButton()

        while !stopRequested, let index = entries.firstIndex(where: { $0.state == .waiting })
        {
            guard let viewController = presenter else { break }
            let entryID = entries[index].id

            // Cellular Refresh may have left SideStore in the background (Shortcuts app in front)
            if installedThisRun > 0
            {
                let ready = await waitUntilReadyForNextInstall()
                if !ready
                {
                    pauseReason = NSLocalizedString("SideStore did not come back to the foreground. Tap Resume to continue.", comment: "")
                    stopRequested = true
                    break
                }
            }
            if stopRequested { break }

            guard let i = entries.firstIndex(where: { $0.id == entryID }), entries[i].state == .waiting else { continue }
            let entry = entries[i]
            setState(.installing, progress: 0, for: entryID)

            ToastView(text: String(format: NSLocalizedString("Installing %d of %d", comment: ""), i + 1, entries.count),
                      detailText: entry.name).show(in: viewController)

            var result: Result<Void, Error> = await install(entry, from: viewController)

            // One retry when it failed on cellular (the tunnel is often still coming back after the shortcuts)
            if case .failure(let error) = result, !(error is CancellationError), CellularRefreshManager.shared.isCellularMode, !stopRequested
            {
                debugLog("[BatchInstallQueue] \(entry.name) failed on cellular (\(error.localizedDescription)); retrying once")
                setState(.retrying, progress: 0, for: entryID)
                if await waitUntilReadyForNextInstall(), let vc = presenter
                {
                    ToastView(text: NSLocalizedString("Retrying", comment: ""), detailText: entry.name).show(in: vc)
                    result = await install(entry, from: vc)
                }
            }

            switch result
            {
            case .success:
                setState(.installed, progress: 1, for: entryID)
                if let e = entries.first(where: { $0.id == entryID }) { deleteFile(of: e) }

            case .failure(let error) where error is CancellationError:
                setState(.skipped, progress: 0, for: entryID)
                // the user cancelled a prompt for this app: ask whether to keep going
                if waitingCount > 0, !stopRequested, let vc = presenter
                {
                    waitingForUser = true
                    let keepGoing = await askToContinue(after: entry.name, from: vc)
                    waitingForUser = false
                    if !keepGoing
                    {
                        stopRequested = true
                        pauseReason = String(format: NSLocalizedString("Paused after %@ was skipped.", comment: ""), entry.name)
                    }
                }

            case .failure(let error):
                setState(.failed(error.localizedDescription), progress: 0, for: entryID)
            }

            installedThisRun += 1

            // give the UI a moment between installs (progress view, toasts)
            try? await Task.sleep(nanoseconds: 600_000_000)
        }

        isRunning = false

        if isCancelling
        {
            isCancelling = false
            clearAll()
            if let vc = presenter
            {
                ToastView(text: NSLocalizedString("Install queue cancelled", comment: ""), detailText: nil).show(in: vc)
            }
            return
        }

        if waitingCount > 0
        {
            // stopped with apps left: keep them for Resume
            isPaused = true
            if pauseReason == nil { pauseReason = NSLocalizedString("Paused.", comment: "") }
            if let vc = presenter
            {
                ToastView(text: NSLocalizedString("Install queue paused", comment: ""),
                          detailText: NSLocalizedString("Open Queue to resume.", comment: "")).show(in: vc)
            }
            refreshQueueButton()
            return
        }

        isPaused = false
        pauseReason = nil
        showSummary()
        refreshQueueButton()
    }

    private func setState(_ state: State, progress: Double, for id: UUID)
    {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].state = state
        entries[i].progress = progress
    }

    private func install(_ entry: Entry, from viewController: MyAppsViewController) async -> Result<Void, Error>
    {
        let id = entry.id
        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            viewController.sideloadAppForBatch(at: entry.fileURL) { result in
                continuation.resume(returning: result)
            }
            // follow this app's progress (sideloadApp has just created it)
            if let progress = viewController.currentSideloadProgress
            {
                self.trackProgress(progress, in: viewController, entryID: id)
            }
        }
        return result
    }

    // MARK: - Progress label next to My Apps' progress bar

    /// Shows "37%" (and the queue position and overall percentage while a batch runs) next to the
    /// sideloading progress bar. Also used for single installs.
    func trackProgress(_ progress: Progress, in viewController: MyAppsViewController, entryID: UUID? = nil)
    {
        trackedProgress = progress
        progressTimer?.invalidate()
        let started = Date()
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self, weak viewController] t in
            MainActor.assumeIsolated {
                guard let self, let viewController else { t.invalidate(); return }
                // nothing installing anymore (failed without finishing its Progress) or way too long: stop
                let elapsed = Date().timeIntervalSince(started)
                let installing = AppManager.shared.isActivelyManagingAnyApp || self.currentEntry != nil
                guard let p = self.trackedProgress, !p.isFinished, !p.isCancelled,
                      elapsed < 1800, installing || elapsed < 10 else {
                    viewController.setSideloadPercentText(nil)
                    t.invalidate()
                    if self.progressTimer === t { self.progressTimer = nil }
                    return
                }
                // nobody sees the label in the background
                if UIApplication.shared.applicationState == .background { return }
                let fraction = max(0, min(1, p.fractionCompleted))
                if let entryID, let i = self.entries.firstIndex(where: { $0.id == entryID }),
                   self.entries[i].state == .installing || self.entries[i].state == .retrying
                {
                    self.entries[i].progress = fraction
                }
                var text = "\(Int((fraction * 100).rounded()))%"
                if entryID != nil, self.entries.count > 1
                {
                    text += String(format: NSLocalizedString(" · App %d/%d · Total %d%%", comment: ""),
                                   self.currentPosition, self.entries.count, Int((self.overallProgress * 100).rounded()))
                }
                viewController.setSideloadPercentText(text)
            }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    // MARK: - Queue button in My Apps

    func refreshQueueButton()
    {
        guard let viewController = presenter else { return }
        var items = (viewController.navigationItem.rightBarButtonItems ?? []).filter { $0.tag != Self.queueButtonTag }
        if hasEntries
        {
            let pending = waitingCount + (currentEntry == nil ? 0 : 1)
            let title = pending > 0
                ? String(format: NSLocalizedString("Queue (%d)", comment: ""), pending)
                : NSLocalizedString("Queue", comment: "")
            let button = UIBarButtonItem(title: title, primaryAction: UIAction { [weak self, weak viewController] _ in
                guard let self, let viewController else { return }
                self.presentQueue(from: viewController)
            })
            button.tag = Self.queueButtonTag
            items.append(button)
        }
        viewController.navigationItem.rightBarButtonItems = items.isEmpty ? nil : items
    }

    /// Called by My Apps when it appears (the button may need to come back)
    func attach(to viewController: MyAppsViewController)
    {
        if presenter == nil { presenter = viewController }
        refreshQueueButton()
    }

    // MARK: - Waiting for the next install

    /// Waits until SideStore is in the foreground again (up to 10 min, with a notification) and the
    /// device connection (minimuxer) answers (up to 30 s).
    private func waitUntilReadyForNextInstall() async -> Bool
    {
        if UIApplication.shared.applicationState != .active
        {
            notifyToComeBack()
            let deadline = Date().addingTimeInterval(600)
            while UIApplication.shared.applicationState != .active
            {
                if Date() > deadline || stopRequested { return false }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.notificationID])
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
            // let the "turn data on/off" shortcut and the VPN settle
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, !stopRequested
        {
            if case .success(true) = await isMinimuxerReady() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        // not ready yet: let the install try anyway (it reports its own error)
        return !stopRequested
    }

    private static let notificationID = "BatchInstallQueue.comeBack"

    private func notifyToComeBack()
    {
        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("Batch install paused", comment: "")
        content.body = String(format: NSLocalizedString("Open SideStore to continue with app %d of %d.", comment: ""), currentPosition, entries.count)
        content.sound = .default
        let request = UNNotificationRequest(identifier: Self.notificationID, content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false))
        UNUserNotificationCenter.current().add(request) { error in
            if let error { debugLog("[BatchInstallQueue] notification failed: \(error)") }
        }
    }

    private func askToContinue(after name: String, from viewController: UIViewController) async -> Bool
    {
        await withCheckedContinuation { continuation in
            let alert = UIAlertController(
                title: String(format: NSLocalizedString("%@ Was Skipped", comment: ""), name),
                message: String(format: NSLocalizedString("%d apps are still waiting in the queue.", comment: ""), waitingCount),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: NSLocalizedString("Pause Queue", comment: ""), style: .destructive) { _ in
                continuation.resume(returning: false)
            })
            alert.addAction(UIAlertAction(title: NSLocalizedString("Continue", comment: ""), style: .default) { _ in
                continuation.resume(returning: true)
            })
            (viewController.presentedViewController ?? viewController).present(alert, animated: true)
        }
    }

    private func showSummary()
    {
        guard let viewController = presenter, !entries.isEmpty else { return }

        var installed = 0
        var lines: [String] = []
        for entry in entries
        {
            switch entry.state
            {
            case .installed:
                installed += 1
                lines.append("✓ " + entry.name)
            case .failed(let reason):
                lines.append("✗ " + entry.name + " — " + reason)
            case .skipped, .cancelled:
                lines.append("– " + entry.name + " (" + NSLocalizedString("skipped", comment: "") + ")")
            case .waiting, .installing, .retrying:
                break
            }
        }

        let alert = UIAlertController(
            title: String(format: NSLocalizedString("Installed %d of %d", comment: ""), installed, entries.count),
            message: lines.joined(separator: "\n"),
            preferredStyle: .alert
        )
        if failedCount > 0
        {
            alert.addAction(UIAlertAction(title: NSLocalizedString("Retry Failed", comment: ""), style: .default) { [weak self] _ in
                self?.retryFailed()
            })
        }
        alert.addAction(.ok)

        // wait until nothing else is on screen (error toasts / sheets)
        if viewController.presentedViewController == nil
        {
            viewController.present(alert, animated: true)
        }
        else
        {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                (viewController.presentedViewController ?? viewController).present(alert, animated: true)
            }
        }
    }

    // MARK: - Files

    /// The picker's copies live in a shared inbox; each IPA gets its own folder so
    /// an install (or its cleanup) can't touch the files still waiting.
    private func copyToQueue(_ url: URL) -> Entry?
    {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let folder = queueDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = folder.appendingPathComponent(url.lastPathComponent)
        do
        {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: destination)
            return Entry(fileURL: destination, name: url.deletingPathExtension().lastPathComponent)
        }
        catch
        {
            debugLog("[BatchInstallQueue] could not copy \(url.lastPathComponent): \(error)")
            return nil
        }
    }

    private func deleteFile(of entry: Entry)
    {
        try? FileManager.default.removeItem(at: entry.fileURL.deletingLastPathComponent())
    }

    private func clearAll()
    {
        for entry in entries { deleteFile(of: entry) }
        entries.removeAll()
        isPaused = false
        pauseReason = nil
        stopRequested = false
        refreshQueueButton()
    }

    private func discardPickedFiles(_ urls: [URL])
    {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}
