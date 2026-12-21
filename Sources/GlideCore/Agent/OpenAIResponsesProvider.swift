import Foundation
import os

/// Native OpenAI Responses API (`/v1/responses`) provider with:
/// - Stateless `store: false` requests and deterministic `prompt_cache_key`
/// - `detail: "original"` screenshots with automatic fallback to `"high"` on HTTP 400
/// - Optional Fast Mode (`service_tier: "fast"`)
/// - Optional persistent WebSocket mode (`wss://api.openai.com/v1/responses`) with `previous_response_id`
///   chaining, `generate: false` pre-warming, and transparent fallback to REST SSE.
/// Adapted from Benson's `OpenAIClient` (MIT) to Glide's `ModelProvider` streaming DSL protocol.
public final class OpenAIResponsesProvider: ModelProvider, @unchecked Sendable {
    public let model: String
    public let apiKey: String
    public let fastMode: Bool
    public let webSocketMode: Bool
    public let isCloud = true
    public var identifier: String { "openai:\(model)" }

    private static let endpointURL = URL(string: "https://api.openai.com/v1/responses")!
    private static let webSocketURL = URL(string: "wss://api.openai.com/v1/responses")!
    private static let defaultImageDetail = "original"
    private static let promptCacheKey = "glide-desktop-v1"

    private let wsSession = OpenAIResponsesWebSocketSession()

    public init(
        model: String,
        apiKey: String,
        fastMode: Bool = false,
        webSocketMode: Bool = false
    ) {
        self.model = model
        self.apiKey = apiKey
        self.fastMode = fastMode
        self.webSocketMode = webSocketMode
    }

    public func resetWebSocketSession() {
        Task { await wsSession.reset() }
    }

    /// Builds a JSON payload for `/v1/responses` (pure helper exposed for unit testing).
    public func buildRequestBody(
        _ request: ModelRequest,
        imageDetail: String = "original",
        stream: Bool = false
    ) -> [String: Any] {
        var userContent: [[String: Any]] = [
            ["type": "input_text", "text": request.userPrompt],
        ]
        if let jpeg = request.jpegImage {
            userContent.append([
                "type": "input_image",
                "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())",
                "detail": imageDetail,
            ])
        }

        var body: [String: Any] = [
            "model": model,
            "instructions": request.systemPrompt,
            "input": [
                [
                    "type": "message",
                    "role": "user",
                    "content": userContent,
                ],
            ],
            "max_output_tokens": request.maxTokens,
            "store": false,
            "prompt_cache_key": Self.promptCacheKey,
        ]
        if request.temperature > 0 || !model.lowercased().hasPrefix("o") {
            body["temperature"] = request.temperature
        }
        if fastMode {
            body["service_tier"] = "fast"
        }
        if stream {
            body["stream"] = true
        }
        return body
    }

    /// Builds a `generate: false` `response.create` WebSocket pre-warm frame.
    public func buildWebSocketPrewarmEvent(systemPrompt: String) -> [String: Any] {
        var event: [String: Any] = [
            "type": "response.create",
            "generate": false,
            "model": model,
            "instructions": systemPrompt,
            "store": false,
            "prompt_cache_key": Self.promptCacheKey,
        ]
        if fastMode {
            event["service_tier"] = "fast"
        }
        return event
    }

    /// Builds a `response.create` WebSocket turn event, optionally chaining `previous_response_id`.
    public func buildWebSocketCreateEvent(
        _ request: ModelRequest,
        previousResponseID: String? = nil,
        imageDetail: String = "original"
    ) -> [String: Any] {
        var event = buildRequestBody(request, imageDetail: imageDetail, stream: false)
        event["type"] = "response.create"
        if let prev = previousResponseID, !prev.isEmpty {
            event["previous_response_id"] = prev
        }
        return event
    }

    public func prewarmWebSocket(systemPrompt: String) async {
        guard webSocketMode, !apiKey.isEmpty else { return }
        let event = buildWebSocketPrewarmEvent(systemPrompt: systemPrompt)
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes, .sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        await wsSession.prewarm(url: Self.webSocketURL, apiKey: apiKey, eventJSON: json)
    }

