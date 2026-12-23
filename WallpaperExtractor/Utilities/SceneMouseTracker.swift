import AppKit
import Foundation
import CoreGraphics

struct ScenePointerSnapshot: Equatable {
    let normalizedPosition: CGPoint
    let normalizedPreviousPosition: CGPoint
    let isMouseDown: Bool
    let clickPulse: Double

    static let center = ScenePointerSnapshot(
        normalizedPosition: .zero,
        normalizedPreviousPosition: .zero,
        isMouseDown: false,
        clickPulse: 0)

    var shaderPosition: CGPoint {
        CGPoint(
            x: (normalizedPosition.x + 1) * 0.5,
            y: (1 - normalizedPosition.y) * 0.5)
    }

    var shaderPreviousPosition: CGPoint {
        CGPoint(
            x: (normalizedPreviousPosition.x + 1) * 0.5,
            y: (1 - normalizedPreviousPosition.y) * 0.5)
    }

    var shaderPointerState: [Double] {
        [
            Double(shaderPosition.x),
            Double(shaderPosition.y),
            isMouseDown ? 1 : 0,
            clickPulse,
        ]
    }
}

final class SceneMouseTracker {
    static let shared = SceneMouseTracker()

    private let lock = NSLock()
    private var currentLocationStorage: CGPoint = NSEvent.mouseLocation
    private var previousLocationStorage: CGPoint = NSEvent.mouseLocation
    private var lastRenderedLocationStorage: CGPoint = NSEvent.mouseLocation
    private var isMouseDownStorage = false
    private var lastClickTimestampStorage: TimeInterval = 0

    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var eventTap: CFMachPort?
    private var eventTapRunLoopSource: CFRunLoopSource?
    private var isRunning = false

