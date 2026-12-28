import Foundation

public enum MCPClientError: LocalizedError {
    case executableNotFound(String)
    case processFailed(String)
    case timeout(String)
    case protocolError(String)
    case toolError(String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let cmd):
            return L10n.tr("MCP executable not found: \(cmd)", ru: "Не найден исполняемый файл MCP: \(cmd)")
        case .processFailed(let msg):
            return L10n.tr("MCP server error: \(msg)", ru: "Ошибка MCP-сервера: \(msg)")
        case .timeout(let op):
            return L10n.tr("MCP server timed out during \(op).", ru: "Таймаут MCP-сервера при \(op).")
        case .protocolError(let msg):
            return L10n.tr("Invalid MCP response: \(msg)", ru: "Некорректный ответ MCP: \(msg)")
        case .toolError(let msg):
            return msg
        }
    }
}

/// Lightweight, zero-dependency MCP (Model Context Protocol) JSON-RPC 2.0 stdio client.
/// Spawns the configured local MCP server cleanly per discovery or tool invocation, enforces timeouts,
/// and terminates the child process immediately afterwards so zero background processes linger.
public enum MCPClient {
    public static func discoverTools(
        server: MCPServerConfig,
        timeoutSeconds: TimeInterval = 12
    ) async throws -> [MCPToolDescriptor] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try runSession(server: server, timeoutSeconds: timeoutSeconds) { session in
                        let response = try session.request(id: 2, method: "tools/list", params: [:])
                        guard let resultObj = response["result"] as? [String: Any],
                              let rawTools = resultObj["tools"] as? [[String: Any]] else {
                            throw MCPClientError.protocolError("Missing tools list")
                        }
                        return rawTools.compactMap { tool -> MCPToolDescriptor? in
                            guard let name = tool["name"] as? String, !name.isEmpty else { return nil }
                            let desc = (tool["description"] as? String) ?? ""
                            let schemaSummary = summarizeInputSchema(tool["inputSchema"] as? [String: Any])
                            return MCPToolDescriptor(
                                serverId: server.id,
                                serverName: server.name,
                                toolName: name,
                                description: String(desc.prefix(160)),
                                inputSchemaSummary: schemaSummary
                            )
                        }
                    }
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public static func callTool(
        server: MCPServerConfig,
        toolName: String,
        argumentsData: Data,
        timeoutSeconds: TimeInterval = 20
    ) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let argsObj = (try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any]) ?? [:]
                    let output = try runSession(server: server, timeoutSeconds: timeoutSeconds) { session in
                        let response = try session.request(
                            id: 2,
                            method: "tools/call",
                            params: [
                                "name": toolName,
                                "arguments": argsObj
                            ]
                        )
                        if let errObj = response["error"] as? [String: Any] {
                            let msg = (errObj["message"] as? String) ?? "MCP tool error"
                            throw MCPClientError.toolError(msg)
                        }
                        guard let resultObj = response["result"] as? [String: Any] else {
                            throw MCPClientError.protocolError("Missing tools/call result")
                        }
                        let isError = (resultObj["isError"] as? Bool) ?? false
                        var textParts: [String] = []
                        if let content = resultObj["content"] as? [[String: Any]] {
                            for block in content {
                                if let text = block["text"] as? String, !text.isEmpty {
                                    textParts.append(text)
                                }
                            }
                        }
                        let joined = textParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                        if isError {
                            throw MCPClientError.toolError(joined.isEmpty ? "MCP tool returned an error" : joined)
                        }
                        return joined
                    }
                    continuation.resume(returning: output)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Stdio Session

    private final class StdioSession {
        private let process: Process
        private let stdinHandle: FileHandle
        private let stdoutFD: Int32
        private let stderrPipe: Pipe
        private var buffer = Data()
        private let deadline: Date

        init(server: MCPServerConfig, timeoutSeconds: TimeInterval) throws {
            let resolvedURL = try Self.resolveExecutable(server.command)
            let proc = Process()
            proc.executableURL = resolvedURL
            proc.arguments = server.arguments

            var env = ProcessInfo.processInfo.environment
            let extraPaths = [
                "/opt/homebrew/bin",
                "/opt/homebrew/sbin",
                "/usr/local/bin",
                "/usr/bin",
                "/bin",
                "\(NSHomeDirectory())/.local/bin",
                "\(NSHomeDirectory())/.cargo/bin"
            ]
            let existingPath = env["PATH"] ?? ""
            let mergedPath = (extraPaths + [existingPath]).filter { !$0.isEmpty }.joined(separator: ":")
            env["PATH"] = mergedPath
            for (k, v) in server.environment {
                env[k] = v
            }
            proc.environment = env

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            proc.standardInput = stdinPipe
            proc.standardOutput = stdoutPipe
            proc.standardError = stderrPipe

            do {
                try proc.run()
            } catch {
                throw MCPClientError.processFailed(error.localizedDescription)
            }

            self.process = proc
            self.stdinHandle = stdinPipe.fileHandleForWriting
            self.stdoutFD = stdoutPipe.fileHandleForReading.fileDescriptor
            self.stderrPipe = stderrPipe
            self.deadline = Date().addingTimeInterval(timeoutSeconds)
        }

        func close() {
            try? stdinHandle.close()
            if process.isRunning {
                process.terminate()
                let waitDeadline = Date().addingTimeInterval(0.35)
                while process.isRunning && Date() < waitDeadline {
                    usleep(10_000)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }

        func initialize() throws {
            _ = try request(
                id: 1,
                method: "initialize",
                params: [
                    "protocolVersion": "2024-11-05",
                    "capabilities": [:],
                    "clientInfo": ["name": "MeMeet", "version": "0.1.0"]
                ]
            )
            try sendNotification(method: "notifications/initialized", params: nil)
        }

        func sendNotification(method: String, params: [String: Any]?) throws {
            var payload: [String: Any] = [
                "jsonrpc": "2.0",
                "method": method
            ]
            if let params {
                payload["params"] = params
            }
            try writeMessage(payload)
        }

        func request(id: Int, method: String, params: [String: Any]) throws -> [String: Any] {
            let payload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": id,
                "method": method,
                "params": params
            ]
            try writeMessage(payload)

            while true {
                let msg = try readNextJSONMessage(operation: method)
                if let respId = msg["id"] as? Int, respId == id {
                    return msg
                }
                if let respIdStr = msg["id"] as? String, respIdStr == "\(id)" {
                    return msg
                }
                // Skip server notifications / logs while waiting for our matching response id
            }
        }

        private func writeMessage(_ obj: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: obj)
            data.append(0x0A) // newline-delimited JSON-RPC (MCP stdio standard)
            try stdinHandle.write(contentsOf: data)
        }

        private func readNextJSONMessage(operation: String) throws -> [String: Any] {
            while true {
                if let parsed = extractBufferedMessage() {
                    return parsed
                }

                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    throw MCPClientError.timeout(operation)
                }

                var pfd = pollfd(fd: stdoutFD, events: Int16(POLLIN), revents: 0)
                let timeoutMs = Int32(min(remaining, 0.25) * 1000.0)
                let ready = poll(&pfd, 1, max(10, timeoutMs))
                if ready > 0 {
                    var chunk = [UInt8](repeating: 0, count: 4096)
                    let n = Darwin.read(stdoutFD, &chunk, chunk.count)
                    if n > 0 {
                        buffer.append(contentsOf: chunk[0..<n])
                    } else if n == 0 {
                        let stderrText = readStderrSnippet()
                        throw MCPClientError.processFailed(stderrText.isEmpty ? "Server closed stdout unexpectedly" : stderrText)
                    }
                } else if !process.isRunning {
                    if let parsed = extractBufferedMessage() {
                        return parsed
                    }
                    let stderrText = readStderrSnippet()
                    throw MCPClientError.processFailed(stderrText.isEmpty ? "Server exited (\(process.terminationStatus))" : stderrText)
                }
            }
        }

        private func extractBufferedMessage() -> [String: Any]? {
            // Support both newline-delimited JSON and optional LSP-style Content-Length headers
            while let nlIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<nlIndex]
                buffer.removeSubrange(buffer.startIndex...nlIndex)
                let lineStr = String(data: lineData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if lineStr.isEmpty { continue }

                if lineStr.lowercased().hasPrefix("content-length:") {
                    let lenPart = lineStr.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                    if let contentLen = Int(lenPart), contentLen > 0 {
                        // Consume blank header separator line if present, then wait for contentLen bytes
                        if let sepRange = buffer.range(of: Data([0x0D, 0x0A])) {
                            if sepRange.lowerBound == buffer.startIndex {
                                buffer.removeSubrange(sepRange)
                            }
                        } else if buffer.first == 0x0A {
                            buffer.removeFirst()
                        }
                        if buffer.count >= contentLen {
                            let body = buffer.prefix(contentLen)
                            buffer.removeFirst(contentLen)
                            if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                                return json
                            }
                        }
                    }
                    continue
                }

                if lineStr.hasPrefix("{"),
                   let data = lineStr.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    return json
                }
            }
            return nil
        }

        private func readStderrSnippet() -> String {
            let data = stderrPipe.fileHandleForReading.availableData
            return String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(220)
                .description ?? ""
        }

        private static func resolveExecutable(_ command: String) throws -> URL {
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw MCPClientError.executableNotFound(command) }

            let fm = FileManager.default
            if trimmed.contains("/") {
                let expanded = (trimmed as NSString).expandingTildeInPath
                if fm.isExecutableFile(atPath: expanded) {
                    return URL(fileURLWithPath: expanded)
                }
                throw MCPClientError.executableNotFound(trimmed)
            }

            let searchDirs = [
                "/opt/homebrew/bin",
                "/usr/local/bin",
                "/usr/bin",
                "/bin",
                "\(NSHomeDirectory())/.local/bin",
                "\(NSHomeDirectory())/.cargo/bin"
            ] + (ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? [])

            for dir in searchDirs where !dir.isEmpty {
                let candidate = (dir as NSString).appendingPathComponent(trimmed)
                if fm.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
            throw MCPClientError.executableNotFound(trimmed)
        }
    }

    private static func runSession<T>(
        server: MCPServerConfig,
        timeoutSeconds: TimeInterval,
        body: (StdioSession) throws -> T
    ) throws -> T {
        let session = try StdioSession(server: server, timeoutSeconds: timeoutSeconds)
        defer { session.close() }
        try session.initialize()
        return try body(session)
    }

    private static func summarizeInputSchema(_ schema: [String: Any]?) -> String {
        guard let schema, let props = schema["properties"] as? [String: [String: Any]] else {
            return ""
        }
        let required = Set((schema["required"] as? [String]) ?? [])
        let parts = props.keys.sorted().prefix(8).map { key -> String in
            let propType = (props[key]?["type"] as? String) ?? "any"
            let reqMark = required.contains(key) ? "*" : ""
            return "\(key)\(reqMark):\(propType)"
        }
        return parts.joined(separator: ", ")
    }
}
