//
//  BatchInstallQueue.swift
//  AltStore
//
//  Batch sideloading: several .ipa files picked at once (or opened while a
//  batch is running) are copied to a private folder and installed one after
//  another through the regular install pipeline, so every app keeps its own
//  handling (permissions review, extensions, App ID checks). If one fails the
//  queue continues with the next one; a summary is shown at the end.
//
//  On cellular (Cellular Refresh), every install opens the "turn data off/on" shortcuts, which sends
//  SideStore to the background. Before each app the queue waits until SideStore is active again and the
//  device connection is ready (posting a notification so the user can come back), and retries an app once
//  if it failed while the connection was coming back.
//
//  needs proper testing (free-account App ID / active app limits during long queues, Cellular Refresh)
//

import UIKit
import UserNotifications

@MainActor
final class BatchInstallQueue
{
    static let shared = BatchInstallQueue()

    private struct Item
    {
        let fileURL: URL
        let name: String
    }

    private enum Outcome
    {
        case installed
        case failed(String)
        case skipped
    }

    private(set) var isRunning = false
    private var pending: [Item] = []
    private var outcomes: [(name: String, outcome: Outcome)] = []
    private var total = 0
    private var stopRequested = false
    private weak var presenter: MyAppsViewController?

    private init() {}

    private var queueDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("BatchInstallQueue", isDirectory: true)
    }

    /// Number of apps still waiting (not counting the one being installed)
    var pendingCount: Int { pending.count }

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
        let message = list + "\n\n" + NSLocalizedString("They will be installed one at a time. If one fails, the rest continue.", comment: "") + "\n\n" + extensionsNote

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

    /// Adds IPAs to the queue (starts it if it is idle).
    func enqueue(urls: [URL], from viewController: MyAppsViewController)
    {
        presenter = viewController
        let items = urls.compactMap { copyToQueue($0) }
        guard !items.isEmpty else {
            if !isRunning { showSummary(); outcomes.removeAll() }
            return
        }

        pending.append(contentsOf: items)
        total += items.count

        if isRunning
        {
            ToastView(text: String(format: NSLocalizedString("Added %d to the install queue", comment: ""), items.count),
                      detailText: nil).show(in: viewController)
            return
        }

        Task { await self.run() }
    }

    // MARK: - Queue

    private func run() async
    {
        isRunning = true
        stopRequested = false
        var position = 0

        while !pending.isEmpty, !stopRequested
        {
            guard let viewController = presenter else { break }
            let item = pending.removeFirst()
            position += 1

            // Cellular Refresh may have left SideStore in the background (Shortcuts app in front)
            if position > 1
            {
                let ready = await waitUntilReadyForNextInstall(position: position)
                if !ready
                {
                    outcomes.append((item.name, .failed(NSLocalizedString("SideStore did not come back to the foreground in time.", comment: ""))))
                    try? FileManager.default.removeItem(at: item.fileURL.deletingLastPathComponent())
                    stopRequested = true
                    break
                }
            }

            ToastView(text: String(format: NSLocalizedString("Installing %d of %d", comment: ""), position, total),
                      detailText: item.name).show(in: viewController)

            var result: Result<Void, Error> = await install(item, from: viewController)

            // One retry when it failed on cellular (the tunnel is often still coming back after the shortcuts)
            if case .failure(let error) = result, !(error is CancellationError), CellularRefreshManager.shared.isCellularMode
            {
                debugLog("[BatchInstallQueue] \(item.name) failed on cellular (\(error.localizedDescription)); retrying once")
                if await waitUntilReadyForNextInstall(position: position), let vc = presenter
                {
                    ToastView(text: NSLocalizedString("Retrying", comment: ""), detailText: item.name).show(in: vc)
                    result = await install(item, from: vc)
                }
            }

            switch result
            {
            case .success:
                outcomes.append((item.name, .installed))

            case .failure(let error) where error is CancellationError:
                outcomes.append((item.name, .skipped))
                // the user cancelled a prompt for this app: ask whether to keep going
                if !pending.isEmpty, let vc = presenter
                {
                    let keepGoing = await askToContinue(after: item.name, from: vc)
                    if !keepGoing { stopRequested = true }
                }

            case .failure(let error):
                outcomes.append((item.name, .failed(error.localizedDescription)))
            }

            try? FileManager.default.removeItem(at: item.fileURL.deletingLastPathComponent())

            // give the UI a moment between installs (progress view, toasts)
            try? await Task.sleep(nanoseconds: 600_000_000)
        }

        // anything left after a stop counts as skipped
        for item in pending
        {
            outcomes.append((item.name, .skipped))
            try? FileManager.default.removeItem(at: item.fileURL.deletingLastPathComponent())
        }
        pending.removeAll()

        showSummary()
        outcomes.removeAll()
        total = 0
        isRunning = false
    }

    private func install(_ item: Item, from viewController: MyAppsViewController) async -> Result<Void, Error>
    {
        await withCheckedContinuation { continuation in
            viewController.sideloadAppForBatch(at: item.fileURL) { result in
                continuation.resume(returning: result)
            }
        }
    }

    /// Waits until SideStore is in the foreground again (up to 10 min, with a notification) and the
    /// device connection (minimuxer) answers (up to 30 s).
    private func waitUntilReadyForNextInstall(position: Int) async -> Bool
    {
        if UIApplication.shared.applicationState != .active
        {
            notifyToComeBack(position: position)
            let deadline = Date().addingTimeInterval(600)
            while UIApplication.shared.applicationState != .active
            {
                if Date() > deadline { return false }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.notificationID])
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
            // let the "turn data on/off" shortcut and the VPN settle
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline
        {
            if case .success(true) = await isMinimuxerReady() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        // not ready yet: let the install try anyway (it reports its own error)
        return true
    }

    private static let notificationID = "BatchInstallQueue.comeBack"

    private func notifyToComeBack(position: Int)
    {
        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("Batch install paused", comment: "")
        content.body = String(format: NSLocalizedString("Open SideStore to continue with app %d of %d.", comment: ""), position, total)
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
                message: String(format: NSLocalizedString("%d apps are still waiting in the queue.", comment: ""), pending.count),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: NSLocalizedString("Stop Queue", comment: ""), style: .destructive) { _ in
                continuation.resume(returning: false)
            })
            alert.addAction(UIAlertAction(title: NSLocalizedString("Continue", comment: ""), style: .default) { _ in
                continuation.resume(returning: true)
            })
            viewController.present(alert, animated: true)
        }
    }

    private func showSummary()
    {
        guard let viewController = presenter, !outcomes.isEmpty else { return }

        var installed = 0
        var lines: [String] = []
        for (name, outcome) in outcomes
        {
            switch outcome
            {
            case .installed:
                installed += 1
                lines.append("✓ " + name)
            case .failed(let reason):
                lines.append("✗ " + name + " — " + reason)
            case .skipped:
                lines.append("– " + name + " (" + NSLocalizedString("skipped", comment: "") + ")")
            }
        }

        let alert = UIAlertController(
            title: String(format: NSLocalizedString("Installed %d of %d", comment: ""), installed, outcomes.count),
            message: lines.joined(separator: "\n"),
            preferredStyle: .alert
        )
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
    private func copyToQueue(_ url: URL) -> Item?
    {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let folder = queueDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = folder.appendingPathComponent(url.lastPathComponent)
        do
        {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: destination)
            return Item(fileURL: destination, name: url.deletingPathExtension().lastPathComponent)
        }
        catch
        {
            debugLog("[BatchInstallQueue] could not copy \(url.lastPathComponent): \(error)")
            outcomes.append((url.deletingPathExtension().lastPathComponent, .failed(error.localizedDescription)))
            return nil
        }
    }

    private func discardPickedFiles(_ urls: [URL])
    {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}
