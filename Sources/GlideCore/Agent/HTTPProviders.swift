import Foundation

/// Thin zero-SDK OpenAI-compatible HTTP client (OpenAI, OpenRouter, Groq, Ollama, LM Studio, MLX).
public struct OpenAICompatibleProvider: ModelProvider {
    public let vendor: String
    public let model: String
    public let baseURL: String
    public let apiKey: String?
    public let isCloud: Bool
    public var identifier: String { "\(vendor):\(model)" }

    public init(vendor: String, model: String, baseURL: String, apiKey: String?, isCloud: Bool) {
        self.vendor = vendor
        self.model = model
        self.baseURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.apiKey = apiKey
        self.isCloud = isCloud
    }

    public func complete(_ request: ModelRequest) async throws -> ModelResponse {
        let start = CFAbsoluteTimeGetCurrent()
        guard let url = URL(string: "\(baseURL)/chat/completions") else {
            throw ProviderError.invalidSpec(identifier)
        }
        var req = URLRequest(url: url, timeoutInterval: 45)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let userContent: Any
        if let jpeg = request.jpegImage {
            let b64 = jpeg.base64EncodedString()
            userContent = [
                ["type": "text", "text": request.userPrompt],
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)", "detail": "low"]],
            ]
        } else {
            userContent = request.userPrompt
        }

        var body: [String: Any] = [
            "model": model,
            "temperature": request.temperature,
            "max_tokens": request.maxTokens,
            "messages": [
                ["role": "system", "content": request.systemPrompt],
                ["role": "user", "content": userContent],
            ],
        ]
        if request.requestLogprobs {
            body["logprobs"] = true
            body["top_logprobs"] = 5
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw ProviderError.invalidResponse("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw ProviderError.invalidResponse("Missing choices[0].message.content")
        }

        let usage = json["usage"] as? [String: Any]
        let inTok = (usage?["prompt_tokens"] as? Int) ?? 0
        let outTok = (usage?["completion_tokens"] as? Int) ?? 0

        var probs: [String: Double] = [:]
        if let lp = first["logprobs"] as? [String: Any],
           let lpContent = lp["content"] as? [[String: Any]],
           let firstTok = lpContent.first,
           let tops = firstTok["top_logprobs"] as? [[String: Any]] {
            for entry in tops {
                if let tok = entry["token"] as? String, let logp = entry["logprob"] as? Double {
                    probs[tok.trimmingCharacters(in: .whitespaces)] = exp(logp)
                }
            }
        }

        return ModelResponse(
            text: content.trimmingCharacters(in: .whitespacesAndNewlines),
            inputTokens: inTok,
            outputTokens: outTok,
            firstTokenProbs: probs,
            inferMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        )
    }

    public func streamLines(_ request: ModelRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    guard let url = URL(string: "\(baseURL)/chat/completions") else {
                        throw ProviderError.invalidSpec(identifier)
                    }
                    var req = URLRequest(url: url, timeoutInterval: 60)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    if let apiKey {
                        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                    }
                    let userContent: Any
                    if let jpeg = request.jpegImage {
                        let imageURL: [String: String] = [
                            "url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())",
                            "detail": "low",
                        ]
                        let parts: [[String: Any]] = [
                            ["type": "text", "text": request.userPrompt],
                            ["type": "image_url", "image_url": imageURL],
                        ]
                        userContent = parts
                    } else {
                        userContent = request.userPrompt
                    }

                    let body: [String: Any] = [
                        "model": model,
                        "temperature": request.temperature,
                        "max_tokens": request.maxTokens,
                        "stream": true,
                        "messages": [
                            ["role": "system", "content": request.systemPrompt],
                            ["role": "user", "content": userContent],
                        ],
                    ]
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        throw ProviderError.httpError(code, "Stream failed")
                    }

                    var buffer = ""
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data: ") else { continue }
                        let payload = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        guard let d = payload.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                              let choices = obj["choices"] as? [[String: Any]],
                              let delta = choices.first?["delta"] as? [String: Any],
                              let piece = delta["content"] as? String else { continue }
                        buffer += piece
                        while let nl = buffer.firstIndex(of: "\n") {
                            let completed = String(buffer[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                            buffer = String(buffer[buffer.index(after: nl)...])
                            if !completed.isEmpty { continuation.yield(completed) }
                        }
                    }
                    let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !tail.isEmpty { continuation.yield(tail) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}

/// Thin zero-SDK Anthropic Messages adapter with `cache_control: ephemeral` prompt caching.
public struct AnthropicProvider: ModelProvider {
    public let model: String
    public let apiKey: String
    public let isCloud = true
    public var identifier: String { "anthropic:\(model)" }

    public init(model: String, apiKey: String) {
        self.model = model
        self.apiKey = apiKey
    }

    public func complete(_ request: ModelRequest) async throws -> ModelResponse {
        let start = CFAbsoluteTimeGetCurrent()
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        var req = URLRequest(url: url, timeoutInterval: 45)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        var contentBlocks: [[String: Any]] = []
        if let jpeg = request.jpegImage {
            contentBlocks.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": jpeg.base64EncodedString(),
                ],
            ])
        }
        contentBlocks.append(["type": "text", "text": request.userPrompt])

