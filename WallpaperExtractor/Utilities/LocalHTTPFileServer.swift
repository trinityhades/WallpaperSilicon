import Foundation
import Network

final class LocalHTTPFileServer {
    enum ServerError: LocalizedError {
        case failedToStart
        case invalidRequest
        case unsupportedPath

        var errorDescription: String? {
            switch self {
            case .failedToStart:
                return "Unable to start the local file server."
            case .invalidRequest:
                return "The local file server received an invalid request."
            case .unsupportedPath:
                return "The local file server received an unsupported path."
            }
        }
    }

    private struct Request {
        let method: String
        let path: String
        let headers: [String: String]
    }

    private let rootURL: URL
    private let queue = DispatchQueue(label: "WallpaperExtractor.LocalHTTPFileServer")
    private var listener: NWListener?
    private var baseURL: URL?

    init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    deinit {
        stop()
    }

    func start() throws -> URL {
        if let baseURL {
            return baseURL
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        let listener = try NWListener(using: parameters, on: .any)
        var startError: Error?
        let readySemaphore = DispatchSemaphore(value: 0)

        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard let self else { return }
                if let port = listener.port {
                    self.baseURL = URL(string: "http://127.0.0.1:\(port.rawValue)/")
                }
                readySemaphore.signal()
            case .failed(let error):
                startError = error
                readySemaphore.signal()
            case .cancelled:
                readySemaphore.signal()
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection: connection)
        }

        self.listener = listener
        listener.start(queue: queue)

        readySemaphore.wait()

        if let startError {
            self.listener?.cancel()
            self.listener = nil
            throw startError
        }

        guard let baseURL else {
            self.listener?.cancel()
            self.listener = nil
            throw ServerError.failedToStart
        }

