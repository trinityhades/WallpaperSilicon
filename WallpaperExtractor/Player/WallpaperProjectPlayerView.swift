import AVKit
import AppKit
import Combine
import CoreImage
import CoreText
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct WallpaperProjectPlayerView: View {
    let project: WallpaperProject
    let showChrome: Bool
    /// Keeps this copy quiet because another display already plays the same sound.
    let isSilentCopy: Bool
    let scriptRuntime: SceneScriptRuntime?
    let displayID: String?
    @State private var showsSceneOptions = false
    @AppStorage("wallpaperPlayerMuted") private var muted = false
    @AppStorage("sceneRenderWallpaperSchemeColor") private var wallpaperSchemeColorRaw = "0.12 0.08 1.0"
    @AppStorage("sceneRenderWallpaperScaleMode") private var wallpaperScaleModeRaw =
        SceneWallpaperScaleMode.cover.rawValue
    @AppStorage("sceneRenderWallpaperPosition") private var wallpaperPosition = 50.0
    @AppStorage("sceneRenderWallpaperVerticalPosition") private var wallpaperVerticalPosition = 50.0
    @AppStorage("sceneRenderWallpaperFlipHorizontally") private var wallpaperFlipHorizontally = false
    @AppStorage("sceneRenderWallpaperImageFilter") private var wallpaperImageFilterRaw =
        SceneWallpaperImageFilter.none.rawValue
    @AppStorage("sceneRenderWallpaperShowColorOptions") private var wallpaperShowColorOptions = false

    init(
        project: WallpaperProject,
        showChrome: Bool = true,
        isSilentCopy: Bool = false,
        scriptRuntime: SceneScriptRuntime? = nil,
        displayID: String? = nil
    ) {
        self.project = project.presetBase ?? project
        self.showChrome = showChrome
        self.isSilentCopy = isSilentCopy
        self.scriptRuntime = scriptRuntime
        self.displayID = displayID
    }

    var body: some View {
        VStack(spacing: 0) {
            if showChrome {
                HStack(spacing: 10) {
                    Image(systemName: iconName)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(project.title)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(project.kind.displayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        muted.toggle()
                    } label: {
                        Image(systemName: effectiveMuted ? "speaker.slash" : "speaker.wave.2")
                    }
                    .help(effectiveMuted ? "Unmute" : "Mute")
                    .accessibilityLabel(effectiveMuted ? "Unmute" : "Mute")

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([project.rootURL])
                    } label: {
                        Image(systemName: "folder")
                    }
                    .help("Show in Finder")
                    .accessibilityLabel("Show in Finder")

                    if project.kind == .scene {
                        Toggle(isOn: $showsSceneOptions) {
                            Label("Options", systemImage: "slider.horizontal.3")
                        }
                        .toggleStyle(.button)
                        .help("Adjust this wallpaper")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Divider()
            }

            Group {
                switch project.kind {
                case .web:
                    if let url = project.playableFileURL {
                        WallpaperAlignedContent(
                            contentSize: CGSize(width: 16, height: 9),
                            settings: wallpaperPropertySettings
                        ) {
                            WebWallpaperView(url: url, project: project, muted: effectiveMuted)
                        }
                    } else {
                        PlayerErrorView(message: "Missing web wallpaper file.")
                    }
                case .video:
                    if let url = project.playableFileURL {
                        AlignedVideoWallpaperView(
                            url: url,
                            muted: effectiveMuted,
                            settings: wallpaperPropertySettings)
                    } else {
                        PlayerErrorView(message: "Missing video wallpaper file.")
                    }
                case .image:
                    if let url = project.playableFileURL, let image = NSImage(contentsOf: url) {
                        WallpaperAlignedContent(
                            contentSize: image.size,
                            settings: wallpaperPropertySettings
                        ) {
                            Image(nsImage: image)
                                .resizable()
                                .interpolation(.high)
                        }
                    } else {
                        PlayerErrorView(message: "Missing image wallpaper file.")
                    }
                case .scene:
                    SceneWallpaperPlayerView(
                        project: project,
                        muted: effectiveMuted,
                        showDebugUI: showChrome,
                        scriptRuntime: scriptRuntime,
                        displayID: displayID,
                        showsOptions: $showsSceneOptions
                    )
                case .preset:
                    WallpaperAlignedContent(
                        contentSize: CGSize(width: 16, height: 9),
                        settings: wallpaperPropertySettings
                    ) {
                        PresetWallpaperPlayerView(project: project)
                    }
                case .unknown:
                    PlayerErrorView(message: "This project type is not playable yet.")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Previews show controls over the picture, which must keep their colors.
            .overlay { if !showChrome { HDRHighlightsView(displayID: displayID).allowsHitTesting(false) } }
        }
    }

    private var iconName: String {
        switch project.kind {
        case .scene: return "sparkles.rectangle.stack"
        case .preset: return "paintpalette"
        case .web: return "globe"
        case .video: return "film"
        case .image: return "photo"
        case .unknown: return "questionmark.app"
        }
    }

    private var effectiveMuted: Bool {
        if isSilentCopy { return true }
        if let id = displayID,
           let per = WallpaperDisplaySettings.shared.bool(forKey: "wallpaperPlayerMuted", displayID: id) {
            return per
        }
        return muted
    }

    private var wallpaperPropertySettings: SceneWallpaperPropertySettings {
        let schemeRaw = displayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderWallpaperSchemeColor", displayID: $0) } ?? wallpaperSchemeColorRaw
        let scaleRaw = displayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderWallpaperScaleMode", displayID: $0) } ?? wallpaperScaleModeRaw
        let positionVal = displayID.flatMap { WallpaperDisplaySettings.shared.double(forKey: "sceneRenderWallpaperPosition", displayID: $0) } ?? wallpaperPosition
        let verticalVal = displayID.flatMap { WallpaperDisplaySettings.shared.double(forKey: "sceneRenderWallpaperVerticalPosition", displayID: $0) } ?? wallpaperVerticalPosition
        let flipVal = displayID.flatMap { WallpaperDisplaySettings.shared.bool(forKey: "sceneRenderWallpaperFlipHorizontally", displayID: $0) } ?? wallpaperFlipHorizontally
        let imageFilterRaw = displayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderWallpaperImageFilter", displayID: $0) } ?? wallpaperImageFilterRaw
        let showColor = displayID.flatMap { WallpaperDisplaySettings.shared.bool(forKey: "sceneRenderWallpaperShowColorOptions", displayID: $0) } ?? wallpaperShowColorOptions

        return SceneWallpaperPropertySettings(
            schemeColor: wallpaperColor(from: schemeRaw),
            scaleMode: (SceneWallpaperScaleMode(rawValue: scaleRaw) ?? .cover).normalizedForDisplay,
            position: positionVal,
            flipHorizontally: flipVal,
            imageFilter: SceneWallpaperImageFilter(rawValue: imageFilterRaw) ?? .none,
            showColorOptions: showColor,
            verticalPosition: verticalVal)
    }

}

private struct AlignedVideoWallpaperView: View {
    let url: URL
    let muted: Bool
    let settings: SceneWallpaperPropertySettings
    @State private var contentSize = CGSize(width: 16, height: 9)

    var body: some View {
        WallpaperAlignedContent(contentSize: contentSize, settings: settings) {
            LoopingVideoView(url: url, muted: muted, videoGravity: .resize)
                .background(Color.black)
        }
        .task(id: url) {
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let naturalSize = try? await track.load(.naturalSize),
                  let transform = try? await track.load(.preferredTransform) else { return }
            let transformed = naturalSize.applying(transform)
            let resolved = CGSize(width: abs(transformed.width), height: abs(transformed.height))
            if resolved.width > 0, resolved.height > 0 {
                contentSize = resolved
            }
        }
    }
}

private struct WallpaperAlignedContent<Content: View>: View {
    let contentSize: CGSize
    let settings: SceneWallpaperPropertySettings
    @ViewBuilder var content: () -> Content

    var body: some View {
        GeometryReader { proxy in
            let fittedSize = fittedContentSize(in: proxy.size)
            let renderedSize = settings.scaleMode == .stretch ? proxy.size : fittedSize
            let placement = settings.placement(viewport: proxy.size, content: renderedSize)

            ZStack {
                Color.black
                content()
                    .frame(width: fittedSize.width, height: fittedSize.height)
                    .scaleEffect(
                        x: settings.scaleMode == .stretch
                            ? proxy.size.width / max(fittedSize.width, 1)
                            : 1,
                        y: settings.scaleMode == .stretch
                            ? proxy.size.height / max(fittedSize.height, 1)
                            : 1,
                        anchor: .center)
                    .modifier(WallpaperProjectImageFilterModifier(filter: settings.imageFilter))
                    .overlay {
                        if settings.showColorOptions {
                            settings.schemeColor
                                .opacity(0.16)
                                .blendMode(.overlay)
                                .allowsHitTesting(false)
                        }
                    }
                    .scaleEffect(x: settings.flipHorizontally ? -placement.scale : placement.scale, y: placement.scale, anchor: .center)
                    .position(x: proxy.size.width * 0.5 + placement.offset.width, y: proxy.size.height * 0.5 + placement.offset.height)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .background(Color.black)
    }

    private func fittedContentSize(in viewportSize: CGSize) -> CGSize {
        let contentWidth = max(contentSize.width, 1)
        let contentHeight = max(contentSize.height, 1)
        let fitScale = min(viewportSize.width / contentWidth, viewportSize.height / contentHeight)
        let coverScale = max(viewportSize.width / contentWidth, viewportSize.height / contentHeight)
        let scale: CGFloat
        switch settings.scaleMode {
        case .center, .fit:
            scale = 1
        case .cover:
            scale = coverScale
        case .fill, .free, .stretch:
            scale = fitScale
        }
        return CGSize(width: contentWidth * scale, height: contentHeight * scale)
    }
}

private struct WallpaperProjectImageFilterModifier: ViewModifier {
    let filter: SceneWallpaperImageFilter

    @ViewBuilder
    func body(content: Content) -> some View {
        switch filter {
        case .none:
            content
        case .grayscale:
            content.saturation(0)
        case .sepia:
            content
                .saturation(0.45)
                .colorMultiply(Color(red: 1.0, green: 0.84, blue: 0.58))
        case .invert:
            content.colorInvert()
        }
    }
}

private func wallpaperColor(from value: String) -> Color {
    let components = value
        .split { $0 == " " || $0 == "\t" || $0 == "," }
        .compactMap { Double($0) }
    guard components.count >= 3 else {
        return Color(red: 0.12, green: 0.08, blue: 1.0)
    }
    return Color(
        red: clamp(components[0], 0, 1),
        green: clamp(components[1], 0, 1),
        blue: clamp(components[2], 0, 1))
}

private struct PlayerErrorView: View {
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension WKWebView {
    /// WebKit has no public switch for the sound of a whole page. This one also covers Web Audio
    /// and frames, which a script in the page could not.
    func setAudioMuted(_ muted: Bool) {
        let selector = NSSelectorFromString("_setPageMuted:")
        guard responds(to: selector), let method = method(for: selector) else { return }
        typealias SetPageMuted = @convention(c) (AnyObject, Selector, UInt) -> Void
        unsafeBitCast(method, to: SetPageMuted.self)(self, selector, muted ? 1 : 0)
    }
}

private struct WebWallpaperView: NSViewRepresentable {
    let url: URL
    let project: WallpaperProject
    let muted: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(projectRootURL: project.rootURL)
    }

    func makeNSView(context: Context) -> WKWebView {
        SceneMouseTracker.shared.start(requireClickInteraction: requiresClickInteraction)
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let userController = WKUserContentController()
        let injection = """
            window.__receiveDesktopPointer = function(data) {
                try {
                    var nx = (data.normalized && data.normalized.x) || 0;
                    var ny = (data.normalized && data.normalized.y) || 0;
                    var lx = (data.local && data.local.x) || 0;
                    var ly = (data.local && data.local.y) || 0;
                    // Window points are CSS pixels, also on Retina displays.
                    var cssX = lx;
                    var cssY = ly;
                    var target = document.elementFromPoint(cssX, cssY) || document;
                    // Custom event for scripts that opt-in
                    try { window.dispatchEvent(new CustomEvent('desktoppointer', { detail: data })); } catch(e) {}

                    // Synthesize PointerEvent and MouseEvent on the element at the point
                    try {
                        var pointerInit = { pointerId: 1, bubbles: true, cancelable: true, clientX: cssX, clientY: cssY, pointerType: 'mouse', isPrimary: true };
                        var movePointer = new PointerEvent('pointermove', pointerInit);
                        target.dispatchEvent(movePointer);
                        var moveMouse = new MouseEvent('mousemove', { clientX: cssX, clientY: cssY, bubbles: true, cancelable: true });
                        target.dispatchEvent(moveMouse);
                    } catch(e) {}

                    window.__lastDesktopDown = window.__lastDesktopDown || false;
                    var down = !!data.down;
                    if (down && !window.__lastDesktopDown) {
                        try { target.dispatchEvent(new PointerEvent('pointerdown', { pointerId: 1, bubbles: true, clientX: cssX, clientY: cssY, pointerType: 'mouse', isPrimary: true })); } catch(e) {}
                        try { target.dispatchEvent(new MouseEvent('mousedown', { clientX: cssX, clientY: cssY, bubbles: true })); } catch(e) {}
                    } else if (!down && window.__lastDesktopDown) {
                        try { target.dispatchEvent(new PointerEvent('pointerup', { pointerId: 1, bubbles: true, clientX: cssX, clientY: cssY, pointerType: 'mouse', isPrimary: true })); } catch(e) {}
                        try { target.dispatchEvent(new MouseEvent('mouseup', { clientX: cssX, clientY: cssY, bubbles: true })); } catch(e) {}
                        try { target.dispatchEvent(new MouseEvent('click', { clientX: cssX, clientY: cssY, bubbles: true })); } catch(e) {}
                    }
                    window.__lastDesktopDown = down;
                } catch(e) {}
            };
            """
        userController.addUserScript(
            WKUserScript(
                source: injection, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        userController.addUserScript(
            WKUserScript(source: WebWallpaperBridge.script(for: project), injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        userController.add(context.coordinator, name: WebWallpaperBridge.audioMessage)
        configuration.userContentController = userController
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: "wallpapersilicon")

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.setAudioMuted(muted)
        context.coordinator.load(url: url, into: webView)
        return webView
    }

    private var requiresClickInteraction: Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let source = String(data: data, encoding: .utf8)?.lowercased() else { return false }
        return [
            "onclick", "onmousedown", "onpointerdown", "addeventlistener('click",
            "addeventlistener(\"click", "addeventlistener('mousedown",
            "addeventlistener(\"mousedown", "pointerdown", "touchstart",
        ].contains { source.contains($0) }
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        webView.setAudioMuted(muted)
        guard context.coordinator.loadedURL != url else { return }
        context.coordinator.load(url: url, into: webView)
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPointerForwarding()
        nsView.configuration.userContentController.removeScriptMessageHandler(
            forName: WebWallpaperBridge.audioMessage)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private let projectRootURL: URL
        let schemeHandler: WallpaperProjectSchemeHandler
        var loadedURL: URL?
        private weak var webViewRef: WKWebView?
        private var pointerTimer: Timer?
        private var wantsAudio = false

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            wantsAudio = true
        }

        /// Sound is only captured while a page on screen listens for it.
        private func forwardAudio(to webView: WKWebView) {
            guard wantsAudio, let window = webView.window,
                let spectrum = SystemAudioMonitor.shared.spectrum(
                    isVisible: window.occlusionState.contains(.visible)
                        && !WallpaperPlaybackPolicyController.shared.budget.isSuspended)
            else { return }
            webView.evaluateJavaScript(WebWallpaperBridge.audioCall(spectrum))
        }

        init(projectRootURL: URL) {
            self.projectRootURL = projectRootURL
            schemeHandler = WallpaperProjectSchemeHandler(rootURL: projectRootURL)
        }

        func load(url: URL, into webView: WKWebView) {
            wantsAudio = false
            let relativePath = Self.relativePath(from: projectRootURL, to: url)
            var components = URLComponents()
            components.scheme = "wallpapersilicon"
            components.host = "project"
            components.path = "/" + relativePath
            guard let targetURL = components.url else { return }
            webView.load(URLRequest(url: targetURL))
            webViewRef = webView
            loadedURL = url
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            startPointerForwarding(to: webView)
        }

        private func startPointerForwarding(to webView: WKWebView) {
            stopPointerForwarding()
            webViewRef = webView
            pointerTimer = Timer(
                timeInterval: 1.0 / 30.0,
                target: self,
                selector: #selector(forwardPointerState),
                userInfo: nil,
                repeats: true)
            if let timer = pointerTimer {
                RunLoop.main.add(timer, forMode: .common)
            }
        }

        @objc private func forwardPointerState() {
            guard let webView = webViewRef, let window = webView.window else { return }
            forwardAudio(to: webView)
            let viewRectInWindow = webView.convert(webView.bounds, to: nil)
            let screenRect = window.convertToScreen(viewRectInWindow)
            let state = SceneMouseTracker.shared.pointerState(referenceFrame: screenRect)
            guard state.count >= 4 else { return }
            let normalizedX = state[0]
            let normalizedY = state[1]
            // Already 0...1 from the top left corner.
            let localX = normalizedX * Double(screenRect.width)
            let localY = normalizedY * Double(screenRect.height)
            let jsonObject: [String: Any] = [
                "normalized": ["x": normalizedX, "y": normalizedY],
                "local": ["x": localX, "y": localY],
                "down": state[2],
                "click": state[3],
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: jsonObject),
                  let json = String(data: data, encoding: .utf8) else { return }
            webView.evaluateJavaScript(
                "window.__receiveDesktopPointer && window.__receiveDesktopPointer(\(json));")
        }

        func stopPointerForwarding() {
            pointerTimer?.invalidate()
            pointerTimer = nil
            webViewRef = nil
        }

        private static func relativePath(from rootURL: URL, to fileURL: URL) -> String {
            let rootPath = rootURL.standardizedFileURL.path
            let filePath = fileURL.standardizedFileURL.path
            guard filePath == rootPath || filePath.hasPrefix(rootPath + "/") else {
                return fileURL.lastPathComponent
            }

            let relative = String(filePath.dropFirst(rootPath.count)).trimmingCharacters(
                in: CharacterSet(charactersIn: "/"))
            return relative.isEmpty ? fileURL.lastPathComponent : relative
        }
    }
}

private final class WallpaperProjectSchemeHandler: NSObject, WKURLSchemeHandler {
    private let rootURL: URL

    init(rootURL: URL) {
        self.rootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let requestURL = urlSchemeTask.request.url,
            let fileURL = resolvedFileURL(for: requestURL),
            FileManager.default.fileExists(atPath: fileURL.path)
        else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }

        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let range = byteRange(
                from: urlSchemeTask.request.value(forHTTPHeaderField: "Range"),
                fileSize: fileSize)
            let data: Data
            let status: Int
            var headers: [String: String] = [
                "Accept-Ranges": "bytes",
                "Cache-Control": "private, max-age=3600",
                "Content-Type": UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType
                    ?? "application/octet-stream",
            ]

            if let range {
                let handle = try FileHandle(forReadingFrom: fileURL)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(range.lowerBound))
                data = try handle.read(upToCount: Int(range.count)) ?? Data()
                status = 206
                headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(fileSize)"
            } else {
                data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
                status = 200
            }
            headers["Content-Length"] = String(data.count)

            guard let response = HTTPURLResponse(
                url: requestURL,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers)
            else {
                throw URLError(.badServerResponse)
            }
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } catch {
            urlSchemeTask.didFailWithError(error)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private func resolvedFileURL(for requestURL: URL) -> URL? {
        let relative = requestURL.path.removingPercentEncoding?
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        let candidate = rootURL.appendingPathComponentsSafe(relative)
            .resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path == rootURL.path || candidate.path.hasPrefix(rootURL.path + "/") else {
            return nil
        }
        return candidate
    }

    private func byteRange(from header: String?, fileSize: Int64) -> Range<Int64>? {
        guard let header, header.hasPrefix("bytes=") else { return nil }
        let value = header.dropFirst("bytes=".count)
        let pieces = value.split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count == 2, let start = Int64(pieces[0]), start >= 0, start < fileSize else {
            return nil
        }
        let requestedEnd = Int64(pieces[1]) ?? (fileSize - 1)
        let end = min(fileSize - 1, max(start, requestedEnd))
        return start..<(end + 1)
    }
}

struct LoopingVideoView: NSViewRepresentable {
    let url: URL
    let muted: Bool
    let videoGravity: AVLayerVideoGravity

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = videoGravity
        view.allowsPictureInPicturePlayback = false
        context.coordinator.configure(view: view, url: url, muted: muted)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        view.videoGravity = videoGravity
        context.coordinator.configure(view: view, url: url, muted: muted)
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        coordinator.stop()
        view.player = nil
    }

    final class Coordinator {
        private var currentURL: URL?
        private var endObserver: NSObjectProtocol?
        private(set) var player: AVPlayer?

        func configure(view: AVPlayerView, url: URL, muted: Bool) {
            if currentURL != url {
                stop()
                let newPlayer = AVPlayer(url: url)
                newPlayer.actionAtItemEnd = .none
                newPlayer.isMuted = muted
                player = newPlayer
                currentURL = url
                view.player = newPlayer
                endObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: newPlayer.currentItem,
                    queue: .main
                ) { [weak newPlayer] _ in
                    newPlayer?.seek(to: .zero)
                    newPlayer?.play()
                }
                newPlayer.play()
            } else {
                player?.isMuted = muted
                if view.player !== player {
                    view.player = player
                }
            }
        }

        func stop() {
            player?.pause()
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
                self.endObserver = nil
            }
            player = nil
            currentURL = nil
        }
    }
}

struct PresetWallpaperPlayerView: View {
    let project: WallpaperProject

    @StateObject private var model = PresetWallpaperModel()

    var body: some View {
        Group {
            if let errorMessage = model.errorMessage {
                PlayerErrorView(message: errorMessage)
            } else if let renderer = model.renderer {
                TimelineView(.animation) { context in
                    let image = renderer.renderFrame(
                        at: context.date.timeIntervalSinceReferenceDate)
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .background(Color.black)
                }
            } else {
                ProgressView("Loading preset...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .tint(.white)
                    .background(Color.black)
            }
        }
        .task(id: project.id) {
            await model.load(project: project)
        }
    }
}

@MainActor
private final class PresetWallpaperModel: ObservableObject {
    @Published var renderer: PresetWallpaperRenderer?
    @Published var errorMessage: String?

    func load(project: WallpaperProject) async {
        do {
            renderer = try PresetWallpaperRenderer(project: project)
            errorMessage = nil
        } catch {
            renderer = nil
            errorMessage = error.localizedDescription
        }
    }
}

@MainActor
private final class PresetWallpaperRenderer {
    private let project: WallpaperProject
    private let configuration: PresetProjectFile
    private let canvasSize: CGSize
    private let ciContext: CIContext
    private let startTime = Date()
    private let seed: UInt64
    private let backgroundImage: CIImage?
    private let gradientImage: CIImage?
    private let foregroundImage: CIImage?
    private let bannerImage: CIImage?
    private let snapshotOverlayImage: CIImage?
    private let fallbackPreviewImage: CIImage?

    init(project: WallpaperProject) throws {
        self.project = project
        let data: Data
        guard let jsonURL = project.projectJSONURL else {
            throw WallpaperProjectError.unreadableProjectJSON(project.rootURL)
        }
        data = try Data(contentsOf: jsonURL)
        let decoder = JSONDecoder()
        configuration = try decoder.decode(PresetProjectFile.self, from: data)
        ciContext = CIContext(options: [.cacheIntermediates: true])

        let previewCI = project.previewURL.flatMap(Self.loadCIImage(from:))
        fallbackPreviewImage = previewCI
        canvasSize = Self.inferCanvasSize(
            preview: previewCI, configuration: configuration, project: project)
        seed = Self.makeSeed(configuration: configuration)

        backgroundImage = Self.loadCIImage(
            from: configuration.preset.backgroundURL(in: project.rootURL))
        gradientImage = Self.loadCIImage(
            from: configuration.preset.customGradientURL(in: project.rootURL))
        foregroundImage = Self.loadCIImage(
            from: configuration.preset.foregroundURL(in: project.rootURL))
        bannerImage = Self.loadCIImage(
            from: configuration.preset.customBannerURL(in: project.rootURL))
        snapshotOverlayImage = Self.loadCIImage(
            from: configuration.snapshotoverlay.map { project.rootURL.appendingPathComponent($0) })
    }

    func renderFrame(at time: TimeInterval) -> NSImage {
        let extent = CGRect(origin: .zero, size: canvasSize)
        let source = buildBaseImage(extent: extent, time: time)
        guard let cgImage = ciContext.createCGImage(source, from: extent) else {
            return NSImage(size: canvasSize)
        }
        return NSImage(cgImage: cgImage, size: canvasSize)
    }

    private func buildBaseImage(extent: CGRect, time: TimeInterval) -> CIImage {
        var current = backgroundLayer(extent: extent)
        current = compositeIfNeeded(current, image: gradientImage, extent: extent, opacity: 1)
        if configuration.preset.backAndForeground ?? false {
            current = compositeIfNeeded(current, image: foregroundImage, extent: extent, opacity: 1)
        }
        current = applyBannerIfNeeded(current, extent: extent, time: time)
        current = compositeIfNeeded(
            current, image: snapshotOverlayImage, extent: extent, opacity: 0.8)
        current = applyChromaticAberration(current, extent: extent, time: time)
        current = applyGlyphField(current, extent: extent, time: time)
        current = applyRainField(current, extent: extent, time: time)
        current = applyNoise(current, extent: extent, time: time)
        current = applyColorAdjustment(current, extent: extent)
        current = applyBloom(current, extent: extent)
        current = applyEdgeFade(current, extent: extent)
        return current.cropped(to: extent)
    }

    private func backgroundLayer(extent: CGRect) -> CIImage {
        if let backgroundImage {
            return Self.fit(
                backgroundImage, to: extent,
                flipHorizontally: configuration.preset.alignmentfliph ?? false)
        }
        if let gradientImage {
            return Self.fit(
                gradientImage, to: extent,
                flipHorizontally: configuration.preset.alignmentfliph ?? false)
        }
        if let fallbackPreviewImage {
            return Self.fit(fallbackPreviewImage, to: extent, flipHorizontally: false)
        }
        return CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
    }

    private func applyBannerIfNeeded(_ image: CIImage, extent: CGRect, time: TimeInterval)
        -> CIImage
    {
        guard configuration.preset.useBanner ?? false,
            let bannerImage
        else {
            return image
        }
        let bannerScale = min(extent.width / max(bannerImage.extent.width, 1), 0.72)
        let bannerHeight = bannerImage.extent.height * bannerScale
        let bannerWidth = bannerImage.extent.width * bannerScale
        let x = (extent.width - bannerWidth) * 0.5
        let y = extent.height - bannerHeight - max(16, extent.height * 0.05) + sin(time * 1.5) * 2
        let translated =
            bannerImage
            .transformed(by: CGAffineTransform(scaleX: bannerScale, y: bannerScale))
            .transformed(by: CGAffineTransform(translationX: x, y: y))
        let adjusted = Self.colorAdjusted(
            translated,
            brightness: (configuration.preset.brightnessBanner ?? 1) - 1,
            contrast: 1,
            saturation: 1,
            hueDegrees: 0)
        return Self.composite(image, over: adjusted.cropped(to: extent))
    }

    private func applyChromaticAberration(_ image: CIImage, extent: CGRect, time: TimeInterval)
        -> CIImage
    {
        let shift = CGFloat(configuration.preset.chromaticAberationShift ?? 0)
        guard shift != 0 else { return image }
        let rotation =
            ((configuration.preset.chromaticAberationRotation ?? 0) + time * 12)
            * .pi / 180
        let offset = CGVector(dx: cos(rotation) * shift, dy: sin(rotation) * shift)
        let red = Self.channel(image, red: 1, green: 0, blue: 0)
            .transformed(by: CGAffineTransform(translationX: offset.dx, y: offset.dy))
        let green = Self.channel(image, red: 0, green: 1, blue: 0)
        let blue = Self.channel(image, red: 0, green: 0, blue: 1)
            .transformed(by: CGAffineTransform(translationX: -offset.dx, y: -offset.dy))
        return Self.composite(Self.composite(red, over: green), over: blue).cropped(to: extent)
    }

    private func applyGlyphField(_ image: CIImage, extent: CGRect, time: TimeInterval) -> CIImage {
        guard (configuration.preset.glyphCount ?? 0) > 0 else { return image }
        let overlay = glyphOverlay(extent: extent, time: time)
        return Self.composite(image, over: overlay)
    }

    private func applyRainField(_ image: CIImage, extent: CGRect, time: TimeInterval) -> CIImage {
        guard
            (configuration.preset.rainSpeedValue ?? 0) > 0
                || (configuration.preset.rainLengthValue ?? 0) > 0
                || (configuration.preset.rainSpacingValue ?? 0) > 0
                || (configuration.preset.rainSpeed ?? false)
                || (configuration.preset.rainLength ?? false)
                || (configuration.preset.rainSpacing ?? false)
        else {
            return image
        }
        let overlay = rainOverlay(extent: extent, time: time)
        return Self.composite(image, over: overlay)
    }

    private func applyNoise(_ image: CIImage, extent: CGRect, time: TimeInterval) -> CIImage {
        let strength = CGFloat(configuration.preset.noiseStrength ?? 0)
        guard strength > 0 || (configuration.preset.noise ?? false) else { return image }
        let scale = max(0.2, CGFloat(configuration.preset.noiseScale ?? 20))
        let exponent = max(0.1, CGFloat(configuration.preset.noiseExponent ?? 2.0))
        let random = CIFilter(name: "CIRandomGenerator")?.outputImage ?? CIImage(color: .clear)
        let shifted =
            random
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            .transformed(by: CGAffineTransform(translationX: time * 12, y: time * 7))
            .cropped(to: extent)
        let contrasted = Self.colorAdjusted(
            shifted,
            brightness: -0.08,
            contrast: 1.6,
            saturation: 0,
            hueDegrees: 0)
        let gamma = contrasted.applyingFilter("CIGammaAdjust", parameters: ["inputPower": exponent])
        let tinted = Self.tint(gamma, with: schemeColor())
        return Self.blend(image, overlay: tinted, blendMode: .softLight, opacity: strength)
    }

    private func applyColorAdjustment(_ image: CIImage, extent: CGRect) -> CIImage {
        let brightnessMin = configuration.preset.brightnessMin ?? 1
        let brightnessMax = configuration.preset.brightnessMax ?? 1
        let averageBrightness = ((brightnessMin + brightnessMax) * 0.5) - 1
        var result = Self.colorAdjusted(
            image, brightness: averageBrightness, contrast: 1, saturation: 1, hueDegrees: 0)

        if configuration.preset.wec_e ?? false {
            let brightness = ((configuration.preset.wec_brs ?? 50) - 50) / 100
            let contrast = max(0.1, (configuration.preset.wec_con ?? 50) / 50)
            let saturation = max(0, (configuration.preset.wec_sa ?? 50) / 50)
            let hue = ((configuration.preset.wec_hue ?? 50) - 50) / 50 * 180
            result = Self.colorAdjusted(
                result, brightness: brightness, contrast: contrast, saturation: saturation,
                hueDegrees: hue)
        }

        if configuration.preset.wec_e ?? false {
            let scheme = schemeColor()
            let overlay = CIImage(
                color: CIColor(
                    red: scheme.redComponent, green: scheme.greenComponent,
                    blue: scheme.blueComponent, alpha: 0.16)
            ).cropped(to: extent)
            result = Self.blend(result, overlay: overlay, blendMode: .multiply, opacity: 0.08)
        }
        if let coloring = configuration.preset.coloring?.lowercased(), !coloring.isEmpty {
            let opacity = coloring.contains("strong") ? 0.18 : 0.08
            result = Self.blend(
                result, overlay: Self.schemeTint(extent: extent), blendMode: .screen,
                opacity: opacity)
        }
        return result
    }

    private func applyBloom(_ image: CIImage, extent: CGRect) -> CIImage {
        var result = image
        if configuration.preset.detailBloom ?? false {
            result = Self.bloom(
                result,
                radius: CGFloat(configuration.preset.detailBloomRadius ?? 0.06) * 200,
                intensity: CGFloat(configuration.preset.detailBloomIntensity ?? 0),
                threshold: CGFloat(configuration.preset.detailBloomThreshold ?? 0.5))
        }
        if configuration.preset.hdrBloom ?? false {
            let iterations = max(1, Int(configuration.preset.hdrBloomIterations ?? 1))
            for _ in 0..<iterations {
                result = Self.bloom(
                    result,
                    radius: CGFloat(configuration.preset.hdrBloomScatter ?? 0.5) * 50,
                    intensity: CGFloat(configuration.preset.hdrBloomIntensity ?? 0.2),
                    threshold: CGFloat(configuration.preset.hdrBloomThreshold ?? 0.25))
            }
        }
        return result.cropped(to: extent)
    }

    private func applyEdgeFade(_ image: CIImage, extent: CGRect) -> CIImage {
        let fadeLength = CGFloat(configuration.preset.fadeLength ?? 0)
        guard fadeLength > 0 else { return image }
        let radius = max(extent.width, extent.height) * 0.5
        let innerRadius = max(1, radius - fadeLength / 4)
        let mask = CIFilter(
            name: "CIRadialGradient",
            parameters: [
                "inputCenter": CIVector(x: extent.midX, y: extent.midY),
                "inputRadius0": innerRadius,
                "inputRadius1": radius,
            ])?.outputImage?.cropped(to: extent)
        guard let mask else { return image }
        return CIFilter(
            name: "CIBlendWithMask",
            parameters: [
                kCIInputImageKey: image,
                kCIInputBackgroundImageKey: CIImage(
                    color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)
                ).cropped(to: extent),
                kCIInputMaskImageKey: mask,
            ])?.outputImage?.cropped(to: extent) ?? image
    }

    private func glyphOverlay(extent: CGRect, time: TimeInterval) -> CIImage {
        let grid = max(1, Int(configuration.preset.glyphColRowCount ?? 12))
        let maxGlyphs = max(1, Int(configuration.preset.glyphCount ?? Double(grid * grid)))
        let fontSize = max(4, CGFloat(configuration.preset.glyphRenderDimension ?? 5) * 2.5)
        let pool = glyphPool()
        let speed = CGFloat(configuration.preset.glyphChangeRateValue ?? 3.86)
        let randomness = CGFloat(configuration.preset.glyphChangeRateRandom ?? 10)
        let direction = animationVector(
            from: configuration.preset.direction, animDirection: configuration.preset.animDirection)
        let flip = (configuration.preset.alignmentfliph ?? false) ? -1.0 : 1.0

        let image = Self.bitmapImage(size: extent.size) { context, pixelSize in
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            context.setFillColor(NSColor.clear.cgColor)
            context.fill(CGRect(origin: .zero, size: pixelSize))

            let cellWidth = pixelSize.width / CGFloat(grid)
            let cellHeight = pixelSize.height / CGFloat(grid)
            let activeCount = min(maxGlyphs, grid * grid)
            let phase = time * Double(speed) * animationMultiplier()

            for index in 0..<activeCount {
                let row = index / grid
                let col = index % grid
                let jitter = deterministicDouble(index: index, phase: phase, randomness: randomness)
                let glyphIndex =
                    abs(deterministicInt(index: index, phase: phase, salt: 31)) % max(pool.count, 1)
                let character = pool[glyphIndex]
                let x = (CGFloat(col) + 0.5) * cellWidth
                let y = (CGFloat(row) + 0.5) * cellHeight
                let phaseOffset = CGFloat(phase) * 14
                let offsetX = CGFloat(direction.dx) * phaseOffset * CGFloat(flip)
                let offsetY = CGFloat(direction.dy) * phaseOffset
                let opacity = CGFloat(0.15 + jitter * 0.85)
                let glyphColor = schemeColor().withAlphaComponent(opacity)
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
                    .foregroundColor: glyphColor,
                ]
                let text = NSAttributedString(string: character, attributes: attributes)
                let line = CTLineCreateWithAttributedString(text)
                context.saveGState()
                context.translateBy(x: x + offsetX, y: y + offsetY)
                context.scaleBy(x: 1, y: -1)
                context.translateBy(x: -cellWidth * 0.25, y: -fontSize * 0.5)
                CTLineDraw(line, context)
                context.restoreGState()
            }
        }
        return Self.ciImage(from: image) ?? CIImage(color: .clear).cropped(to: extent)
    }

    private func rainOverlay(extent: CGRect, time: TimeInterval) -> CIImage {
        let baseSpacing = CGFloat(configuration.preset.rainSpacingValue ?? 0.34) * 48
        let spacingJitter = CGFloat(configuration.preset.rainSpacingRandom ?? 1)
        let length = max(8, CGFloat(configuration.preset.rainLengthValue ?? 1.49) * 72)
        let lengthJitter = CGFloat(configuration.preset.rainLengthRandom ?? 3) * 12
        let speed = CGFloat(configuration.preset.rainSpeedValue ?? 7.95)
        let speedJitter = CGFloat(configuration.preset.rainSpeedRandom ?? 1.92)
        let direction = animationVector(
            from: configuration.preset.direction, animDirection: configuration.preset.animDirection)
        let brightness = CGFloat(configuration.preset.brightnessMin ?? 0.95)
        let lineCount = max(8, Int(extent.width / max(baseSpacing, 4)))

        let image = Self.bitmapImage(size: extent.size) { context, pixelSize in
            context.setFillColor(NSColor.clear.cgColor)
            context.fill(CGRect(origin: .zero, size: pixelSize))
            context.setStrokeColor(schemeColor().withAlphaComponent(0.18).cgColor)
            context.setLineWidth(max(1, pixelSize.width / 500))

            for index in 0..<lineCount {
                let seedOffset = deterministicDouble(
                    index: index, phase: time, randomness: Double(spacingJitter))
                let x = CGFloat(index) * baseSpacing + CGFloat(seedOffset) * baseSpacing * 0.4
                let travel =
                    CGFloat(time) * speed * animationMultiplier() * (1 + seedOffset * speedJitter)
                    * CGFloat(direction.dy == 0 ? 1 : direction.dy)
                let top =
                    pixelSize.height
                    - (travel.truncatingRemainder(dividingBy: pixelSize.height + length))
                let xPos = x.truncatingRemainder(dividingBy: max(pixelSize.width, 1))
                let jitterScale = min(CGFloat(0.4), lengthJitter / 30)
                let localLength = length * (1 + CGFloat(seedOffset) * jitterScale)
                context.move(to: CGPoint(x: xPos, y: top))
                context.addLine(
                    to: CGPoint(
                        x: xPos + CGFloat(direction.dx) * 2, y: top - localLength * brightness))
                context.strokePath()
            }
        }
        return Self.ciImage(from: image) ?? CIImage(color: .clear).cropped(to: extent)
    }

    private func glyphPool() -> [String] {
        if let glyphs = configuration.preset.glyphs, !glyphs.isEmpty {
            return glyphs.flatMap { Array($0).map(String.init) }.filter { !$0.isEmpty }
        }
        if let glyphMap = configuration.preset.glyphMap, !glyphMap.isEmpty {
            let path = project.rootURL.appendingPathComponent(glyphMap)
            if FileManager.default.fileExists(atPath: path.path) {
                return ["@", "#", "$", "%", "&", "*", "+", "="]
            }
            return Array(glyphMap).map(String.init).filter { !$0.isEmpty }
        }
        return Array("./\\|[]{}()<>+=-_:;*#%@01").map(String.init)
    }

    private func animationVector(from direction: String?, animDirection: String?) -> CGVector {
        let dir = (direction ?? animDirection ?? "down").lowercased()
        switch dir {
        case "up": return CGVector(dx: 0, dy: 1)
        case "left": return CGVector(dx: -1, dy: 0)
        case "right": return CGVector(dx: 1, dy: 0)
        case "up-left", "upleft": return CGVector(dx: -0.75, dy: 0.75)
        case "up-right", "upright": return CGVector(dx: 0.75, dy: 0.75)
        case "down-left", "downleft": return CGVector(dx: -0.75, dy: -0.75)
        case "down-right", "downright": return CGVector(dx: 0.75, dy: -0.75)
        default: return CGVector(dx: 0, dy: -1)
        }
    }

    private func deterministicDouble(index: Int, phase: Double, randomness: Double) -> Double {
        let raw = deterministicUInt64(index: index, phase: phase, salt: 17)
        let normalized = Double(raw % 10_000) / 10_000
        let intensity = min(1, randomness / 10)
        return (normalized - 0.5) * intensity * 2
    }

    private func deterministicInt(index: Int, phase: Double, salt: UInt64) -> Int {
        Int(deterministicUInt64(index: index, phase: phase, salt: salt) & 0x7fff_ffff)
    }

    private func deterministicUInt64(index: Int, phase: Double, salt: UInt64) -> UInt64 {
        var value = seed &+ UInt64(index &* 1_664_525)
        value &+= UInt64(bitPattern: Int64(phase * 1000)) &* 1_013_904_223
        value &+= salt &* 97
        value ^= value >> 33
        value &*= 0xff51_afd7_ed55_8ccd
        value ^= value >> 33
        value &*= 0xc4ce_b9fe_1a85_ec53
        value ^= value >> 33
        return value
    }

    private func schemeColor() -> NSColor {
        let values = Self.parseVector(
            configuration.preset.schemecolor, fallback: [0.12, 0.08, 1.0])
        let divisor: Double = values.prefix(3).contains { $0 > 1 } ? 255 : 1
        return NSColor(
            calibratedRed: CGFloat(values.value(at: 0, fallback: 0.12) / divisor),
            green: CGFloat(values.value(at: 1, fallback: 0.08) / divisor),
            blue: CGFloat(values.value(at: 2, fallback: 1.0) / divisor),
            alpha: 1)
    }

    private static func parseVector(_ value: String?, fallback: [Double]) -> [Double] {
        guard let value else { return fallback }
        let parsed =
            value
            .split { $0 == " " || $0 == "\t" || $0 == "," }
            .compactMap { Double($0) }
        return parsed.isEmpty ? fallback : parsed
    }

    private func animationMultiplier() -> Double {
        switch configuration.preset.animation?.lowercased() {
        case "fast", "speedy": return 1.5
        case "slow": return 0.65
        case "pulse": return 1.1
        case "scroll": return 1.25
        default: return 1
        }
    }

    private static func makeSeed(configuration: PresetProjectFile) -> UInt64 {
        let title = configuration.title ?? ""
        let dependency = configuration.dependency ?? ""
        let contentRating = configuration.contentrating ?? ""
        let ratingSex = configuration.ratingsex ?? ""
        let ratingViolence = configuration.ratingviolence ?? ""
        let visibility = configuration.visibility ?? ""
        let randomizerInfo = configuration.randomizerInfo ?? ""
        let tags = configuration.tags?.joined(separator: ",") ?? ""
        let seedValue = configuration.preset._d0 ?? ""
        let pieces = [
            title,
            dependency,
            contentRating,
            ratingSex,
            ratingViolence,
            visibility,
            randomizerInfo,
            tags,
            seedValue,
        ]
        .joined(separator: "|")
        return pieces.utf8.reduce(1_469_598_103_934_665_603) { partial, byte in
            (partial ^ UInt64(byte)) &* 1_099_511_628_211
        }
    }

    private static func inferCanvasSize(
        preview: CIImage?, configuration: PresetProjectFile, project: WallpaperProject
    ) -> CGSize {
        if let preview {
            return preview.extent.size
        }
        if let gradient = loadCIImage(
            from: configuration.preset.customGradientURL(in: project.rootURL))
        {
            return gradient.extent.size
        }
        if let background = loadCIImage(
            from: configuration.preset.backgroundURL(in: project.rootURL))
        {
            return background.extent.size
        }
        if let banner = loadCIImage(from: configuration.preset.customBannerURL(in: project.rootURL))
        {
            return CGSize(
                width: max(1280, banner.extent.width * 2),
                height: max(720, banner.extent.height * 2))
        }
        return CGSize(width: 1920, height: 1080)
    }

    private static func loadCIImage(from url: URL?) -> CIImage? {
        guard let url else { return nil }
        guard let image = NSImage(contentsOf: url) else { return nil }
        return ciImage(from: image)
    }

    private static func ciImage(from image: NSImage) -> CIImage? {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return CIImage(cgImage: cgImage)
        }
        guard let tiff = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiff),
            let cgImage = bitmap.cgImage
        else {
            return nil
        }
        return CIImage(cgImage: cgImage)
    }

    private static func fit(_ image: CIImage, to extent: CGRect, flipHorizontally: Bool) -> CIImage
    {
        let scale = max(
            extent.width / max(image.extent.width, 1), extent.height / max(image.extent.height, 1))
        var transformed = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        if flipHorizontally {
            transformed =
                transformed
                .transformed(by: CGAffineTransform(scaleX: -1, y: 1))
                .transformed(by: CGAffineTransform(translationX: -extent.width, y: 0))
        }
        let dx = extent.midX - transformed.extent.midX
        let dy = extent.midY - transformed.extent.midY
        return transformed.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(
            to: extent)
    }

    private static func composite(_ background: CIImage, over foreground: CIImage) -> CIImage {
        CIFilter(
            name: "CISourceOverCompositing",
            parameters: [
                kCIInputImageKey: foreground,
                kCIInputBackgroundImageKey: background,
            ])?.outputImage ?? background
    }

    private static func blend(
        _ background: CIImage, overlay: CIImage, blendMode: CGBlendMode, opacity: CGFloat
    ) -> CIImage {
        let tinted = overlay.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity),
            ])
        let filterName: String
        switch blendMode {
        case .multiply: filterName = "CIMultiplyBlendMode"
        case .screen: filterName = "CIScreenBlendMode"
        case .softLight: filterName = "CISoftLightBlendMode"
        case .overlay: filterName = "CIOverlayBlendMode"
        default: filterName = "CISourceOverCompositing"
        }
        return CIFilter(
            name: filterName,
            parameters: [
                kCIInputImageKey: tinted,
                kCIInputBackgroundImageKey: background,
            ])?.outputImage ?? background
    }

    private static func tint(_ image: CIImage, with color: NSColor?) -> CIImage {
        guard let color else { return image }
        return image.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(x: color.redComponent, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: color.greenComponent, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: color.blueComponent, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: color.alphaComponent),
            ])
    }

    private static func schemeTint(extent: CGRect) -> CIImage {
        return CIImage(color: CIColor(red: 0.12, green: 0.08, blue: 1.0, alpha: 0.16)).cropped(
            to: extent)
    }

    private static func colorAdjusted(
        _ image: CIImage,
        brightness: Double,
        contrast: Double,
        saturation: Double,
        hueDegrees: Double
    ) -> CIImage {
        let adjusted = image.applyingFilter(
            "CIColorControls",
            parameters: [
                kCIInputBrightnessKey: brightness,
                kCIInputContrastKey: contrast,
                kCIInputSaturationKey: saturation,
            ])
        guard hueDegrees != 0 else { return adjusted }
        return adjusted.applyingFilter(
            "CIHueAdjust",
            parameters: [
                kCIInputAngleKey: hueDegrees * .pi / 180
            ])
    }

    private static func bloom(
        _ image: CIImage, radius: CGFloat, intensity: CGFloat, threshold: CGFloat
    ) -> CIImage {
        let prepped = image.applyingFilter(
            "CIColorControls",
            parameters: [
                kCIInputBrightnessKey: -Double(threshold) * 0.2,
                kCIInputContrastKey: 1.2,
                kCIInputSaturationKey: 1.0,
            ])
        return prepped.applyingFilter(
            "CIBloom",
            parameters: [
                kCIInputRadiusKey: radius,
                kCIInputIntensityKey: intensity,
            ])
    }

    private static func channel(_ image: CIImage, red: CGFloat, green: CGFloat, blue: CGFloat)
        -> CIImage
    {
        image.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(x: red, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: green, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: blue, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
    }

    private static func bitmapImage(size: CGSize, draw: (CGContext, CGSize) -> Void) -> NSImage {
        let pixelSize = CGSize(
            width: max(1, size.width.rounded()), height: max(1, size.height.rounded()))
        let width = Int(pixelSize.width)
        let height = Int(pixelSize.height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo)
        else {
            return NSImage(size: pixelSize)
        }
        context.scaleBy(x: 1, y: -1)
        context.translateBy(x: 0, y: -pixelSize.height)
        draw(context, pixelSize)
        guard let cgImage = context.makeImage() else {
            return NSImage(size: pixelSize)
        }
        return NSImage(cgImage: cgImage, size: pixelSize)
    }

    private func compositeIfNeeded(
        _ image: CIImage, image overlay: CIImage?, extent: CGRect, opacity: CGFloat
    ) -> CIImage {
        guard let overlay else { return image }
        let normalized = overlay.cropped(to: extent)
        let alphaAdjusted = normalized.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity),
            ])
        return Self.composite(image, over: alphaAdjusted)
    }
}

