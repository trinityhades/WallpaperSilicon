import SwiftUI
import AppKit

/// Small helper view that exposes the hosting NSWindow to SwiftUI so we can customize
/// the title bar and other window properties (hide title, make titlebar transparent,
/// enable full-size content view for custom header chrome).
struct WindowAccessor: NSViewRepresentable {
    var onGetWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // Defer to next runloop so the view has a window
        DispatchQueue.main.async {
            if let window = view.window {
                // Defensive: clear window title and remove any default toolbar
                window.title = ""
                window.toolbar = nil
                // Add a system visual effect view behind the title area so the traffic lights
                // retain the native frosted background when using a transparent titlebar.
                if let closeSuper = window.standardWindowButton(.closeButton)?.superview {
                    let bgId = NSUserInterfaceItemIdentifier("CustomTitlebarBackground")
                    if closeSuper.subviews.first(where: { $0.identifier == bgId }) == nil {
                        let effect = NSVisualEffectView(frame: closeSuper.bounds)
                        effect.autoresizingMask = [.width, .height]
                        if #available(macOS 11.0, *) {
                            effect.material = .titlebar
                        } else {
                            effect.material = .appearanceBased
                        }
                        // Use withinWindow so the visual effect composites with our
                        // window content (allows the app gradient to show through)
                        effect.blendingMode = .withinWindow
                        effect.state = .active
                        effect.identifier = bgId
                        // Insert beneath any existing titlebar controls
                        closeSuper.addSubview(effect, positioned: .below, relativeTo: nil)
                    }
                }

                // Debug: print top-level view hierarchy to diagnose layout issues
                if let content = window.contentView {
                    print("[WindowAccessor] contentView frame: \(content.frame), safeAreaInsets: \(content.safeAreaInsets)")
                    for sub in content.subviews {
                        print("[WindowAccessor] subview: \(type(of: sub)) frame=\(sub.frame)")
                    }
                }
            }
            self.onGetWindow(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window {
                window.title = ""
                window.toolbar = nil
                if let closeSuper = window.standardWindowButton(.closeButton)?.superview {
                    let bgId = NSUserInterfaceItemIdentifier("CustomTitlebarBackground")
                    if closeSuper.subviews.first(where: { $0.identifier == bgId }) == nil {
                        let effect = NSVisualEffectView(frame: closeSuper.bounds)
                        effect.autoresizingMask = [.width, .height]
                        if #available(macOS 11.0, *) {
                            effect.material = .titlebar
                        } else {
                            effect.material = .appearanceBased
                        }
                        // Use withinWindow so the visual effect composites with our
                        // window content (allows the app gradient to show through)
                        effect.blendingMode = .withinWindow
                        effect.state = .active
                        effect.identifier = bgId
                        closeSuper.addSubview(effect, positioned: .below, relativeTo: nil)
                    }
                }
                // Debug: print view hierarchy on updates as well
                if let content = window.contentView {
                    print("[WindowAccessor:update] contentView frame: \(content.frame), safeAreaInsets: \(content.safeAreaInsets)")
                    for sub in content.subviews {
                        print("[WindowAccessor:update] subview: \(type(of: sub)) frame=\(sub.frame)")
                    }
                }
            }
            self.onGetWindow(nsView.window)
        }
    }
}
