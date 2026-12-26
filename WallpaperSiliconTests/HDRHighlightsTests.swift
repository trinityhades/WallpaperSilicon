import AppKit
import Metal
import QuartzCore
import SwiftUI
import WebKit
import XCTest
@testable import WallpaperSilicon

@MainActor
final class HDRHighlightsTests: XCTestCase {
    func testCurveKeepsBlackAndMidtonesAndStaysWithinTheDisplay() {
        func shown(_ value: Double, _ curve: HDRHighlights) -> Double {
            curve.gain * (value * (1 - curve.squareShare) + value * value * curve.squareShare)
        }
        for strength in [0, 0.5, 1] {
            let curve = HDRHighlights(strength: strength, headroom: 16)
            XCTAssertEqual(shown(0, curve), 0)
            XCTAssertEqual(shown(0.35, curve), 0.35, accuracy: 0.001)
            XCTAssertGreaterThan(shown(1, curve), 1.3)
        }
        XCTAssertEqual(HDRHighlights(strength: 1, headroom: 1).gain, 1, accuracy: 0.0001)
        XCTAssertEqual(HDRHighlights(strength: 1, headroom: 1).squareShare, 0, accuracy: 0.0001)
        XCTAssertLessThan(HDRHighlights(strength: 1, headroom: 2).gain, HDRHighlights(strength: 1, headroom: 8).gain)
    }

    /// Tests share the installed app's settings, so this only touches a display that does not exist.
    func testPausingOnBatteryCanBeTurnedOff() {
        let display = "hdr-battery-test", settings = WallpaperDisplaySettings.shared
        defer { settings.removeAll(for: display) }
        for value in [true, false] {
            settings.setBool(value, forKey: HDRHighlights.pausesOnBatteryKey, displayID: display)
            XCTAssertEqual(HDRHighlights.pausesOnBattery(displayID: display), value)
        }
    }

    private struct Gradient: NSViewRepresentable {
        func makeNSView(context: Context) -> WKWebView {
            let view = WKWebView()
            view.loadHTMLString("<body style='margin:0;background:linear-gradient(90deg,#000,#fff)'>", baseURL: nil)
            return view
        }
        func updateNSView(_ view: WKWebView, context: Context) {}
    }

    /// Captures stop at white, so this looks at the darker half; the test below looks beyond white.
    func testWebPageIsChangedInARealWindow() async throws {
        guard let screen = NSScreen.main, HDRHighlights.isSupported(on: screen) else { throw XCTSkip("Needs an HDR display.") }
        let display = "hdr-window-test"
        WallpaperDisplaySettings.shared.setBool(false, forKey: HDRHighlights.enabledKey, displayID: display)
        defer { WallpaperDisplaySettings.shared.removeAll(for: display) }
        let host = NSHostingView(rootView: Gradient().overlay { HDRHighlightsView(displayID: display) })
        let window = NSWindow(contentRect: CGRect(x: 60, y: 60, width: 320, height: 200), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        content.wantsLayer = true
        host.frame = content.bounds
        content.addSubview(host)
        window.contentView = content
        window.orderFrontRegardless()
        try await Task.sleep(for: .seconds(2))
        let before = try capture(window)
        func find(_ view: NSView) -> HDRHighlightsLayerView? {
            view as? HDRHighlightsLayerView ?? view.subviews.lazy.compactMap(find).first
        }
        let highlights = try XCTUnwrap(find(host))
        let headroom = screen.maximumExtendedDynamicRangeColorComponentValue
        highlights.strengthOverride = 0.5
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: nil)
        try await Task.sleep(for: .seconds(5))
        let after = try capture(window)
        let report = "headroom \(headroom) to \(screen.maximumExtendedDynamicRangeColorComponentValue) before \(before) after \(after)"
        add(XCTAttachment(string: report))
        XCTAssertGreaterThan(screen.maximumExtendedDynamicRangeColorComponentValue, 1.5, report)
        XCTAssertLessThan(after[1], before[1], report)
        XCTAssertEqual(after[3], before[3], accuracy: 0.06, report)
        XCTAssertGreaterThan(after[6], before[6] + 0.05, report)
    }

    func testWhiteGoesBeyondNormalWhite() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let frame = CGRect(x: 0, y: 0, width: 110, height: 10)
        let root = CALayer(), gradient = CAGradientLayer(), highlights = HDRHighlightsLayerView(displayID: "test")
        defer { highlights.stop() }
        root.frame = frame
        gradient.frame = frame
        gradient.colors = [NSColor.black.cgColor, NSColor.white.cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        root.addSublayer(gradient)
        highlights.frame = frame
        highlights.layout()
        highlights.show(1.8)
        for layer in try XCTUnwrap(highlights.layer?.sublayers) { root.addSublayer(layer) }
        CATransaction.flush()
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 110, height: 10, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let renderer = CARenderer(mtlTexture: texture, options: [
            kCARendererColorSpace: try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedSRGB)), kCARendererMetalCommandQueue: queue])
        renderer.layer = root
        renderer.bounds = frame
        for _ in 0..<3 {
            renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
            renderer.addUpdate(frame)
            renderer.render()
            renderer.endFrame()
            CATransaction.flush()
        }
        let done = try XCTUnwrap(queue.makeCommandBuffer())
        done.commit()
        done.waitUntilCompleted()
        var pixels = [Float16](repeating: 0, count: 110 * 10 * 4)
        texture.getBytes(&pixels, bytesPerRow: 110 * 8, from: MTLRegionMake2D(0, 0, 110, 10), mipmapLevel: 0)
        func value(_ x: Int) -> Double { Double(pixels[(5 * 110 + x) * 4]) }
        XCTAssertEqual(value(0), 0, accuracy: 0.02)
        XCTAssertEqual(value(38), 0.35, accuracy: 0.03)
        XCTAssertGreaterThan(value(109), 1.7)
    }

    private func capture(_ window: NSWindow) throws -> [Double] {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        let symbol = try XCTUnwrap(dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage"))
        let image = try XCTUnwrap(unsafeBitCast(symbol, to: Capture.self)(.null, 8, UInt32(window.windowNumber), 1)).takeRetainedValue()
        let bitmap = NSBitmapImageRep(cgImage: image)
        return (0...10).map { step in
            let x = min(image.width - 2, max(1, step * image.width / 10))
            return Double(bitmap.colorAt(x: x, y: image.height / 2)?.usingColorSpace(.sRGB)?.redComponent ?? -1)
        }
    }
}