private struct PresetProjectFile: Decodable {
    let contentrating: String?
    let dependency: String?
    let preset: PresetValues
    let preview: String?
    let ratingsex: String?
    let ratingviolence: String?
    let snapshotformat: Int?
    let snapshotoverlay: String?
    let tags: [String]?
    let title: String?
    let randomizerInfo: String?
    let visibility: String?

    enum CodingKeys: String, CodingKey {
        case contentrating
        case dependency
        case preset
        case preview
        case ratingsex
        case ratingviolence
        case snapshotformat
        case snapshotoverlay
        case tags
        case title
        case randomizerInfo
        case visibility
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        contentrating = try container.decodeFlexibleString(forKey: .contentrating)
        dependency = try container.decodeFlexibleString(forKey: .dependency)
        preset = try container.decode(PresetValues.self, forKey: .preset)
        preview = try container.decodeFlexibleString(forKey: .preview)
        ratingsex = try container.decodeFlexibleString(forKey: .ratingsex)
        ratingviolence = try container.decodeFlexibleString(forKey: .ratingviolence)
        snapshotformat = try container.decodeFlexibleDouble(forKey: .snapshotformat).map { Int($0) }
        snapshotoverlay = try container.decodeFlexibleString(forKey: .snapshotoverlay)
        tags = try container.decodeStringArray(forKey: .tags)
        title = try container.decodeFlexibleString(forKey: .title)
        randomizerInfo = try container.decodeFlexibleString(forKey: .randomizerInfo)
        visibility = try container.decodeFlexibleString(forKey: .visibility)
    }
}

