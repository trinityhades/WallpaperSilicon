import CoreAudio
import Foundation

nonisolated struct SystemAudioSamples: Sendable {
    let left: [Float]
    let right: [Float]
    let sampleRate: Double
}

/// Something that can hand out the most recent moment of sound.
nonisolated protocol SystemAudioSource: AnyObject, Sendable {
    /// Returns immediately; `onFailure` may be called later, on any thread.
    func start(onFailure: @escaping @Sendable (String) -> Void)
    func stop()
    /// The latest `duration` seconds, or nil when nothing arrived recently.
    func latest(duration: Double) -> SystemAudioSamples?
}

/// Keeps a fraction of a second of stereo sound in memory. Older samples are
/// overwritten; nothing is stored or sent anywhere.
nonisolated final class SystemAudioRingBuffer: @unchecked Sendable {
    private static let capacity = 16_384
    private let lock = NSLock()
    private var left = [Float](repeating: 0, count: capacity)
    private var right = [Float](repeating: 0, count: capacity)
    private var written = 0
    private var sampleRate = 0.0
    private var lastWrite = 0.0

    func reset(sampleRate: Double) {
        lock.withLock {
            self.sampleRate = sampleRate
            written = 0
            lastWrite = 0
            left = [Float](repeating: 0, count: Self.capacity)
            right = left
        }
    }

    func write(left leftSource: UnsafePointer<Float>, right rightSource: UnsafePointer<Float>,
        stride: Int, count: Int, now: Double = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            for index in max(0, count - Self.capacity)..<count {
                let slot = (written + index) % Self.capacity
                left[slot] = leftSource[index * stride]
                right[slot] = rightSource[index * stride]
            }
            written += count
            lastWrite = now
        }
    }

    func latest(duration: Double, now: Double = ProcessInfo.processInfo.systemUptime) -> SystemAudioSamples? {
        lock.withLock {
            let count = min(Self.capacity, Int(duration * sampleRate))
            // Playback that stops can stop delivering buffers altogether.
            guard count > 0, written >= count, now - lastWrite < 0.25 else { return nil }
            let slots = ((written - count)..<written).map { $0 % Self.capacity }
            return SystemAudioSamples(left: slots.map { left[$0] }, right: slots.map { right[$0] },
                sampleRate: sampleRate)
        }
    }
}

/// Listens to the Mac's sound output through a private Core Audio process tap.
/// The tap leaves playback untouched and never opens a microphone. macOS asks
/// the user for permission the first time; if they decline, the tap is silent.
nonisolated final class ProcessTapAudioSource: SystemAudioSource, @unchecked Sendable {
    private struct TapError: LocalizedError {
        let step: String
        let status: OSStatus
        var errorDescription: String? { "\(step) failed (Core Audio error \(status))." }
    }

    private let buffer = SystemAudioRingBuffer()
    // Creating a tap can wait for the permission prompt, so it stays off the main thread.
    private let control = DispatchQueue(label: "WallpaperSilicon.system-audio.control")
    private let delivery = DispatchQueue(label: "WallpaperSilicon.system-audio.io", qos: .userInteractive)

    // Only touched on `control`.
    private var isRunning = false
    private var observesOutputDevice = false
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var onFailure: (@Sendable (String) -> Void)?

    func start(onFailure: @escaping @Sendable (String) -> Void) {
        control.async { [self] in
            self.onFailure = onFailure
            guard !isRunning else { return }
            isRunning = true
            observeOutputDevice()
            open()
        }
    }

    func stop() {
        control.async { [self] in
            isRunning = false
            close()
        }
    }

    func latest(duration: Double) -> SystemAudioSamples? { buffer.latest(duration: duration) }

    private func open() {
        do {
            try openTap()
        } catch {
            close()
            isRunning = false
            onFailure?(error.localizedDescription)
        }
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw TapError(step: step, status: status) }
    }

    private func openTap() throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "Wallpaper Silicon audio visualizer"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tap), "Listening to system audio")

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "Reading the audio format")
        guard format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else {
            throw TapError(step: "Reading the audio format", status: kAudioDeviceUnsupportedFormatError)
        }
        buffer.reset(sampleRate: format.mSampleRate)

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Wallpaper Silicon audio visualizer",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device),
            "Preparing the audio tap")
        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, device, delivery) {
            [buffer] _, input, _, _, _ in
            Self.store(input, in: buffer)
        }, "Reading the audio tap")
        try check(AudioDeviceStart(device, ioProc), "Starting the audio tap")
    }

    private static func store(_ input: UnsafePointer<AudioBufferList>, in buffer: SystemAudioRingBuffer) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = list.first, let data = first.mData else { return }
        let channels = max(1, Int(first.mNumberChannels))
        let count = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
        guard count > 0 else { return }
        let left = UnsafePointer(data.assumingMemoryBound(to: Float.self))
        var right = channels > 1 ? left + 1 : left
        if channels == 1, list.count > 1, let second = list[1].mData,
            list[1].mDataByteSize >= first.mDataByteSize {
            right = UnsafePointer(second.assumingMemoryBound(to: Float.self))
        }
        buffer.write(left: left, right: right, stride: channels, count: count)
    }

    private func close() {
        if device != kAudioObjectUnknown {
            if let ioProc {
                AudioDeviceStop(device, ioProc)
                AudioDeviceDestroyIOProcID(device, ioProc)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        ioProc = nil
        device = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
        buffer.reset(sampleRate: 0)
    }

    /// A new output device can run at another sample rate, so the tap is rebuilt.
    private func observeOutputDevice() {
        guard !observesOutputDevice else { return }
        observesOutputDevice = true
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, control) {
            [weak self] _, _ in
            guard let self, isRunning else { return }
            close()
            open()
        }
    }
}