    func start(requireClickInteraction: Bool = false) {
        if isRunning && (!requireClickInteraction || localMonitor != nil) { return }
        isRunning = true

        // Cursor position can be sampled through NSEvent.mouseLocation without
        // Input Monitoring. Install system event monitors only for wallpapers
        // that explicitly require click/drag interaction.
        guard requireClickInteraction else {
            handleCurrentMouseLocation()
            return
        }

        let mask: NSEvent.EventTypeMask = [
            .mouseMoved,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        ]

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            DispatchQueue.main.async { [weak self] in
                self?.handle(event)
            }
            return event
        }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            DispatchQueue.main.async { [weak self] in
                self?.handle(event)
            }
        }

        // Also try to create a CG event tap as a more reliable system-wide fallback
        // (listen-only so we don't modify events).
        if eventTap == nil {
            let combinedMask: CGEventMask = [
                CGEventMask(1 << CGEventType.mouseMoved.rawValue),
                CGEventMask(1 << CGEventType.leftMouseDown.rawValue),
                CGEventMask(1 << CGEventType.leftMouseUp.rawValue),
                CGEventMask(1 << CGEventType.leftMouseDragged.rawValue),
                CGEventMask(1 << CGEventType.rightMouseDown.rawValue),
                CGEventMask(1 << CGEventType.rightMouseUp.rawValue),
                CGEventMask(1 << CGEventType.rightMouseDragged.rawValue),
                CGEventMask(1 << CGEventType.otherMouseDown.rawValue),
                CGEventMask(1 << CGEventType.otherMouseUp.rawValue),
                CGEventMask(1 << CGEventType.otherMouseDragged.rawValue),
            ].reduce(0, { $0 | $1 })

            if let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                           place: .headInsertEventTap,
                                           options: .listenOnly,
                                           eventsOfInterest: combinedMask,
                                           callback: { _, type, event, _ in
                SceneMouseTracker.shared.handleCGEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            }, userInfo: nil) {
                eventTap = tap
                if let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) {
                    eventTapRunLoopSource = source
                    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
                }
            } else {
                print("[SceneMouseTracker] Failed to create CG event tap (may require Input Monitoring permission)")
            }
        }

        handleCurrentMouseLocation()
    }

    func stop() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let eventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapRunLoopSource, .commonModes)
            self.eventTapRunLoopSource = nil
        }
        if let eventTap {
            CFMachPortInvalidate(eventTap)
            self.eventTap = nil
        }
        isRunning = false
    }

    func normalizedPointerPosition(referenceFrame: CGRect? = nil) -> CGPoint {
        snapshot(referenceFrame: referenceFrame).normalizedPosition
    }

    func normalizedPointerPositionLast(referenceFrame: CGRect? = nil) -> CGPoint {
        snapshot(referenceFrame: referenceFrame).normalizedPreviousPosition
    }

    func pointerState(referenceFrame: CGRect? = nil) -> [Double] {
        snapshot(referenceFrame: referenceFrame).shaderPointerState
    }

    /// Samples the cursor at render time. Position-only scene wallpapers do not
    /// install global event monitors, so relying only on monitor callbacks leaves
    /// their pointer frozen at the location captured during startup.
    func snapshot(referenceFrame: CGRect? = nil) -> ScenePointerSnapshot {
        let sampledLocation = NSEvent.mouseLocation
        let sampledButtonDown = NSEvent.pressedMouseButtons & 1 != 0
        lock.lock()
        // Previous means the previous rendered sample, not the last event.
        // A stationary cursor must have zero movement on the following frame.
        previousLocationStorage = lastRenderedLocationStorage
        currentLocationStorage = sampledLocation
        lastRenderedLocationStorage = sampledLocation
        let currentLocation = currentLocationStorage
        let previousLocation = previousLocationStorage
        if sampledButtonDown != isMouseDownStorage {
            isMouseDownStorage = sampledButtonDown
            if !sampledButtonDown { lastClickTimestampStorage = Date().timeIntervalSinceReferenceDate }
        }
        let isMouseDown = isMouseDownStorage
        let lastClickTimestamp = lastClickTimestampStorage
        lock.unlock()

        return ScenePointerSnapshot(
            normalizedPosition: normalizedPosition(
                for: currentLocation,
                referenceFrame: referenceFrame),
            normalizedPreviousPosition: normalizedPosition(
                for: previousLocation,
                referenceFrame: referenceFrame),
            isMouseDown: isMouseDown,
            clickPulse: clickPulse(since: lastClickTimestamp))
    }

    private func handle(_ event: NSEvent) {
        let location = NSEvent.mouseLocation
        if event.type == .mouseMoved || event.type == .leftMouseDragged
            || event.type == .rightMouseDragged || event.type == .otherMouseDragged
        {
            lock.lock()
            previousLocationStorage = currentLocationStorage
            currentLocationStorage = location
            lock.unlock()
        } else if event.type == .leftMouseDown || event.type == .rightMouseDown
            || event.type == .otherMouseDown
        {
            lock.lock()
            previousLocationStorage = currentLocationStorage
            currentLocationStorage = location
            isMouseDownStorage = true
            lock.unlock()
        } else if event.type == .leftMouseUp || event.type == .rightMouseUp
            || event.type == .otherMouseUp
        {
            lock.lock()
            previousLocationStorage = currentLocationStorage
            currentLocationStorage = location
            isMouseDownStorage = false
            lastClickTimestampStorage = Date().timeIntervalSinceReferenceDate
            lock.unlock()
        }
    }

    private func handleCurrentMouseLocation() {
        let location = NSEvent.mouseLocation
        lock.lock()
        currentLocationStorage = location
        previousLocationStorage = location
        lock.unlock()
    }

    fileprivate func handleCGEvent(type: CGEventType, event: CGEvent) {
        let location = event.location
        if type == .mouseMoved || type == .leftMouseDragged
            || type == .rightMouseDragged || type == .otherMouseDragged
        {
            lock.lock()
            previousLocationStorage = currentLocationStorage
            currentLocationStorage = location
            lock.unlock()
        } else if type == .leftMouseDown || type == .rightMouseDown
            || type == .otherMouseDown
        {
            lock.lock()
            previousLocationStorage = currentLocationStorage
            currentLocationStorage = location
            isMouseDownStorage = true
            lock.unlock()
        } else if type == .leftMouseUp || type == .rightMouseUp
            || type == .otherMouseUp
        {
            lock.lock()
            previousLocationStorage = currentLocationStorage
            currentLocationStorage = location
            isMouseDownStorage = false
            lastClickTimestampStorage = Date().timeIntervalSinceReferenceDate
            lock.unlock()
        }
    }

    private func normalizedPosition(for location: CGPoint, referenceFrame: CGRect?) -> CGPoint {
        let frame: CGRect
        if let referenceFrame, referenceFrame.width > 1, referenceFrame.height > 1 {
            frame = referenceFrame
        } else {
            let screen = NSScreen.screens.first { $0.frame.contains(location) } ?? NSScreen.main
            frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        let x = ((location.x - frame.minX) / max(frame.width, 1)) * 2 - 1
        let y = ((location.y - frame.minY) / max(frame.height, 1)) * 2 - 1
        return CGPoint(
            x: min(1, max(-1, x)),
            y: min(1, max(-1, y)))
    }

    private func clickPulse(since timestamp: TimeInterval) -> Double {
        guard timestamp > 0 else { return 0 }
        let elapsed = Date().timeIntervalSinceReferenceDate - timestamp
        guard elapsed >= 0 else { return 0 }
        let duration = 0.18
        return max(0, 1 - (elapsed / duration))
    }

}
