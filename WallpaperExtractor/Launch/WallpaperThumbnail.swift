import AppKit
import ImageIO
import SwiftUI

/// A wallpaper's preview image. Animated previews play while `isAnimating` is true.
struct WallpaperThumbnailView: View {
    let url: URL?
    var isAnimating = false
    @State private var image: NSImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The overlay keeps the image from driving the layout, whatever its shape.
        Rectangle()
            .fill(.quaternary)
            .overlay {
                if let image {
                    // Clipping hides the overflow but would still let it take clicks meant for a neighbour.
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).allowsHitTesting(false)
                } else {
                    Image(systemName: "photo").font(.title2).foregroundStyle(.tertiary)
                }
            }
            .overlay {
                if isAnimating, !reduceMotion, let url, url.pathExtension.lowercased() == "gif" {
                    AnimatedPreview(url: url).allowsHitTesting(false)
                }
            }
            .clipped()
            .task(id: url) {
                image = nil
                guard let url else { return }
                let thumbnail = await WallpaperThumbnailLoader.shared.thumbnail(for: url)
                guard !Task.isCancelled else { return }
                image = thumbnail
            }
            .accessibilityHidden(true)
    }
}

actor WallpaperThumbnailLoader {
    static let shared = WallpaperThumbnailLoader()
    private let cache = NSCache<NSURL, NSImage>()

    init() { cache.totalCostLimit = 96 * 1_024 * 1_024 }

    func thumbnail(for url: URL) -> NSImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source,
                // Many animated previews fade in from black, so use a frame from the middle.
                CGImageSourceGetCount(source) / 2,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 720,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: false,
                ] as CFDictionary)
        else { return nil }
        let image = NSImage(cgImage: cgImage, size: .zero)
        cache.setObject(image, forKey: url as NSURL, cost: cgImage.bytesPerRow * cgImage.height)
        return image
    }
}

/// Plays a GIF with aspect fill, decoding one frame at a time.
private struct AnimatedPreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.play(url)
        return view
    }

    func updateNSView(_ view: PreviewView, context: Context) {}

    static func dismantleNSView(_ view: PreviewView, coordinator: ()) { view.isStopped = true }

    final class PreviewView: NSView {
        var isStopped = false

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.contentsGravity = .resizeAspectFill
            layer?.masksToBounds = true
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func play(_ url: URL) {
            // ImageIO calls back on the main queue.
            CGAnimateImageAtURLWithBlock(url as CFURL, nil) { [weak self] _, frame, stop in
                MainActor.assumeIsolated {
                    guard let self, !self.isStopped else {
                        stop.pointee = true
                        return
                    }
                    self.layer?.contents = frame
                }
            }
        }
    }
}