    public func complete(_ request: ModelRequest) async throws -> ModelResponse {
        let start = CFAbsoluteTimeGetCurrent()
        // For logprobs single-pass decisions, Chat Completions supports `top_logprobs` natively.
        if request.requestLogprobs {
            let fallback = OpenAICompatibleProvider(
                vendor: "openai",
                model: model,
                baseURL: "https://api.openai.com/v1",
                apiKey: apiKey,
                isCloud: true
            )
            return try await fallback.complete(request)
        }

        var detail = Self.defaultImageDetail
        var retriedDetail = false

        while true {
            var req = URLRequest(url: Self.endpointURL, timeoutInterval: 45)
            req.httpMethod = "POST"
            req.assumesHTTP3Capable = true
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            let body = buildRequestBody(request, imageDetail: detail, stream: false)
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys])

            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw ProviderError.invalidResponse("Non-HTTP response")
            }
            if !(200..<300).contains(http.statusCode) {
                let errText = String(data: data, encoding: .utf8) ?? ""
                if http.statusCode == 400 && !retriedDetail && request.jpegImage != nil && detail == Self.defaultImageDetail
                    && Self.isImageDetailError(errText) {
                    retriedDetail = true
                    detail = "high"
                    continue
                }
                throw ProviderError.httpError(http.statusCode, errText)
            }

            let parsed = try Self.parseCompleteResponse(data)
            return ModelResponse(
                text: parsed.text,
                inputTokens: parsed.inputTokens,
                outputTokens: parsed.outputTokens,
                inferMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            )
        }
    }

    public func streamLines(_ request: ModelRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task {
                if self.webSocketMode {
                    let emittedAny = OSAllocatedUnfairLock(initialState: false)
                    do {
                        try await self.wsSession.streamTurn(
                            url: Self.webSocketURL,
                            apiKey: self.apiKey,
                            makeEventJSON: { prevID in
                                let ev = self.buildWebSocketCreateEvent(request, previousResponseID: prevID, imageDetail: Self.defaultImageDetail)
                                let data = try JSONSerialization.data(withJSONObject: ev, options: [.withoutEscapingSlashes, .sortedKeys])
                                return String(decoding: data, as: UTF8.self)
                            },
                            onLine: { line in
                                emittedAny.withLock { $0 = true }
                                continuation.yield(line)
                            }
                        )
                        continuation.finish()
                        return
                    } catch {
                        if emittedAny.withLock({ $0 }) {
                            continuation.finish(throwing: error)
                            return
                        }
                        // Transparent fallback to REST SSE when WS fails before emitting output.
                    }
                }

                do {
                    try await self.streamViaRESTSSE(request) { line in
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    private func streamViaRESTSSE(
        _ request: ModelRequest,
        onLine: @Sendable (String) -> Void
    ) async throws {
        var detail = Self.defaultImageDetail
        var retriedDetail = false

        while true {
            var req = URLRequest(url: Self.endpointURL, timeoutInterval: 60)
            req.httpMethod = "POST"
            req.assumesHTTP3Capable = true
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            let body = buildRequestBody(request, imageDetail: detail, stream: true)
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys])

            let (bytes, resp) = try await URLSession.shared.bytes(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw ProviderError.invalidResponse("Non-HTTP stream response")
            }
            if !(200..<300).contains(http.statusCode) {
                var errLines: [String] = []
                for try await l in bytes.lines {
                    errLines.append(l)
                    if errLines.count >= 20 { break }
                }
                let errText = errLines.joined(separator: "\n")
                if http.statusCode == 400 && !retriedDetail && request.jpegImage != nil && detail == Self.defaultImageDetail
                    && Self.isImageDetailError(errText) {
                    retriedDetail = true
                    detail = "high"
                    continue
                }
                throw ProviderError.httpError(http.statusCode, errText)
            }

            var buffer = ""
            for try await line in bytes.lines {
                guard line.hasPrefix("data: ") else { continue }
                let payload = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let d = payload.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let eventType = obj["type"] as? String else { continue }

                if eventType == "response.output_text.delta", let delta = obj["delta"] as? String {
                    buffer += delta
                    while let nl = buffer.firstIndex(of: "\n") {
                        let completed = String(buffer[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                        buffer = String(buffer[buffer.index(after: nl)...])
                        if !completed.isEmpty { onLine(completed) }
                    }
                } else if eventType == "response.failed" || eventType == "error" {
                    let msg = (obj["error"] as? [String: Any])?["message"] as? String ?? "Responses stream error"
                    throw ProviderError.invalidResponse(msg)
                }
            }
            let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { onLine(tail) }
            return
        }
    }

    public static func parseCompleteResponse(_ data: Data) throws -> (text: String, inputTokens: Int, outputTokens: Int, responseID: String?) {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.invalidResponse("Malformed JSON from Responses API")
        }
        let responseID = json["id"] as? String
        var textParts: [String] = []
        if let direct = json["output_text"] as? String, !direct.isEmpty {
            textParts.append(direct)
        } else if let output = json["output"] as? [[String: Any]] {
            for item in output {
                guard (item["type"] as? String) == "message",
                      let content = item["content"] as? [[String: Any]] else { continue }
                for part in content {
                    if let t = part["text"] as? String, !t.isEmpty {
                        textParts.append(t)
                    }
                }
            }
        }
        let usage = json["usage"] as? [String: Any]
        let inTok = (usage?["input_tokens"] as? Int) ?? 0
        let outTok = (usage?["output_tokens"] as? Int) ?? 0
        let joined = textParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else {
            throw ProviderError.invalidResponse("Empty output_text from Responses API")
        }
        return (joined, inTok, outTok, responseID)
    }

    public static func isImageDetailError(_ body: String) -> Bool {
        let low = body.lowercased()
        return low.contains("detail") && (low.contains("original") || low.contains("invalid") || low.contains("unsupported"))
    }
}

/// Manages a persistent `wss://api.openai.com/v1/responses` connection with `previous_response_id` chaining.
private actor OpenAIResponsesWebSocketSession {
    private var task: URLSessionWebSocketTask?
    private var previousResponseID: String?

    func reset() {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        previousResponseID = nil
    }

    private func ensureConnected(url: URL, apiKey: String) -> URLSessionWebSocketTask {
        if let existing = task, existing.state == .running {
            return existing
        }
        task?.cancel(with: .goingAway, reason: nil)
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("responses=v1", forHTTPHeaderField: "OpenAI-Beta")
        let ws = URLSession.shared.webSocketTask(with: req)
        ws.resume()
        task = ws
        return ws
    }

    func prewarm(url: URL, apiKey: String, eventJSON: String) async {
        let ws = ensureConnected(url: url, apiKey: apiKey)
        do {
            try await ws.send(.string(eventJSON))
            while true {
                let msg = try await ws.receive()
                guard let obj = Self.decodeJSON(msg), let type = obj["type"] as? String else { continue }
                if type == "response.completed" || type == "response.done" {
                    if let resp = obj["response"] as? [String: Any], let id = resp["id"] as? String {
                        previousResponseID = id
                    }
                    return
                }
                if type == "error" || type == "response.failed" {
                    reset()
                    return
                }
            }
        } catch {
            reset()
        }
    }

    func streamTurn(
        url: URL,
        apiKey: String,
        makeEventJSON: (String?) throws -> String,
        onLine: @Sendable (String) -> Void
    ) async throws {
        let ws = ensureConnected(url: url, apiKey: apiKey)
        let frame = try makeEventJSON(previousResponseID)
        do {
            try await ws.send(.string(frame))
            var buffer = ""
            while true {
                let msg = try await ws.receive()
                guard let obj = Self.decodeJSON(msg), let type = obj["type"] as? String else { continue }
                if type == "response.output_text.delta", let delta = obj["delta"] as? String {
                    buffer += delta
                    while let nl = buffer.firstIndex(of: "\n") {
                        let completed = String(buffer[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                        buffer = String(buffer[buffer.index(after: nl)...])
                        if !completed.isEmpty { onLine(completed) }
                    }
                } else if type == "response.completed" || type == "response.done" {
                    if let resp = obj["response"] as? [String: Any], let id = resp["id"] as? String {
                        previousResponseID = id
                    }
                    let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !tail.isEmpty { onLine(tail) }
                    return
                } else if type == "error" || type == "response.failed" {
                    let msgStr = (obj["error"] as? [String: Any])?["message"] as? String ?? "WebSocket response failed"
                    reset()
                    throw ProviderError.invalidResponse(msgStr)
                }
            }
        } catch {
            reset()
            throw error
        }
    }

    private static func decodeJSON(_ msg: URLSessionWebSocketTask.Message) -> [String: Any]? {
        let data: Data
        switch msg {
        case .string(let s): data = Data(s.utf8)
        case .data(let d): data = d
        @unknown default: return nil
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
