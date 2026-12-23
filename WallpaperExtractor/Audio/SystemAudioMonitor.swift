import Combine
import Foundation

/// Supplies the live spectrum to scene wallpapers.
///
/// Capture is off until the user turns it on. It then runs only while a visible
/// wallpaper keeps asking for the spectrum and stops shortly after the last
/// request, so hidden, paused and silent-by-design wallpapers cost nothing.
@MainActor
final class SystemAudioMonitor: ObservableObject {
    static let shared = SystemAudioMonitor(
        source: ProcessTapAudioSource(),
        // Tests must never record the machine they run on.
        isAvailable: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil)

    static let defaultsKey = "WallpaperSilicon.respondsToSystemAudio"

    enum Status: Equatable {
        case off
        /// Enabled, but no visible wallpaper uses sound.
        case waiting
        case listening
        case failed(String)
    }

    @Published private(set) var status: Status
    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.defaultsKey)
            stop()
            status = isEnabled ? .waiting : .off
        }
    }

    private let source: any SystemAudioSource
    private let isAvailable: Bool
    private let defaults: UserDefaults
    private let idleTimeout: Double
    private let leftAnalyzer = SceneAudioAnalyzer()
    private let rightAnalyzer = SceneAudioAnalyzer()
    private var normalizer = SceneAudioNormalizer()
    private var spectrum: SceneAudioSpectrum?
    private var lastRequest = 0.0
    private var lastUpdate: Double?
    private var idleTimer: Timer?
    private var session = 0

    init(source: any SystemAudioSource, isAvailable: Bool = true, defaults: UserDefaults = .standard,
        idleTimeout: Double = 2) {
        self.source = source
        self.isAvailable = isAvailable
        self.defaults = defaults
        self.idleTimeout = idleTimeout
        let enabled = defaults.bool(forKey: Self.defaultsKey)
        isEnabled = enabled
        status = enabled ? .waiting : .off
    }

    /// The spectrum for the frame being drawn, or nil while the feature is off.
    /// Only a wallpaper that is on screen starts capture or keeps it running.
    func spectrum(isVisible: Bool, at now: Double = ProcessInfo.processInfo.systemUptime) -> SceneAudioSpectrum? {
        guard isEnabled, isAvailable else { return nil }
        if case .failed = status { return nil }
        guard isVisible else { return spectrum }
        lastRequest = now
        if status != .listening { start() }
        // Several displays can draw within the same frame.
        if let lastUpdate, now - lastUpdate < 0.004 { return spectrum }
        let interval = min(0.25, now - (lastUpdate ?? now - 1.0 / 60))
        lastUpdate = now
        let samples = source.latest(duration: SceneAudioAnalyzer.window)
        let silence = [Double](repeating: 0, count: SceneAudioSpectrum.bandCount)
        let left = samples.map { leftAnalyzer.bands(samples: $0.left, sampleRate: $0.sampleRate) } ?? silence
        let right = samples.map { rightAnalyzer.bands(samples: $0.right, sampleRate: $0.sampleRate) } ?? silence
        spectrum = normalizer.next(left: left, right: right, interval: interval)
        return spectrum
    }

    func stopIfIdle(at now: Double = ProcessInfo.processInfo.systemUptime) {
        guard status == .listening, now - lastRequest > idleTimeout else { return }
        stop()
        status = .waiting
    }

    private func start() {
        session += 1
        let current = session
        status = .listening
        source.start { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, session == current, isEnabled else { return }
                stop()
                status = .failed(message)
            }
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.stopIfIdle() }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    private func stop() {
        idleTimer?.invalidate()
        idleTimer = nil
        if status == .listening { source.stop() }
        normalizer = SceneAudioNormalizer()
        spectrum = nil
        lastUpdate = nil
    }
}
