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
        case .failed(_, let output): return output.isEmpty ? "SteamCMD failed." : output
        case .cancelled: return "Steam operation cancelled."
        }
    }
}

private nonisolated final class SteamOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""
    private let secrets: [String]

    init(secrets: [String]) {
        self.secrets = secrets.filter { !$0.isEmpty }
    }

    func append(_ value: String) -> String {
        let redacted = secrets.reduce(value) { partial, secret in
            partial.replacingOccurrences(of: secret, with: "<redacted>")
        }
        lock.lock()
        storage += redacted
        lock.unlock()
        return redacted
    }

    var value: String {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

actor SteamSubprocessRunner {
    static let shared = SteamSubprocessRunner()

    private var activeProcess: Process?

    func run(
        executable: URL,
        currentDirectory: URL?,
        arguments: [String],
        redacting secrets: [String] = [],
        onOutput: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> SteamProcessResult {
        if Task.isCancelled { throw SteamProcessRunnerError.cancelled }

        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = currentDirectory
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let output = SteamOutputBuffer(secrets: secrets)
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { fileHandle in
            let data = fileHandle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            onOutput(output.append(chunk))
        }

        do {
            try process.run()
        } catch {
            handle.readabilityHandler = nil
            throw SteamProcessRunnerError.launch(error.localizedDescription)
        }
        activeProcess = process

        return try await withTaskCancellationHandler {
            process.waitUntilExit()
            handle.readabilityHandler = nil
            let remainder = handle.readDataToEndOfFile()
            if let chunk = String(data: remainder, encoding: .utf8), !chunk.isEmpty {
                onOutput(output.append(chunk))
            }
            activeProcess = nil

            if Task.isCancelled { throw SteamProcessRunnerError.cancelled }
            let result = SteamProcessResult(
                terminationStatus: process.terminationStatus,
                output: output.value)
            guard result.terminationStatus == 0 else {
                throw SteamProcessRunnerError.failed(
                    status: result.terminationStatus,
                    output: result.output)
            }
            return result
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func cancel() {
        guard let process = activeProcess, process.isRunning else { return }
        process.interrupt()
        if process.isRunning { process.terminate() }
        activeProcess = nil
    }
}
