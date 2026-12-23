import Darwin
import Foundation

nonisolated struct SteamProcessResult: Sendable {
    let terminationStatus: Int32
    let output: String
}

nonisolated enum SteamProcessRunnerError: LocalizedError {
    case launch(String)
    case failed(status: Int32, output: String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .launch(let message): return "SteamCMD could not start: \(message)"
        // Raw command output stays out of the interface; it can name accounts and local paths.
        case .failed(let status, _): return "SteamCMD stopped unexpectedly (code \(status))."
        case .cancelled: return "Cancelled."
        }
    }
}

/// One child process and its output. Everything mutable is confined to `queue`.
private nonisolated final class SteamProcessSession: @unchecked Sendable {
    private let queue = DispatchQueue(label: "WallpaperSilicon.SteamProcess")
    private let process = Process()
    private let secrets: [String]
    private let onOutput: @Sendable (String) -> Void
    private let stopWhen: @Sendable (String) -> Bool
    private var data = Data()
    private var descriptor: Int32 = -1
    private var source: DispatchSourceRead?
    private var continuation: CheckedContinuation<SteamProcessResult, Error>?
    private var wasCancelled = false
    private var wasStopped = false

    init(
        secrets: [String],
        onOutput: @escaping @Sendable (String) -> Void,
        stopWhen: @escaping @Sendable (String) -> Bool
    ) {
        self.secrets = secrets.filter { !$0.isEmpty }
        self.onOutput = onOutput
        self.stopWhen = stopWhen
    }

    func run(
        executable: URL, currentDirectory: URL?, arguments: [String], usesTerminal: Bool
    ) async throws -> SteamProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.continuation = continuation
                self.start(
                    executable: executable, currentDirectory: currentDirectory,
                    arguments: arguments, usesTerminal: usesTerminal)
            }
        }
    }

    func cancel() {
        queue.async {
            self.wasCancelled = true
            self.terminate()
        }
    }

    private func start(
        executable: URL, currentDirectory: URL?, arguments: [String], usesTerminal: Bool
    ) {
        guard !wasCancelled else { return finish(.failure(SteamProcessRunnerError.cancelled)) }

        var readEnd: Int32 = -1
        var writeEnd: Int32 = -1
        if usesTerminal {
            // SteamCMD holds its output back until exit unless it is talking to a terminal, which
            // would hide the phone-approval prompt and all download progress.
            guard openpty(&readEnd, &writeEnd, nil, nil, nil) == 0 else {
                return finish(.failure(SteamProcessRunnerError.launch(String(cString: strerror(errno)))))
            }
            var settings = termios()
            tcgetattr(writeEnd, &settings)
            cfmakeraw(&settings)
            tcsetattr(writeEnd, TCSANOW, &settings)
        } else {
            var ends: [Int32] = [-1, -1]
            guard pipe(&ends) == 0 else {
                return finish(.failure(SteamProcessRunnerError.launch(String(cString: strerror(errno)))))
            }
            readEnd = ends[0]
            writeEnd = ends[1]
        }
        _ = fcntl(readEnd, F_SETFL, O_NONBLOCK)
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        descriptor = readEnd

        let output = FileHandle(fileDescriptor: writeEnd, closeOnDealloc: false)
        process.executableURL = executable
        process.currentDirectoryURL = currentDirectory
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        process.terminationHandler = { [self] finished in
            let status = finished.terminationStatus
            queue.async { self.complete(status: status) }
        }

        do {
            try process.run()
        } catch {
            close(writeEnd)
            close(readEnd)
            return finish(.failure(SteamProcessRunnerError.launch(error.localizedDescription)))
        }
        close(writeEnd)

        let source = DispatchSource.makeReadSource(fileDescriptor: readEnd, queue: queue)
        source.setEventHandler { [self] in
            if !drain() { source.cancel() }
        }
        source.setCancelHandler { close(readEnd) }
        self.source = source
        source.resume()
    }

    /// Reads whatever is waiting. Returns false at end of file.
    private func drain() -> Bool {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var received = false
        var isOpen = true
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
                received = true
                continue
            }
            if count == 0 || (errno != EAGAIN && errno != EINTR) { isOpen = false }
            break
        }
        if received {
            let text = redactedOutput
            onOutput(text)
            if !wasStopped, stopWhen(text) {
                wasStopped = true
                terminate()
            }
        }
        return isOpen
    }

    /// Redacts the whole transcript so a secret split across two reads cannot slip through.
    private var redactedOutput: String {
        secrets.reduce(String(decoding: data, as: UTF8.self)) { text, secret in
            text.replacingOccurrences(of: secret, with: "<redacted>")
        }
    }

    private func terminate() {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        // steamcmd.sh runs the real tool as a child, so signal its group when it leads one.
        if getpgid(pid) == pid { kill(-pid, SIGTERM) }
        process.terminate()
        queue.asyncAfter(deadline: .now() + 3) { [self] in
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    private func complete(status: Int32) {
        if let source, !source.isCancelled {
            _ = drain()
            source.cancel()
        }
        let result = SteamProcessResult(terminationStatus: status, output: redactedOutput)
        if wasCancelled {
            finish(.failure(SteamProcessRunnerError.cancelled))
        } else if wasStopped || status == 0 {
            finish(.success(result))
        } else {
            finish(.failure(SteamProcessRunnerError.failed(status: status, output: result.output)))
        }
    }

    private func finish(_ result: Result<SteamProcessResult, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}

/// Runs one Steam-related process at a time; later calls wait their turn.
actor SteamSubprocessRunner {
    static let shared = SteamSubprocessRunner()

    private var activeSession: SteamProcessSession?
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// - Parameters:
    ///   - onOutput: Receives the full redacted transcript so far each time it grows.
    ///   - stopWhen: Ends the process early, still returning its output, once this returns true.
    func run(
        executable: URL,
        currentDirectory: URL?,
        arguments: [String],
        redacting secrets: [String] = [],
        usesTerminal: Bool = false,
        onOutput: @escaping @Sendable (String) -> Void = { _ in },
        stopWhen: @escaping @Sendable (String) -> Bool = { _ in false }
    ) async throws -> SteamProcessResult {
        if isBusy {
            await withCheckedContinuation { waiting.append($0) }
        }
        isBusy = true
        defer {
            activeSession = nil
            if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
        }
        if Task.isCancelled { throw SteamProcessRunnerError.cancelled }

        let session = SteamProcessSession(secrets: secrets, onOutput: onOutput, stopWhen: stopWhen)
        activeSession = session
        return try await withTaskCancellationHandler {
            try await session.run(
                executable: executable, currentDirectory: currentDirectory,
                arguments: arguments, usesTerminal: usesTerminal)
        } onCancel: {
            session.cancel()
        }
    }

    func cancel() {
        activeSession?.cancel()
    }
}