        return baseURL
    }

    func stop() {
        listener?.cancel()
        listener = nil
        baseURL = nil
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: queue)
        receive(from: connection, buffer: Data())
    }

    private func receive(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            if error != nil {
                connection.cancel()
                return
            }

            var nextBuffer = buffer
            if let data {
                nextBuffer.append(data)
            }

            if let requestEnd = nextBuffer.range(of: Data([13, 10, 13, 10])) {
                let headerData = nextBuffer.subdata(in: nextBuffer.startIndex..<requestEnd.lowerBound)
                guard let request = self.parseRequest(headerData: headerData) else {
                    self.respond(
                        connection: connection,
                        statusCode: 400,
                        statusText: "Bad Request",
                        headers: ["Content-Type": "text/plain; charset=utf-8"],
                        body: Data("Bad Request".utf8),
                        includeBody: true)
                    return
                }
                self.respond(to: request, connection: connection)
                return
            }

            if isComplete {
                connection.cancel()
                return
            }

            self.receive(from: connection, buffer: nextBuffer)
        }
    }

    private func parseRequest(headerData: Data) -> Request? {
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }

        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard requestParts.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        if lines.count > 1 {
            for line in lines.dropFirst() {
                guard let separatorIndex = line.firstIndex(of: ":") else { continue }
                let key = line[..<separatorIndex].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = line[line.index(after: separatorIndex)...]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                headers[key] = value
            }
        }

        return Request(
            method: String(requestParts[0]),
            path: String(requestParts[1]),
            headers: headers)
    }

    private func respond(to request: Request, connection: NWConnection) {
        let method = request.method.uppercased()
        guard method == "GET" || method == "HEAD" else {
            respond(
                connection: connection,
                statusCode: 405,
                statusText: "Method Not Allowed",
                headers: [
                    "Allow": "GET, HEAD",
                    "Content-Type": "text/plain; charset=utf-8",
                ],
                body: Data("Method Not Allowed".utf8),
                includeBody: true)
            return
        }

        guard let resolvedURL = resolveRequestPath(request.path) else {
            respond(
                connection: connection,
                statusCode: 404,
                statusText: "Not Found",
                headers: ["Content-Type": "text/plain; charset=utf-8"],
                body: Data("Not Found".utf8),
                includeBody: true)
            return
        }

        guard let fileData = try? Data(contentsOf: resolvedURL) else {
            respond(
                connection: connection,
                statusCode: 404,
                statusText: "Not Found",
                headers: ["Content-Type": "text/plain; charset=utf-8"],
                body: Data("Not Found".utf8),
                includeBody: true)
            return
        }

        let fileExtension = resolvedURL.pathExtension.lowercased()
        let contentType = mimeType(for: fileExtension)
        let acceptsRange = request.headers["range"]?.lowercased().hasPrefix("bytes=") == true

        if acceptsRange, let range = parseByteRange(request.headers["range"], fileSize: fileData.count) {
            let body = fileData.subdata(in: range.start..<range.end)
            respond(
                connection: connection,
                statusCode: 206,
                statusText: "Partial Content",
                headers: [
                    "Content-Type": contentType,
                    "Content-Length": "\(body.count)",
                    "Content-Range": "bytes \(range.start)-\(range.end - 1)/\(fileData.count)",
                    "Accept-Ranges": "bytes",
                ],
                body: body,
                includeBody: method != "HEAD")
            return
        }

        respond(
            connection: connection,
            statusCode: 200,
            statusText: "OK",
            headers: [
                "Content-Type": contentType,
                "Content-Length": "\(fileData.count)",
                "Accept-Ranges": "bytes",
            ],
            body: fileData,
            includeBody: method != "HEAD")
    }

    private func respond(
        connection: NWConnection,
        statusCode: Int,
        statusText: String,
        headers: [String: String],
        body: Data,
        includeBody: Bool
    ) {
        var responseHeaders = headers
        responseHeaders["Connection"] = "close"
        responseHeaders["Access-Control-Allow-Origin"] = "*"
        responseHeaders["Cache-Control"] = "no-cache"

        var responseText = "HTTP/1.1 \(statusCode) \(statusText)\r\n"
        for (key, value) in responseHeaders.sorted(by: { $0.key < $1.key }) {
            responseText += "\(key): \(value)\r\n"
        }
        responseText += "\r\n"

        var responseData = Data(responseText.utf8)
        if includeBody {
            responseData.append(body)
        }

        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func resolveRequestPath(_ requestPath: String) -> URL? {
        let components = URLComponents(string: "http://localhost\(requestPath)") ?? URLComponents()
        var path = components.percentEncodedPath
        if path.isEmpty {
            path = "/"
        }

        if path == "/" {
            path = "/index.html"
        }

        let segments = path.split(separator: "/")
        var resolved = rootURL
        for segment in segments {
            let decoded = String(segment).removingPercentEncoding ?? String(segment)
            guard !decoded.isEmpty, decoded != ".", decoded != ".." else {
                return nil
            }
            resolved.appendPathComponent(decoded, isDirectory: false)
        }

        let standardized = resolved.standardizedFileURL
        guard standardized.path == rootURL.path
            || standardized.path.hasPrefix(rootURL.path + "/")
        else {
            return nil
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory) else {
            return nil
        }

        if isDirectory.boolValue {
            let indexURL = standardized.appendingPathComponent("index.html")
            guard FileManager.default.fileExists(atPath: indexURL.path) else {
                return nil
            }
            return indexURL
        }

        return standardized
    }

    private func parseByteRange(_ headerValue: String?, fileSize: Int) -> (start: Int, end: Int)? {
        guard
            let headerValue,
            let rangeText = headerValue.lowercased().split(separator: "=").last
        else {
            return nil
        }

        let parts = rangeText.split(separator: "-", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }

        let start = Int(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let endValue: Int
        if parts.count > 1, !parts[1].isEmpty {
            endValue = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) ?? (fileSize - 1)
        } else {
            endValue = fileSize - 1
        }

        let clampedStart = max(0, min(start, fileSize - 1))
        let clampedEnd = max(clampedStart, min(endValue, fileSize - 1))
        guard clampedStart <= clampedEnd else { return nil }
        return (clampedStart, clampedEnd + 1)
    }

    private func mimeType(for fileExtension: String) -> String {
        switch fileExtension {
        case "html", "htm":
            return "text/html; charset=utf-8"
        case "js", "mjs":
            return "application/javascript; charset=utf-8"
        case "css":
            return "text/css; charset=utf-8"
        case "json":
            return "application/json; charset=utf-8"
        case "svg":
            return "image/svg+xml"
        case "png":
            return "image/png"
        case "jpg", "jpeg":
            return "image/jpeg"
        case "gif":
            return "image/gif"
        case "webp":
            return "image/webp"
        case "bmp":
            return "image/bmp"
        case "mp3":
            return "audio/mpeg"
        case "ogg":
            return "audio/ogg"
        case "wav":
            return "audio/wav"
        case "mp4":
            return "video/mp4"
        case "mov":
            return "video/quicktime"
        case "m4v":
            return "video/x-m4v"
        case "webm":
            return "video/webm"
        case "wasm":
            return "application/wasm"
        case "map":
            return "application/json; charset=utf-8"
        default:
            return "application/octet-stream"
        }
    }
}