private struct PresetValues: Decodable {
    let _d0: String?
    let alignmentfliph: Bool?
    let animDirection: String?
    let animation: String?
    let backAndForeground: Bool?
    let background: String?
    let blur: Double?
    let brightnessBanner: Double?
    let brightnessMax: Double?
    let brightnessMin: Double?
    let chromaticAberationRotation: Double?
    let chromaticAberationShift: Double?
    let coloring: String?
    let customBanner: String?
    let customGradient: String?
    let detailBloom: Bool?
    let detailBloomIntensity: Double?
    let detailBloomRadius: Double?
    let detailBloomThreshold: Double?
    let direction: String?
    let fadeLength: Double?
    let foreground: String?
    let glyphChangeRate: Bool?
    let glyphChangeRateRandom: Double?
    let glyphChangeRateValue: Double?
    let glyphColRowCount: Double?
    let glyphCount: Double?
    let glyphMap: String?
    let glyphRenderDimension: Double?
    let glyphs: [String]?
    let hdrBloom: Bool?
    let hdrBloomIntensity: Double?
    let hdrBloomIterations: Double?
    let hdrBloomScatter: Double?
    let hdrBloomSoftThreshold: Double?
    let hdrBloomThreshold: Double?
    let noise: Bool?
    let noiseExponent: Double?
    let noiseScale: Double?
    let noiseStrength: Double?
    let rainLength: Bool?
    let rainLengthRandom: Double?
    let rainLengthValue: Double?
    let rainSpacing: Bool?
    let rainSpacingRandom: Double?
    let rainSpacingValue: Double?
    let rainSpeed: Bool?
    let rainSpeedRandom: Double?
    let rainSpeedValue: Double?
    let randomizerInfo: String?
    let schemecolor: String?
    let useBanner: Bool?
    let wec_brs: Double?
    let wec_con: Double?
    let wec_e: Bool?
    let wec_hue: Double?
    let wec_sa: Double?

