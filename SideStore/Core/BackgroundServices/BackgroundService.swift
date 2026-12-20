//
//  BackgroundService.swift
//  SideStore
//
//  Created by Magesh K on 15/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation

public protocol BackgroundService: Sendable {
    var isRunning: Bool { get }
    @discardableResult
    func start() -> Bool
    func stop()
    func prepare() async -> Bool
}

public extension BackgroundService {
    func prepare() async -> Bool { true }
}

public enum BackgroundServiceMode: String, CaseIterable, Sendable {
    case audio
    case location

    public var displayName: String {
        switch self {
        case .audio:
            return "Audio"
        case .location:
            return "Location"
        }
    }

    public var subtitle: String {
        switch self {
        case .audio:
            return "Silent keepalive background audio loop"
        case .location:
            return "Low-power keepalive background location"
        }
    }
}

public final class BackgroundServiceManager: @unchecked Sendable {
    public static var shared: any BackgroundService {
        service(for: UserDefaults.standard.backgroundServiceMode)
    }

    public static func service(for mode: BackgroundServiceMode) -> any BackgroundService {
        switch mode {
        case .audio:
            return BackgroundAudioService.shared
        case .location:
            return BackgroundLocationService.shared
        }
    }

    public static func stop() {
        shared.stop()
        cancelIdleWatchdog()
    }

    // MARK: - Idle shutdown (fork)
    // The keepalive used to run with no time limit: an idle SideStore kept the phone awake all night
    // (25%+ battery). Now it stops by itself 2 minutes after the last work (install, refresh, batch queue).
    // Needs proper testing on iOS 15-27, especially background refresh with the VPN.

    public static let idleTimeout: TimeInterval = 120

    /// Set by the app: true while something still needs the connection
    nonisolated(unsafe) public static var hasActiveWork: () -> Bool = { false }

    nonisolated(unsafe) private static var idleWatchdog: DispatchSourceTimer?
    nonisolated(unsafe) private static var lastBusy = Date()

    private static func armIdleWatchdog() {
        DispatchQueue.main.async {
            lastBusy = Date()
            guard idleWatchdog == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(5))
            timer.setEventHandler { checkIdle() }
            idleWatchdog = timer
            timer.resume()
        }
    }

    private static func cancelIdleWatchdog() {
        DispatchQueue.main.async {
            idleWatchdog?.cancel()
            idleWatchdog = nil
        }
    }

    private static func checkIdle() {
        if hasActiveWork() {
            lastBusy = Date()
            return
        }
        guard Date().timeIntervalSince(lastBusy) >= idleTimeout else { return }
        print("[BackgroundServiceManager] No work for \(Int(idleTimeout)) s, stopping keepalive")
        stop()
    }

    public static func switchTo(mode: BackgroundServiceMode) {
        shared.stop()
        UserDefaults.standard.backgroundServiceMode = mode
        if UserDefaults.standard.isBackgroundServiceEnabled {
            service(for: mode).start()
            armIdleWatchdog()
        }
    }

    public static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.isBackgroundServiceEnabled = enabled
        if enabled {
            _ = ensureBackgroundServicesStarted()
        } else {
            stop()
        }
    }

    @discardableResult
    public static func ensureBackgroundServicesStarted() -> Bool {
        guard UserDefaults.standard.isBackgroundServiceEnabled else {
            stop()
            return false
        }
        // fork: every start (launch, background, background fetch) gets a fresh 2 minute window
        armIdleWatchdog()
        if !shared.isRunning {
            return shared.start()
        }
        return true
    }

    private init() {}
}
