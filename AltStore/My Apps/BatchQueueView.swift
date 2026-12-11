//
//  BatchQueueView.swift
//  AltStore
//
//  The "Queue" screen of batch installs: overall progress, every app with its
//  state and percentage, and Pause / Resume / Retry Failed / Cancel & Clear.
//
//  Button / Label / ToolbarItem are written as SwiftUI.X: another module in this target
//  exports types with those names.
//
//  needs proper testing
//

import SwiftUI

struct BatchQueueView: View
{
    @ObservedObject var queue: BatchInstallQueue
    @Environment(\.dismiss) private var dismiss
    @State private var confirmCancel = false

    var body: some View
    {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(statusTitle).font(.headline)
                        Spacer()
                        Text(percent(queue.overallProgress))
                            .font(.headline.monospacedDigit())
                    }
                    ProgressView(value: queue.overallProgress)
                        .tint(Color(uiColor: .altPrimary))
                    Text(String(format: NSLocalizedString("%d of %d done", comment: ""), queue.finishedCount, queue.entries.count))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let reason = queue.pauseReason, queue.isPaused || queue.isRunning
                    {
                        Text(reason).font(.footnote).foregroundStyle(.orange)
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                ForEach(queue.entries) { entry in
                    row(entry)
                        .swipeActions(edge: .trailing) {
                            if entry.state != .installing && entry.state != .retrying
                            {
                                SwiftUI.Button(role: .destructive) { queue.remove(entry) } label: {
                                    SwiftUI.Label(NSLocalizedString("Remove", comment: ""), systemImage: "trash")
                                }
                            }
                        }
                }
            } header: {
                Text(NSLocalizedString("Apps", comment: ""))
            } footer: {
                Text(NSLocalizedString("Swipe left on an app that hasn't started to remove it from the queue. An app that is already installing finishes before the queue pauses or is cancelled.", comment: ""))
            }

            Section {
                if queue.isRunning
                {
                    SwiftUI.Button {
                        queue.pause()
                    } label: {
                        SwiftUI.Label(NSLocalizedString("Pause After This App", comment: ""), systemImage: "pause.circle")
                    }
                    .disabled(queue.isCancelling)
                }
                else if queue.waitingCount > 0
                {
                    SwiftUI.Button {
                        queue.resume()
                    } label: {
                        SwiftUI.Label(String(format: NSLocalizedString("Resume (%d waiting)", comment: ""), queue.waitingCount), systemImage: "play.circle")
                    }
                }

                if queue.failedCount > 0
                {
                    SwiftUI.Button {
                        queue.retryFailed()
                    } label: {
                        SwiftUI.Label(String(format: NSLocalizedString("Retry Failed (%d)", comment: ""), queue.failedCount), systemImage: "arrow.clockwise.circle")
                    }
                }

                if !queue.isRunning && queue.finishedCount > 0
                {
                    SwiftUI.Button {
                        queue.clearFinished()
                    } label: {
                        SwiftUI.Label(NSLocalizedString("Clear Finished", comment: ""), systemImage: "checkmark.circle")
                    }
                }

                SwiftUI.Button(role: .destructive) {
                    confirmCancel = true
                } label: {
                    SwiftUI.Label(NSLocalizedString("Cancel and Clear Queue", comment: ""), systemImage: "xmark.circle")
                }
                .disabled(queue.isCancelling)
            }
        }
        .toolbar {
            SwiftUI.ToolbarItem(placement: .confirmationAction) {
                SwiftUI.Button(NSLocalizedString("Done", comment: "")) { dismiss() }
            }
        }
        .confirmationDialog(NSLocalizedString("Cancel the install queue?", comment: ""), isPresented: $confirmCancel, titleVisibility: .visible) {
            SwiftUI.Button(NSLocalizedString("Cancel and Clear Queue", comment: ""), role: .destructive) {
                queue.cancelAndClear()
                if !queue.isRunning { dismiss() }
            }
            SwiftUI.Button(NSLocalizedString("Keep Queue", comment: ""), role: .cancel) {}
        } message: {
            Text(NSLocalizedString("Apps that haven't started are removed and their copied IPAs deleted. An app that is installing right now finishes first. Installed apps are not touched.", comment: ""))
        }
        .onChange(of: queue.entries.isEmpty) { isEmpty in
            if isEmpty { dismiss() }
        }
    }

    private var statusTitle: String
    {
        if queue.isCancelling { return NSLocalizedString("Cancelling…", comment: "") }
        if queue.isRunning
        {
            return String(format: NSLocalizedString("Installing %d of %d", comment: ""), queue.currentPosition, queue.entries.count)
        }
        if queue.isPaused { return NSLocalizedString("Paused", comment: "") }
        if queue.entries.isEmpty { return NSLocalizedString("Queue is empty", comment: "") }
        return NSLocalizedString("Finished", comment: "")
    }

    @ViewBuilder
    private func row(_ entry: BatchInstallQueue.Entry) -> some View
    {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: icon(entry.state))
                    .foregroundStyle(color(entry.state))
                    .frame(width: 22)
                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(trailingText(entry))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if entry.state == .installing || entry.state == .retrying
            {
                ProgressView(value: entry.progress)
                    .tint(Color(uiColor: .altPrimary))
            }
            if case .failed(let reason) = entry.state
            {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
        .padding(.vertical, 2)
    }

    private func trailingText(_ entry: BatchInstallQueue.Entry) -> String
    {
        switch entry.state
        {
        case .waiting: return NSLocalizedString("Waiting", comment: "")
        case .installing: return percent(entry.progress)
        case .retrying: return NSLocalizedString("Retrying", comment: "") + " " + percent(entry.progress)
        case .installed: return "100%"
        case .failed: return NSLocalizedString("Failed", comment: "")
        case .skipped: return NSLocalizedString("Skipped", comment: "")
        case .cancelled: return NSLocalizedString("Cancelled", comment: "")
        }
    }

    private func icon(_ state: BatchInstallQueue.State) -> String
    {
        switch state
        {
        case .waiting: return "clock"
        case .installing: return "arrow.down.circle"
        case .retrying: return "arrow.clockwise.circle"
        case .installed: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .skipped: return "forward.circle"
        case .cancelled: return "minus.circle"
        }
    }

    private func color(_ state: BatchInstallQueue.State) -> Color
    {
        switch state
        {
        case .waiting: return .secondary
        case .installing, .retrying: return Color(uiColor: .altPrimary)
        case .installed: return .green
        case .failed: return .red
        case .skipped, .cancelled: return .orange
        }
    }

    private func percent(_ value: Double) -> String
    {
        "\(Int((max(0, min(1, value)) * 100).rounded()))%"
    }
}