    enum CodingKeys: String, CodingKey {
        case _d0
        case alignmentfliph
        case animDirection
        case animation
        case backAndForeground
        case background
        case blur
        case brightnessBanner
        case brightnessMax
        case brightnessMin
        case chromaticAberationRotation
        case chromaticAberationShift
        case coloring
        case customBanner
        case customGradient
        case detailBloom
        case detailBloomIntensity
        case detailBloomRadius
        case detailBloomThreshold
        case direction
        case fadeLength
        case foreground
        case glyphChangeRate
        case glyphChangeRateRandom
        case glyphChangeRateValue
        case glyphColRowCount
        case glyphCount
        case glyphMap
        case glyphRenderDimension
        case glyphs
        case hdrBloom
        case hdrBloomIntensity
        case hdrBloomIterations
        case hdrBloomScatter
        case hdrBloomSoftThreshold
        case hdrBloomThreshold
        case noise
        case noiseExponent
        case noiseScale
        case noiseStrength
        case rainLength
        case rainLengthRandom
        case rainLengthValue
        case rainSpacing
        case rainSpacingRandom
        case rainSpacingValue
        case rainSpeed
        case rainSpeedRandom
        case rainSpeedValue
        case randomizerInfo
        case schemecolor
        case useBanner
        case wec_brs
        case wec_con
        case wec_e
        case wec_hue
        case wec_sa
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        _d0 = try container.decodeFlexibleString(forKey: ._d0)
        alignmentfliph = try container.decodeFlexibleBool(forKey: .alignmentfliph)
        animDirection = try container.decodeFlexibleString(forKey: .animDirection)
        animation = try container.decodeFlexibleString(forKey: .animation)
        backAndForeground = try container.decodeFlexibleBool(forKey: .backAndForeground)
        background = try container.decodeFlexibleString(forKey: .background)
        blur = try container.decodeFlexibleDouble(forKey: .blur)
        brightnessBanner = try container.decodeFlexibleDouble(forKey: .brightnessBanner)
        brightnessMax = try container.decodeFlexibleDouble(forKey: .brightnessMax)
        brightnessMin = try container.decodeFlexibleDouble(forKey: .brightnessMin)
        chromaticAberationRotation = try container.decodeFlexibleDouble(
            forKey: .chromaticAberationRotation)
        chromaticAberationShift = try container.decodeFlexibleDouble(
            forKey: .chromaticAberationShift)
        coloring = try container.decodeFlexibleString(forKey: .coloring)
        customBanner = try container.decodeFlexibleString(forKey: .customBanner)
        customGradient = try container.decodeFlexibleString(forKey: .customGradient)
        detailBloom = try container.decodeFlexibleBool(forKey: .detailBloom)
        detailBloomIntensity = try container.decodeFlexibleDouble(forKey: .detailBloomIntensity)
        detailBloomRadius = try container.decodeFlexibleDouble(forKey: .detailBloomRadius)
        detailBloomThreshold = try container.decodeFlexibleDouble(forKey: .detailBloomThreshold)
        direction = try container.decodeFlexibleString(forKey: .direction)
        fadeLength = try container.decodeFlexibleDouble(forKey: .fadeLength)
        foreground = try container.decodeFlexibleString(forKey: .foreground)
        glyphChangeRate = try container.decodeFlexibleBool(forKey: .glyphChangeRate)
        glyphChangeRateRandom = try container.decodeFlexibleDouble(forKey: .glyphChangeRateRandom)
        glyphChangeRateValue = try container.decodeFlexibleDouble(forKey: .glyphChangeRateValue)
        glyphColRowCount = try container.decodeFlexibleDouble(forKey: .glyphColRowCount)
        glyphCount = try container.decodeFlexibleDouble(forKey: .glyphCount)
        glyphMap = try container.decodeFlexibleString(forKey: .glyphMap)
        glyphRenderDimension = try container.decodeFlexibleDouble(forKey: .glyphRenderDimension)
        glyphs = try container.decodeStringArray(forKey: .glyphs)
        hdrBloom = try container.decodeFlexibleBool(forKey: .hdrBloom)
        hdrBloomIntensity = try container.decodeFlexibleDouble(forKey: .hdrBloomIntensity)
        hdrBloomIterations = try container.decodeFlexibleDouble(forKey: .hdrBloomIterations)
        hdrBloomScatter = try container.decodeFlexibleDouble(forKey: .hdrBloomScatter)
        hdrBloomSoftThreshold = try container.decodeFlexibleDouble(forKey: .hdrBloomSoftThreshold)
        hdrBloomThreshold = try container.decodeFlexibleDouble(forKey: .hdrBloomThreshold)
        noise = try container.decodeFlexibleBool(forKey: .noise)
        noiseExponent = try container.decodeFlexibleDouble(forKey: .noiseExponent)
        noiseScale = try container.decodeFlexibleDouble(forKey: .noiseScale)
        noiseStrength = try container.decodeFlexibleDouble(forKey: .noiseStrength)
        rainLength = try container.decodeFlexibleBool(forKey: .rainLength)
        rainLengthRandom = try container.decodeFlexibleDouble(forKey: .rainLengthRandom)
        rainLengthValue = try container.decodeFlexibleDouble(forKey: .rainLengthValue)
        rainSpacing = try container.decodeFlexibleBool(forKey: .rainSpacing)
        rainSpacingRandom = try container.decodeFlexibleDouble(forKey: .rainSpacingRandom)
        rainSpacingValue = try container.decodeFlexibleDouble(forKey: .rainSpacingValue)
        rainSpeed = try container.decodeFlexibleBool(forKey: .rainSpeed)
        rainSpeedRandom = try container.decodeFlexibleDouble(forKey: .rainSpeedRandom)
        rainSpeedValue = try container.decodeFlexibleDouble(forKey: .rainSpeedValue)
        randomizerInfo = try container.decodeFlexibleString(forKey: .randomizerInfo)
        schemecolor = try container.decodeFlexibleString(forKey: .schemecolor)
        useBanner = try container.decodeFlexibleBool(forKey: .useBanner)
        wec_brs = try container.decodeFlexibleDouble(forKey: .wec_brs)
        wec_con = try container.decodeFlexibleDouble(forKey: .wec_con)
        wec_e = try container.decodeFlexibleBool(forKey: .wec_e)
        wec_hue = try container.decodeFlexibleDouble(forKey: .wec_hue)
        wec_sa = try container.decodeFlexibleDouble(forKey: .wec_sa)
    }