        let systemField: Any = request.cacheSystemPrompt
            ? [["type": "text", "text": request.systemPrompt, "cache_control": ["type": "ephemeral"]]]
            : request.systemPrompt

        let body: [String: Any] = [
            "model": model,
            "max_tokens": request.maxTokens,
            "temperature": request.temperature,
            "system": systemField,
            "messages": [["role": "user", "content": contentBlocks]],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw ProviderError.invalidResponse("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blocks = json["content"] as? [[String: Any]] else {
            throw ProviderError.invalidResponse("Missing content blocks")
        }
        let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
        let usage = json["usage"] as? [String: Any]
        return ModelResponse(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            inputTokens: (usage?["input_tokens"] as? Int) ?? 0,
            outputTokens: (usage?["output_tokens"] as? Int) ?? 0,
            inferMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        )
    }

    public func streamLines(_ request: ModelRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    let url = URL(string: "https://api.anthropic.com/v1/messages")!
                    var req = URLRequest(url: url, timeoutInterval: 60)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                    req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

                    var contentBlocks: [[String: Any]] = []
                    if let jpeg = request.jpegImage {
                        contentBlocks.append([
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": "image/jpeg",
                                "data": jpeg.base64EncodedString(),
                            ],
                        ])
                    }
                    contentBlocks.append(["type": "text", "text": request.userPrompt])

                    let systemField: Any
                    if request.cacheSystemPrompt {
                        let sysBlock: [String: Any] = [
                            "type": "text",
                            "text": request.systemPrompt,
                            "cache_control": ["type": "ephemeral"],
                        ]
                        systemField = [sysBlock]
                    } else {
                        systemField = request.systemPrompt
                    }

                    let body: [String: Any] = [
                        "model": model,
                        "max_tokens": request.maxTokens,
                        "temperature": request.temperature,
                        "stream": true,
                        "system": systemField,
                        "messages": [["role": "user", "content": contentBlocks]],
                    ]
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        throw ProviderError.httpError(code, "Anthropic stream failed")
                    }

                    var buffer = ""
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data: ") else { continue }
                        let payload = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        guard let d = payload.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                              (obj["type"] as? String) == "content_block_delta",
                              let delta = obj["delta"] as? [String: Any],
                              let piece = delta["text"] as? String else { continue }
                        buffer += piece
                        while let nl = buffer.firstIndex(of: "\n") {
                            let completed = String(buffer[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                            buffer = String(buffer[buffer.index(after: nl)...])
                            if !completed.isEmpty { continuation.yield(completed) }
                        }
                    }
                    let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !tail.isEmpty { continuation.yield(tail) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}

/// Thin zero-SDK Google Gemini REST adapter.
public struct GeminiProvider: ModelProvider {
    public let model: String
    public let apiKey: String
    public let isCloud = true
    public var identifier: String { "gemini:\(model)" }

    public init(model: String, apiKey: String) {
        self.model = model
        self.apiKey = apiKey
    }

    public func complete(_ request: ModelRequest) async throws -> ModelResponse {
        let start = CFAbsoluteTimeGetCurrent()
        let bare = model.replacingOccurrences(of: "models/", with: "")
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(bare):generateContent") else {
            throw ProviderError.invalidSpec(identifier)
        }
        var req = URLRequest(url: url, timeoutInterval: 45)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        var parts: [[String: Any]] = [["text": request.userPrompt]]
        if let jpeg = request.jpegImage {
            parts.append([
                "inline_data": [
                    "mime_type": "image/jpeg",
                    "data": jpeg.base64EncodedString(),
                ],
            ])
        }

        let body: [String: Any] = [
            "system_instruction": ["parts": [["text": request.systemPrompt]]],
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": [
                "temperature": request.temperature,
                "maxOutputTokens": request.maxTokens,
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw ProviderError.invalidResponse("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let outParts = content["parts"] as? [[String: Any]] else {
            throw ProviderError.invalidResponse("Missing Gemini candidates")
        }
        let text = outParts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        let usage = json["usageMetadata"] as? [String: Any]
        return ModelResponse(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            inputTokens: (usage?["promptTokenCount"] as? Int) ?? 0,
            outputTokens: (usage?["candidatesTokenCount"] as? Int) ?? 0,
            inferMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        )
    }
}

/// Offline scripted demo provider (no API key, no network).
public struct FakeDemoProvider: ModelProvider {
    public let isCloud = false
    public var identifier: String { "fake:demo" }

    public init() {}

    public func complete(_ request: ModelRequest) async throws -> ModelResponse {
        let lower = request.userPrompt.lowercased()
        let reply: String
        if lower.contains("favorite") || lower.contains("star") {
            reply = "click \"Star\"\ndone \"Starred the note.\""
        } else if lower.contains("color") {
            reply = "say \"The note color is currently shown in the Color button.\"\ndone \"Reported note color.\""
        } else if lower.contains("search") {
            reply = "press cmd+f\ntype \"Glide\"\ndone \"Opened search.\""
        } else {
            reply = "say \"Glide demo mode is active. Connect Ollama or an API key for general planning.\"\ndone \"Demo complete.\""
        }
        return ModelResponse(text: reply, inputTokens: 0, outputTokens: 0, firstTokenProbs: ["A": 0.92], inferMs: 1.0)
    }
}
