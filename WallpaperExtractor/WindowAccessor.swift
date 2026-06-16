import AppKit
import SwiftUI

/// Small helper view that exposes the hosting NSWindow to SwiftUI so we can customize
/// the title bar and other window properties.
struct WindowAccessor: NSViewRepresentable {
    var onGetWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            self.onGetWindow(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            self.onGetWindow(nsView.window)
        }
    }
}
