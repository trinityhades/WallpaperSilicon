import AppKit
import Combine
import Foundation

enum WallpaperPerformancePolicy: String, CaseIterable, Identifiable, Codable, Sendable {
    case adaptive
    case quality
    case batterySaver

    var id: String { rawValue }

    var title: String {
        switch self {
        case .adaptive: return "Adaptive"
        case .quality: return "Quality"
        case .batterySaver: return "Battery Saver"
        }
    }

    var detail: String {
        switch self {
        case .adaptive: return "Targets 60 fps and reduces work only when needed."
        case .quality: return "Keeps full resolution and effect quality whenever possible."
        case .batterySaver: return "Caps frame rate and reduces particles and effect resolution."
        }
    }
}

struct WallpaperRenderBudget: Equatable, Sendable {
    var framesPerSecond: Int
    var resolutionScale: Double
    var particleScale: Double
    var isSuspended: Bool

    static let quality = WallpaperRenderBudget(
        framesPerSecond: 60, resolutionScale: 1, particleScale: 1, isSuspended: false)
}

@MainActor
final class WallpaperPlaybackPolicyController: ObservableObject {
    static let shared = WallpaperPlaybackPolicyController()

    @Published private(set) var budget = WallpaperRenderBudget.quality
    @Published private(set) var thermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var isDisplayAsleep = false
    @Published private(set) var isSessionLocked = false
    @Published private(set) var sustainedMissedFrameRatio = 0.0

    @Published var policy: WallpaperPerformancePolicy {
        didSet {
            UserDefaults.standard.set(policy.rawValue, forKey: Self.policyDefaultsKey)
            recomputeBudget()
        }
    }

    private static let policyDefaultsKey = "WallpaperSilicon.performancePolicy"
    private var observers: [NSObjectProtocol] = []
    private var goodFrameWindows = 0
    private var badFrameWindows = 0

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.policyDefaultsKey)
        policy = WallpaperPerformancePolicy(rawValue: saved ?? "") ?? .adaptive
        installObservers()
        recomputeBudget()
    }

    func reportFrameWindow(rendered: Int, missed: Int) {
        let total = max(1, rendered + missed)
        sustainedMissedFrameRatio = Double(missed) / Double(total)
        if sustainedMissedFrameRatio > 0.08 {
            badFrameWindows += 1
            goodFrameWindows = 0
        } else if sustainedMissedFrameRatio < 0.02 {
            goodFrameWindows += 1
            badFrameWindows = 0
        } else {
            badFrameWindows = 0
            goodFrameWindows = 0
        }
        recomputeBudget()
    }

    private func installObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        let controller = self
        observers.append(workspace.addObserver(
            forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                controller.isDisplayAsleep = true
                controller.recomputeBudget()
            }
        })
        observers.append(workspace.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                controller.isDisplayAsleep = false
                controller.recomputeBudget()
            }
        })
        observers.append(workspace.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                controller.isSessionLocked = true
                controller.recomputeBudget()
            }
        })
        observers.append(workspace.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                controller.isSessionLocked = false
                controller.recomputeBudget()
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                controller.thermalState = ProcessInfo.processInfo.thermalState
                controller.recomputeBudget()
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in controller.recomputeBudget() }
        })
    }

    private func recomputeBudget() {
        if isDisplayAsleep || isSessionLocked || thermalState == .critical {
            budget = WallpaperRenderBudget(
                framesPerSecond: 1, resolutionScale: 0.5, particleScale: 0,
                isSuspended: true)
            return
        }

        switch policy {
        case .quality:
            budget = WallpaperRenderBudget(
                framesPerSecond: thermalState == .serious ? 30 : 60,
                resolutionScale: thermalState == .serious ? 0.85 : 1,
                particleScale: thermalState == .serious ? 0.7 : 1,
                isSuspended: false)
        case .batterySaver:
            budget = WallpaperRenderBudget(
                framesPerSecond: 30, resolutionScale: 0.75, particleScale: 0.5,
                isSuspended: false)
        case .adaptive:
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            if thermalState == .serious || lowPower {
                budget = WallpaperRenderBudget(
                    framesPerSecond: 30, resolutionScale: 0.75, particleScale: 0.55,
                    isSuspended: false)
            } else if badFrameWindows >= 3 {
                budget = WallpaperRenderBudget(
                    framesPerSecond: 45, resolutionScale: 0.8, particleScale: 0.65,
                    isSuspended: false)
            } else if goodFrameWindows >= 6 || sustainedMissedFrameRatio < 0.02 {
                budget = .quality
            }
        }
    }
}
