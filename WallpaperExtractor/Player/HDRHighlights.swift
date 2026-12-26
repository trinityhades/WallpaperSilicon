import AppKit
import IOKit.ps
import QuartzCore
import SwiftUI

/// Makes the bright parts of any wallpaper brighter than normal white on displays that can show it.
///
/// Two layers lie over the finished picture, so this works the same for scenes, web pages, videos
/// and images. The first blends every color toward its square, which darkens all but the brightest.
/// The second multiplies the result by more than one. Black stays black, midtones about keep their
/// brightness and white reaches the peak.
nonisolated struct HDRHighlights: Equatable {
    static let enabledKey = "wallpaperHDRHighlights"
    static let strengthKey = "wallpaperHDRHighlightsStrength"
    static let pausesOnBatteryKey = "wallpaperHDRHighlightsPauseOnBattery"
    static let defaultStrength = 0.5
    /// The color value that keeps its brightness.
    static let pivot = 0.35

    /// What colors are multiplied by, in the display's encoded values.
    var gain = 1.0
    /// How much of the squared color is mixed in.
    var squareShare: Double { min(1, (1 - 1 / max(1, gain)) / (1 - Self.pivot)) }

    /// `strength` 0…1 asks for a white 2 to 8 times as bright. `headroom` is what the display can show.
    init(strength: Double, headroom: Double) {
        let peak = max(1, min(pow(2, 1 + 2 * min(1, max(0, strength))), headroom))
        gain = 1.055 * pow(peak, 1 / 2.4) - 0.055
    }

    static var isOnBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return source as String == kIOPMBatteryPowerKey
    }

    /// Whether highlights rest while the Mac runs on battery. They do unless the person says otherwise.
    @MainActor static func pausesOnBattery(displayID: String?) -> Bool {
        displayID.flatMap { WallpaperDisplaySettings.shared.bool(forKey: pausesOnBatteryKey, displayID: $0) }
            ?? UserDefaults.standard.object(forKey: pausesOnBatteryKey) as? Bool ?? true
    }

    @MainActor static func isSupported(on screen: NSScreen?) -> Bool {
        (screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1
    }
}

struct HDRHighlightsView: NSViewRepresentable {
    let displayID: String?

    func makeNSView(context: Context) -> HDRHighlightsLayerView { HDRHighlightsLayerView(displayID: displayID) }
    func updateNSView(_ view: HDRHighlightsLayerView, context: Context) {}
    static func dismantleNSView(_ view: HDRHighlightsLayerView, coordinator: ()) { view.stop() }
}

final class HDRHighlightsLayerView: NSView {
    private let displayID: String?
    private let square = CALayer(), gainLayer = CALayer()
    private var shownGain = 0.0
    private var observer: NSObjectProtocol?
    private var loop: Task<Void, Never>?
    /// Replaces the saved setting and the battery check in tests.
    var strengthOverride: Double?

    init(displayID: String?) {
        self.displayID = displayID
        super.init(frame: .zero)
        wantsLayer = true
        square.backgroundColor = NSColor.black.cgColor
        square.compositingFilter = "softLightBlendMode"
        gainLayer.compositingFilter = "multiplyBlendMode"
        for part in [square, gainLayer] {
            part.isHidden = true
            layer?.addSublayer(part)
        }
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.start() }
        }
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        square.frame = bounds
        gainLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { loop?.cancel(); loop = nil } else { start() }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
    }

    /// The saved strength, or nil while highlights are off.
    private var strength: Double? {
        if let strengthOverride { return strengthOverride }
        let shared = UserDefaults.standard, display = WallpaperDisplaySettings.shared
        let isOn = displayID.flatMap { display.bool(forKey: HDRHighlights.enabledKey, displayID: $0) }
            ?? shared.bool(forKey: HDRHighlights.enabledKey)
        guard isOn else { return nil }
        return displayID.flatMap { display.double(forKey: HDRHighlights.strengthKey, displayID: $0) }
            ?? shared.object(forKey: HDRHighlights.strengthKey) as? Double ?? HDRHighlights.defaultStrength
    }

    private var isAllowed: Bool {
        HDRHighlights.isSupported(on: window?.screen)
            && (strengthOverride != nil || !HDRHighlights.pausesOnBattery(displayID: displayID) || !HDRHighlights.isOnBattery)
            && !WallpaperPlaybackPolicyController.shared.budget.isSuspended
    }

    /// The display's headroom follows its brightness and grows over a second or two once something
    /// asks for it, so this keeps adjusting while highlights are on.
    private func start() {
        guard loop == nil, window != nil, strength != nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let strength = self.strength else { break }
                let settled = self.step(strength: strength)
                try? await Task.sleep(for: .milliseconds(settled ? 500 : 33))
            }
            guard !Task.isCancelled else { return }
            self?.hide()
            self?.loop = nil
        }
    }

    private func step(strength: Double) -> Bool {
        guard isAllowed, let screen = window?.screen else { hide(); return true }
        let target = HDRHighlights(strength: strength,
            headroom: screen.maximumExtendedDynamicRangeColorComponentValue).gain
        var next = target
        if shownGain > 0, abs(target - shownGain) > 0.01 { next = shownGain + (target - shownGain) * 0.15 }
        if shownGain == 0 { next = 1 }
        if next != shownGain { show(next) }
        return abs(target - next) < 0.001
    }

    private func hide() {
        guard shownGain != 0 else { return }
        shownGain = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        square.isHidden = true
        gainLayer.isHidden = true
        gainLayer.wantsExtendedDynamicRangeContent = false
        CATransaction.commit()
    }

    /// Internal so tests can draw the layers at a fixed gain.
    func show(_ gain: Double) {
        var curve = HDRHighlights(strength: 0, headroom: 1)
        curve.gain = gain
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The newer `preferredDynamicRange` does not raise the display's headroom on its own.
        gainLayer.wantsExtendedDynamicRangeContent = true
        square.opacity = Float(curve.squareShare)
        gainLayer.contents = Self.image(of: gain)
        square.isHidden = false
        gainLayer.isHidden = false
        CATransaction.commit()
        shownGain = gain
    }

    /// One color above white. Ordinary color values stop at 1, so this needs floating point.
    private static func image(of value: Double) -> CGImage? {
        let pixel: [Float] = [Float(value), Float(value), Float(value), 1]
        let data = pixel.withUnsafeBytes { Data($0) }
        guard let space = CGColorSpace(name: CGColorSpace.extendedSRGB),
            let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: 1, height: 1, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: 16, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
