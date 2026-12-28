//
//  BackgroundService.swift
//  SideStore
//
//  Created by Magesh K on 15/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UIKit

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
    }

    public static func switchTo(mode: BackgroundServiceMode) {
        shared.stop()
        UserDefaults.standard.backgroundServiceMode = mode
        if UserDefaults.standard.isBackgroundServiceEnabled {
            service(for: mode).start()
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
        stopWhenIdle()
        if !shared.isRunning {
            return shared.start()
        }
        return true
    }

    // The keepalive keeps the whole device awake, not just SideStore: a locked iPhone 13 Pro stayed at about 376 mW
    // (roughly 4% of the battery per hour) until SideStore was closed. So stop it once SideStore has been in the background
    // with nothing to install or refresh for a while. Launching, foregrounding and background fetches start it again.
    private static let idleLimit: TimeInterval = 10 * 60
    private static let idleCheckInterval: TimeInterval = 30
    private static let idleLock = NSLock()
    private nonisolated(unsafe) static var idleWatch: Task<Void, Never>?

    private static func stopWhenIdle() {
        idleLock.lock()
        defer { idleLock.unlock() }
        idleWatch?.cancel()
        idleWatch = Task { @MainActor in
            var idle: TimeInterval = 0
            while idle < idleLimit {
                try? await Task.sleep(nanoseconds: UInt64(idleCheckInterval * 1_000_000_000))
                if Task.isCancelled { return }
                let isBusy = UIApplication.shared.applicationState == .active || AppManager.shared.isActivelyManagingAnyApp
                idle = isBusy ? 0 : idle + idleCheckInterval
            }
            print("BackgroundServiceManager: nothing to do in the background for \(Int(idleLimit)) seconds, stopping the keepalive")
            stop()
            // EMProxy (WireGuard, iOS 16 and earlier) never reopens its socket once iOS has reclaimed it from a suspended app:
            // on the next resume its thread spins at full speed and logs about 4 MB per second until SideStore is closed.
            // Quit instead of being suspended, so the next launch starts EMProxy from scratch.
            if UserDefaults.standard.enableEMPforWireguard {
                exit(0)
            }
        }
    }

    private init() {}
}