    func backgroundURL(in root: URL) -> URL? { fileURL(for: background, in: root) }
    func customGradientURL(in root: URL) -> URL? { fileURL(for: customGradient, in: root) }
    func customBannerURL(in root: URL) -> URL? { fileURL(for: customBanner, in: root) }
    func foregroundURL(in root: URL) -> URL? { fileURL(for: foreground, in: root) }

    private func fileURL(for path: String?, in root: URL) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        let url = root.appendingPathComponent(path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

extension KeyedDecodingContainer {
    fileprivate func decodeFlexibleString(forKey key: Key) throws -> String? {
        try decodeIfPresent(SceneJSONValue.self, forKey: key)?.flexibleString
    }

    fileprivate func decodeFlexibleDouble(forKey key: Key) throws -> Double? {
        try decodeIfPresent(SceneJSONValue.self, forKey: key)?.doubleValue
    }

    fileprivate func decodeFlexibleBool(forKey key: Key) throws -> Bool? {
        try decodeIfPresent(SceneJSONValue.self, forKey: key)?.boolValue
    }

    fileprivate func decodeStringArray(forKey key: Key) throws -> [String] {
        guard let value = try decodeIfPresent(SceneJSONValue.self, forKey: key) else {
            return []
        }
        switch value {
        case .array(let values):
            return values.compactMap(\.flexibleString).filter { !$0.isEmpty }
        case .string(let string):
            return string.isEmpty ? [] : [string]
        case .object(let object):
            return object.values.compactMap(\.flexibleString).filter { !$0.isEmpty }
        default:
            return []
        }
    }

    fileprivate func decodeOptionalStringArray(forKey key: Key) throws -> [String?] {
        guard let value = try decodeIfPresent(SceneJSONValue.self, forKey: key) else {
            return []
        }
        switch value {
        case .array(let values):
            return values.map { value in
                guard let string = value.flexibleString, !string.isEmpty else { return nil }
                return string
            }
        case .string(let string):
            return string.isEmpty ? [] : [string]
        default:
            return try decodeStringArray(forKey: key).map(Optional.some)
        }
    }

    fileprivate func decodeLowercasedJSONDictionary(forKey key: Key) throws
        -> [String: SceneJSONValue]?
    {
        guard let dictionary = try decodeIfPresent([String: SceneJSONValue].self, forKey: key)
        else {
            return nil
        }
        var normalized: [String: SceneJSONValue] = [:]
        for (originalKey, value) in dictionary {
            let lowercasedKey = originalKey.lowercased()
            if normalized[lowercasedKey] == nil || originalKey == lowercasedKey {
                normalized[lowercasedKey] = value
            }
        }
        return normalized
    }
}
