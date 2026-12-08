// AIClient — OpenAI-compatible chat; intensity + think-strip + history compression.

import Foundation
import MonitorKit

public struct AIMessage: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let role: Role
    public var content: String
    /// Hidden reasoning extracted from model (think blocks); not shown by default.
    public var thinking: String?
    public let date: Date
    public var isSummary: Bool
    /// Structured next-steps (cleanup / uninstall / monitor…). Empty for pure text.
    public var actions: [DefierAction]

    public enum Role: String, Sendable {
        case system, user, assistant
    }

    public init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        thinking: String? = nil,
        date: Date = Date(),
        isSummary: Bool = false,
        actions: [DefierAction] = []
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.thinking = thinking
        self.date = date
        self.isSummary = isSummary
        self.actions = actions
    }

    /// Content suitable for API (assistant: final answer only, no action JSON).
    public var apiContent: String {
        if role == .assistant {
            let parsed = DefierActionParser.parse(from: content)
            if !parsed.displayText.isEmpty { return parsed.displayText }
            return AIReplyParser.displayText(from: content).answer
        }
        return content
    }
}

public enum AIClientError: LocalizedError {
    case disabled
    case notConfigured
    case badURL
    case redirectBlocked(Int)
    case http(Int, String)
    case emptyResponse
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .disabled: return "AI 已关闭（设置里开启）"
        case .notConfigured: return "未配置 API Key 或本地 Endpoint"
        case .badURL: return "Base URL / Endpoint 无效"
        case .redirectBlocked(let code):
            return AppLanguage.current.isEnglish
                ? "AI endpoint redirected (HTTP \(code)). The request was stopped to protect your data. Set the final endpoint URL and retry."
                : "AI 端点返回重定向（HTTP \(code)），已停止转发以保护数据。请配置最终端点地址后重试。"
        case .http(let code, let body): return "HTTP \(code)：\(body)"
        case .emptyResponse: return L10n.t("chat.empty_model")
        case .network(let m): return m
        }
    }
}

/// Parse MiniMax / Qwen style think tags and markdown fences.
public enum AIReplyParser {
    public struct Parsed: Sendable {
        public let answer: String
        public let thinking: String?
    }

    private static let thinkRegexes: [NSRegularExpression] = [
        #"(?is)<think>(.*?)</think>"#,
        #"(?is)<thinking>(.*?)</thinking>"#,
        #"(?is)<reasoning>(.*?)</reasoning>"#
    ].compactMap { try? NSRegularExpression(pattern: $0) }
    private static let openThinkRegex = try? NSRegularExpression(pattern: #"(?i)<(?:think|thinking|reasoning)>"#)
    private static let closeThinkRegex = try? NSRegularExpression(pattern: #"(?i)</(?:think|thinking|reasoning)>"#)
    /// Strip only explicit thinking fence headers — NEVER strip bare closing ``` lines from code blocks.
    private static let thinkFenceRegex = try? NSRegularExpression(pattern: #"(?im)^\s*```(?:thinking|reason|reasoning)\s*$"#)
    private static let defierTagRegex = try? NSRegularExpression(pattern: #"(?m)^\s*defier-json\s*$"#)
    private static let trailingPartialTagRegex = try? NSRegularExpression(pattern: #"(?i)<(?:/?(?:t(?:h(?:i(?:n(?:k(?:i(?:n(?:g)?)?)?)?)?)?)?|r(?:e(?:a(?:s(?:o(?:n(?:i(?:n(?:g)?)?)?)?)?)?)?)?)?)?$"#)

    public static func displayText(from raw: String) -> Parsed {
        var text = raw
        var thinkingParts: [String] = []
        var sawThinkBlock = false

        // <think>...</think> or <thinking>...</thinking>
        for re in thinkRegexes {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            let matches = re.matches(in: text, options: [], range: range)
            if !matches.isEmpty { sawThinkBlock = true }
            for match in matches {
                guard match.numberOfRanges > 1,
                      let r = Range(match.range(at: 1), in: text) else { continue }
                let part = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !part.isEmpty { thinkingParts.append(part) }
            }
            if !matches.isEmpty {
                text = re.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
            }
        }

        // 未闭合 <think>（推理模型流式首包或被 max_tokens 截断）：其后整段按思考处理，绝不泄进气泡
        if let openRe = openThinkRegex,
           let openMatch = openRe.firstMatch(in: text, options: [], range: NSRange(text.startIndex..<text.endIndex, in: text)),
           let openRange = Range(openMatch.range, in: text) {
            let tail = String(text[openRange.lowerBound...])
            let hasClose = closeThinkRegex?.firstMatch(in: tail, options: [], range: NSRange(tail.startIndex..<tail.endIndex, in: tail)) != nil
            if !hasClose {
                sawThinkBlock = true
                let part = String(text[openRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !part.isEmpty { thinkingParts.append(part) }
                text = String(text[..<openRange.lowerBound])
            }
        }

        if let re = thinkFenceRegex {
            text = re.stringByReplacingMatches(in: text, options: [], range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // collapse excess blank lines
        while text.contains("\n\n\n") {
            text = text.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        // strip leaked fence language tags
        if let re = defierTagRegex {
            text = re.stringByReplacingMatches(in: text, options: [], range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        let thinking = thinkingParts.isEmpty ? nil : thinkingParts.joined(separator: "\n\n")
        // 正文空时：不要塞「（已思考完毕…）」占位；也绝不把裸 <think> 原文回吐进气泡。
        let answer: String
        if !text.isEmpty {
            answer = text
        } else if thinking != nil || sawThinkBlock {
            answer = ""
        } else {
            answer = DefierActionParser.userVisibleProse(raw)
        }
        return Parsed(answer: answer, thinking: thinking)
    }

    /// Lightweight live preview sanitizer for SSE streaming: hides incomplete `<think>` tags,
    /// partial opening prefixes (`<`, `<th`, `` ` ``), and trailing ```` ```defier-json ```` blocks.
    public static func liveStreamPreview(from raw: String) -> String {
        var sanitizedRaw = raw
        if let re = trailingPartialTagRegex {
            let ns = NSRange(sanitizedRaw.startIndex..<sanitizedRaw.endIndex, in: sanitizedRaw)
            sanitizedRaw = re.stringByReplacingMatches(in: sanitizedRaw, options: [], range: ns, withTemplate: "")
        }
        var stripped = displayText(from: sanitizedRaw).answer
        if stripped.isEmpty { return "" }
        if let fence = stripped.range(of: "```") {
            stripped = String(stripped[..<fence.lowerBound])
        }
        // Hide trailing partial backtick runs (` or ``) that may become a ``` fence on the next token.
        while stripped.hasSuffix("`") {
            stripped.removeLast()
        }
        return DefierActionParser.userVisibleProse(stripped)
    }
}

public enum AIClient {
    /// 解析可用端点。新用户无 Key → nil（不发网）。
    /// 本机 loopback 可无远程摘要；LAN/公网须已 acknowledged 且通过 endpoint policy。
    public static func resolveEndpoint(_ settings: AISettings) -> (base: String, model: String, apiKey: String?, useLocal: Bool)? {
        guard settings.enabled, settings.mode != .off else { return nil }
        switch settings.mode {
        case .cloud:
            return resolveCloud(settings)
        case .localOnly:
            return resolveLocal(settings, allowCloudFallback: false)
        case .localFirst:
            if let local = resolveLocal(settings, allowCloudFallback: false) {
                return local
            }
            return resolveCloud(settings)
        case .off:
            return nil
        }
    }

    private static func resolveCloud(_ settings: AISettings) -> (base: String, model: String, apiKey: String?, useLocal: Bool)? {
        // 新用户无 Key：不请求
        guard settings.isConfiguredForCloud else { return nil }
        let cls = AIEndpointPolicy.classify(settings.baseURL)
        guard cls.isRequestAllowed else { return nil }
        // 非 loopback 云端须已确认隐私摘要
        if cls.requiresRemotePrivacyAck, !settings.cloudPrivacyAcknowledged {
            return nil
        }
        return (settings.baseURL, settings.cloudModel, settings.apiKey, false)
    }

    private static func resolveLocal(
        _ settings: AISettings,
        allowCloudFallback: Bool
    ) -> (base: String, model: String, apiKey: String?, useLocal: Bool)? {
        guard settings.isConfiguredForLocal else {
            return allowCloudFallback ? resolveCloud(settings) : nil
        }
        let cls = AIEndpointPolicy.classify(settings.localEndpoint)
        // M08-1: local 模式仅 loopback / 私网·link-local；公网禁止挂「本地」标签
        guard AIEndpointPolicy.mayRequestAsLocalMode(
            settings.localEndpoint,
            privacyAcknowledged: settings.cloudPrivacyAcknowledged
        ) else {
            return allowCloudFallback ? resolveCloud(settings) : nil
        }
        switch cls.kind {
        case .loopback:
            // 真本机：无需远程摘要
            return (settings.localEndpoint, settings.localModel, nil, true)
        case .privateLAN:
            // useLocal=false：UI 勿当「纯本机」；仍用配置的 localEndpoint 传输
            return (settings.localEndpoint, settings.localModel, nil, false)
        case .remote, .invalid:
            return allowCloudFallback ? resolveCloud(settings) : nil
        }
    }

    public static func chatURL(from baseRaw: String) throws -> URL {
        guard var base = AIEndpointPolicy.normalizedBaseURLString(baseRaw),
              AIEndpointPolicy.classify(base).isRequestAllowed else {
            throw AIClientError.badURL
        }
        while base.hasSuffix("/") { base.removeLast() }
        let full: String
        if base.contains("/chat/completions") {
            full = base
        } else if base.hasSuffix("/v1") {
            full = base + "/chat/completions"
        } else {
            // OpenAI-style root without /v1
            full = base + "/v1/chat/completions"
        }
        guard let u = URL(string: full), let host = u.host, !host.isEmpty else {
            throw AIClientError.badURL
        }
        return u
    }

    private static let capabilityLock = NSLock()
    /// Endpoint+model pairs known to reject `reasoning_effort` / `enable_thinking` with HTTP 400/422.
    private static var endpointsWithoutReasoningFields: Set<String> = []

    private static func capabilityKey(url: URL, model: String) -> String {
        "\(url.absoluteString)|\(model)"
    }

    private static func omitsReasoningFields(for url: URL, model: String) -> Bool {
        capabilityLock.lock()
        defer { capabilityLock.unlock() }
        return endpointsWithoutReasoningFields.contains(capabilityKey(url: url, model: model))
    }

    private static func markOmitsReasoningFields(for url: URL, model: String) {
        capabilityLock.lock()
        endpointsWithoutReasoningFields.insert(capabilityKey(url: url, model: model))
        capabilityLock.unlock()
    }

    private static func buildAPIMessages(
        packed: PackedHistory,
        intensity: AIIntensity,
        systemExtra: String?,
        systemOverride: String?
    ) -> [[String: String]] {
        // Keep the leading system prompt byte-stable across turns so cloud Prompt Cache and local
        // Ollama KV-Cache hit at ~90%. Place volatile summary and live Mac context in a dedicated
        // trailing `system` message right before the latest user turn (preserving trust boundary
        // separation from untrusted user text).
        let staticSystem = systemOverride ?? systemPrompt(intensity: intensity, extra: nil, summary: nil)
        var apiMessages: [[String: String]] = [
            ["role": "system", "content": staticSystem]
        ]

        var volatileBlocks: [String] = []
        if let summary = packed.summary, !summary.isEmpty {
            let header = AppLanguage.current.isEnglish
                ? "[Earlier conversation summary — for continuity; do not recite verbatim]"
                : "【更早对话摘要，供连贯，勿原样复读】"
            volatileBlocks.append("\(header)\n\(summary)")
        }
        if let extra = systemExtra, !extra.isEmpty, systemOverride == nil {
            let header = AppLanguage.current.isEnglish
                ? "[Live Mac summary — use only these paths/bundleIDs/pids]"
                : "【当前本机摘要 — 只能据此给 path/bundleID/pid】"
            volatileBlocks.append("\(header)\n\(extra)")
        }

        let recent = packed.recent
        let insertSystemBeforeLastUser = !volatileBlocks.isEmpty && recent.last?.role == .user
        for (idx, m) in recent.enumerated() {
            if insertSystemBeforeLastUser && idx == recent.count - 1 {
                apiMessages.append(["role": "system", "content": volatileBlocks.joined(separator: "\n\n")])
            }
            apiMessages.append(["role": m.role.rawValue, "content": m.apiContent])
        }
        if !volatileBlocks.isEmpty && !insertSystemBeforeLastUser {
            apiMessages.append(["role": "system", "content": volatileBlocks.joined(separator: "\n\n")])
        }
        return apiMessages
    }

    private static func buildRequestBody(
        model: String,
        apiMessages: [[String: String]],
        intensity: AIIntensity,
        apiKey: String?,
        chatURL: URL,
        stream: Bool,
        stripReasoningFields: Bool = false
    ) -> [String: Any] {
        let knobs = knobs(for: intensity)
        var body: [String: Any] = [
            "model": model,
            "messages": apiMessages,
            "temperature": knobs.temperature,
            "max_tokens": knobs.maxTokens
        ]
        if stream {
            body["stream"] = true
        }
        if !stripReasoningFields && !omitsReasoningFields(for: chatURL, model: model) {
            if let effort = knobs.reasoningEffort {
                body["reasoning_effort"] = effort
            }
            if apiKey == nil, intensity != .deep {
                body["reasoning_effort"] = "none"
            }
            if intensity == .deep {
                body["enable_thinking"] = true
            } else if intensity == .light {
                body["enable_thinking"] = false
            }
        }
        return body
    }

    private static func ensureLocalRuntimeIfNeeded(
        endpoint: (base: String, model: String, apiKey: String?, useLocal: Bool)
    ) async throws {
        try Task.checkCancellation()
        guard endpoint.useLocal else { return }
        // Only wake an already-installed local daemon; NEVER trigger a background GitHub download during chat.
        try await OllamaRuntime.wakeInstalledDaemonIfAvailable(endpoint: endpoint.base)
        try Task.checkCancellation()
    }

    public static func chat(
        messages: [AIMessage],
        settings: AISettings,
        intensity: AIIntensity,
        systemExtra: String? = nil,
        rollingSummary: String? = nil,
        systemOverride: String? = nil,
        prepacked: PackedHistory? = nil
    ) async throws -> AIMessage {
        guard settings.enabled, settings.mode != .off else { throw AIClientError.disabled }
        guard let ep = resolveEndpoint(settings) else { throw AIClientError.notConfigured }
        // 请求边界重复执行 endpoint policy
        let cls = AIEndpointPolicy.classify(ep.base)
        guard cls.isRequestAllowed else { throw AIClientError.badURL }
        if cls.requiresRemotePrivacyAck, !settings.cloudPrivacyAcknowledged {
            throw AIClientError.notConfigured
        }
        let chatURL = try chatURL(from: ep.base)
        try await ensureLocalRuntimeIfNeeded(endpoint: ep)

        let packed = prepacked ?? packHistory(
            messages: messages,
            keepRecentTurns: settings.keepRecentTurns,
            charBudget: settings.historyCharBudget,
            existingSummary: rollingSummary
        )

        let apiMessages = buildAPIMessages(
            packed: packed,
            intensity: intensity,
            systemExtra: systemExtra,
            systemOverride: systemOverride
        )
        var body = buildRequestBody(
            model: ep.model,
            apiMessages: apiMessages,
            intensity: intensity,
            apiKey: ep.apiKey,
            chatURL: chatURL,
            stream: false
        )

        var req = URLRequest(url: chatURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = ep.apiKey, !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = intensity == .deep ? 120 : 60

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await AIRequestTransport.data(for: req)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw AIClientError.network(error.localizedDescription)
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if (300..<400).contains(code) { throw AIClientError.redirectBlocked(code) }
        if code < 200 || code >= 300 {
            let text = String(decoding: data, as: UTF8.self)
            // Retry without optional fields if 400/422 (gateway rejects reasoning_effort / enable_thinking)
            if (code == 400 || code == 422), body["reasoning_effort"] != nil || body["enable_thinking"] != nil {
                body.removeValue(forKey: "reasoning_effort")
                body.removeValue(forKey: "enable_thinking")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
                let (d2, r2) = try await AIRequestTransport.data(for: req)
                let c2 = (r2 as? HTTPURLResponse)?.statusCode ?? 0
                if (300..<400).contains(c2) { throw AIClientError.redirectBlocked(c2) }
                if c2 >= 200 && c2 < 300 {
                    markOmitsReasoningFields(for: chatURL, model: ep.model)
                    return try parseAssistant(data: d2)
                }
                let text2 = String(decoding: d2, as: UTF8.self)
                let short2 = text2.count > 280 ? String(text2.prefix(280)) + "…" : text2
                throw AIClientError.http(c2, short2.isEmpty ? "无响应体" : short2)
            }
            let short = text.count > 280 ? String(text.prefix(280)) + "…" : text
            throw AIClientError.http(code, short.isEmpty ? "无响应体" : short)
        }
        return try parseAssistant(data: data)
    }

    /// True SSE / NDJSON streaming chat for interactive responses (cuts perceived TTFT 10x–40x).
    /// Falls back transparently if the server replies with non-streaming JSON.
    public static func chatStream(
        messages: [AIMessage],
        settings: AISettings,
        intensity: AIIntensity,
        systemExtra: String? = nil,
        rollingSummary: String? = nil,
        systemOverride: String? = nil,
        prepacked: PackedHistory? = nil,
        onPreview: @escaping @Sendable (String) async -> Void
    ) async throws -> AIMessage {
        guard settings.enabled, settings.mode != .off else { throw AIClientError.disabled }
        guard let ep = resolveEndpoint(settings) else { throw AIClientError.notConfigured }
        let cls = AIEndpointPolicy.classify(ep.base)
        guard cls.isRequestAllowed else { throw AIClientError.badURL }
        if cls.requiresRemotePrivacyAck, !settings.cloudPrivacyAcknowledged {
            throw AIClientError.notConfigured
        }
        let chatURL = try chatURL(from: ep.base)
        try await ensureLocalRuntimeIfNeeded(endpoint: ep)

        let packed = prepacked ?? packHistory(
            messages: messages,
            keepRecentTurns: settings.keepRecentTurns,
            charBudget: settings.historyCharBudget,
            existingSummary: rollingSummary
        )
        let apiMessages = buildAPIMessages(
            packed: packed,
            intensity: intensity,
            systemExtra: systemExtra,
            systemOverride: systemOverride
        )

        func makeStreamRequest(stripReasoning: Bool) throws -> (URLRequest, [String: Any]) {
            let body = buildRequestBody(
                model: ep.model,
                apiMessages: apiMessages,
                intensity: intensity,
                apiKey: ep.apiKey,
                chatURL: chatURL,
                stream: true,
                stripReasoningFields: stripReasoning
            )
            var req = URLRequest(url: chatURL)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            if let key = ep.apiKey, !key.isEmpty {
                req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.timeoutInterval = intensity == .deep ? 120 : 60
            return (req, body)
        }

        var (req, body) = try makeStreamRequest(stripReasoning: false)
        var bytes: URLSession.AsyncBytes
        var resp: URLResponse
        do {
            (bytes, resp) = try await AIRequestTransport.bytes(for: req)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw AIClientError.network(error.localizedDescription)
        }

        var code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if (300..<400).contains(code) { throw AIClientError.redirectBlocked(code) }

        if (code == 400 || code == 422), body["reasoning_effort"] != nil || body["enable_thinking"] != nil {
            bytes.task.cancel()
            (req, body) = try makeStreamRequest(stripReasoning: true)
            do {
                (bytes, resp) = try await AIRequestTransport.bytes(for: req)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                throw AIClientError.network(error.localizedDescription)
            }
            code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (300..<400).contains(code) {
                bytes.task.cancel()
                throw AIClientError.redirectBlocked(code)
            }
            if (200..<300).contains(code) {
                markOmitsReasoningFields(for: chatURL, model: ep.model)
            }
        }

        if code < 200 || code >= 300 {
            var errData = Data()
            do {
                for try await b in bytes {
                    errData.append(b)
                    if errData.count >= 4096 {
                        bytes.task.cancel()
                        break
                    }
                }
            } catch {
                // Best-effort read of error body; surface HTTP status code regardless.
            }
            let text = String(decoding: errData, as: UTF8.self)
            let short = text.count > 280 ? String(text.prefix(280)) + "…" : text
            throw AIClientError.http(code, short.isEmpty ? "无响应体" : short)
        }

        // If gateway ignored `stream: true` and returned standard application/json, parse directly.
        let contentType = ((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("application/json") && !contentType.contains("ndjson") {
            var fullData = Data()
            for try await b in bytes {
                try Task.checkCancellation()
                fullData.append(b)
            }
            return try parseAssistant(data: fullData)
        }

        var rawContent = ""
        var rawReasoning = ""
        var lastEmitUptime: TimeInterval = 0
        var lastEmittedPreview = ""
        var sseDataLines: [String] = []
        var sawTerminalSignal = false

        func processJSONPayload(_ jsonStr: String) async throws -> Bool {
            guard let lineData = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else { return false }

            if let errVal = obj["error"] {
                let errMsg: String
                if let dict = errVal as? [String: Any] {
                    errMsg = (dict["message"] as? String) ?? "\(dict)"
                } else {
                    errMsg = "\(errVal)"
                }
                bytes.task.cancel()
                throw AIClientError.http(code, String(errMsg.prefix(280)))
            }

            var deltaText: String?
            var deltaReason: String?

            if let choices = obj["choices"] as? [[String: Any]], let first = choices.first {
                if let finish = first["finish_reason"] as? String, !finish.isEmpty {
                    sawTerminalSignal = true
                }
                if let delta = first["delta"] as? [String: Any] {
                    deltaText = delta["content"] as? String
                    deltaReason = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String)
                } else if let message = first["message"] as? [String: Any] {
                    deltaText = message["content"] as? String
                    deltaReason = (message["reasoning_content"] as? String) ?? (message["reasoning"] as? String)
                }
            } else if let message = obj["message"] as? [String: Any] {
                deltaText = message["content"] as? String
                deltaReason = (message["thinking"] as? String) ?? (message["reasoning"] as? String)
            }

            if let deltaReason, !deltaReason.isEmpty {
                rawReasoning += deltaReason
            }
            if let deltaText, !deltaText.isEmpty {
                rawContent += deltaText
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastEmitUptime >= 0.045 {
                    let preview = AIReplyParser.liveStreamPreview(from: rawContent)
                    if !preview.isEmpty && preview != lastEmittedPreview {
                        lastEmitUptime = now
                        lastEmittedPreview = preview
                        await onPreview(preview)
                    }
                }
            }

            if (obj["done"] as? Bool) == true {
                sawTerminalSignal = true
                return true
            }
            return false
        }

        do {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    if !sseDataLines.isEmpty {
                        let joined = sseDataLines.joined(separator: "\n")
                        sseDataLines.removeAll(keepingCapacity: true)
                        if joined == "[DONE]" {
                            sawTerminalSignal = true
                            break
                        }
                        if try await processJSONPayload(joined) { break }
                    }
                    continue
                }
                if trimmed.hasPrefix(":") { continue }
                if trimmed.hasPrefix("data:") {
                    let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    if payload == "[DONE]" {
                        sseDataLines.removeAll(keepingCapacity: true)
                        sawTerminalSignal = true
                        break
                    }
                    sseDataLines.append(payload)
                    // Fast path: single-line JSON data payload dispatches immediately without waiting for blank line.
                    let joined = sseDataLines.joined(separator: "\n")
                    if let d = joined.data(using: .utf8),
                       (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) != nil {
                        sseDataLines.removeAll(keepingCapacity: true)
                        if try await processJSONPayload(joined) { break }
                    }
                } else if trimmed.hasPrefix("{") {
                    if try await processJSONPayload(trimmed) { break }
                }
            }
            if !sseDataLines.isEmpty {
                let joined = sseDataLines.joined(separator: "\n")
                sseDataLines.removeAll()
                if joined != "[DONE]" {
                    _ = try await processJSONPayload(joined)
                }
            }
        } catch is CancellationError {
            bytes.task.cancel()
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            bytes.task.cancel()
            throw CancellationError()
        } catch let clientErr as AIClientError {
            bytes.task.cancel()
            throw clientErr
        } catch {
            bytes.task.cancel()
            if !sawTerminalSignal {
                throw AIClientError.network(error.localizedDescription)
            }
        }

        if rawContent.isEmpty && rawReasoning.isEmpty {
            throw AIClientError.emptyResponse
        }
        return buildAssistantMessage(content: rawContent, extraThink: rawReasoning.isEmpty ? nil : rawReasoning)
    }

    private static func buildAssistantMessage(content: String, extraThink: String?) -> AIMessage {
        let parsed = AIReplyParser.displayText(from: content)
        let thinking = [parsed.thinking, extraThink].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        let actionPack = DefierActionParser.parse(from: content)
        let actions = DefierActionGuard.sanitizeAll(actionPack.payload?.actions ?? [])
        let finalDisplay = Self.composeDisplay(
            primary: actionPack.displayText,
            secondary: parsed.answer,
            payloadSummary: actionPack.payload?.summary,
            hasActions: !actions.isEmpty
        )
        return AIMessage(
            role: .assistant,
            content: finalDisplay,
            thinking: thinking.isEmpty ? parsed.thinking : thinking,
            actions: actions
        )
    }

    private static func parseAssistant(data: Data) throws -> AIMessage {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let choices = json["choices"] as? [[String: Any]],
               let first = choices.first,
               let message = first["message"] as? [String: Any],
               let content = message["content"] as? String {
                let extraThink = (message["reasoning_content"] as? String)
                    ?? (message["reasoning"] as? String)
                return buildAssistantMessage(content: content, extraThink: extraThink)
            }
            if let message = json["message"] as? [String: Any],
               let content = message["content"] as? String {
                let extraThink = (message["thinking"] as? String) ?? (message["reasoning"] as? String)
                return buildAssistantMessage(content: content, extraThink: extraThink)
            }
        }
        throw AIClientError.emptyResponse
    }

    /// Prefer real prose; never leave a lone "（…）" bubble when we have actions or summary.
    private static func composeDisplay(
        primary: String,
        secondary: String,
        payloadSummary: String?,
        hasActions: Bool
    ) -> String {
        let candidates = [primary, secondary, payloadSummary ?? ""]
            .map { DefierActionParser.userVisibleProse($0) }
            .map { stripParenOnlyPlaceholder($0) }
            .filter { !$0.isEmpty }
            .filter { !$0.localizedCaseInsensitiveContains("defier-json") }
            .filter { !$0.contains("```") }

        if let best = candidates.first {
            return best
        }
        // JSON-only / think-only replies: one short human line, not decorative parentheses.
        if hasActions {
            return L10n.t("chat.actions_ready")
        }
        return L10n.t("chat.empty_model")
    }

    /// Drop strings that are only fullwidth/halfwidth parens, or old internal placeholders.
    private static func stripParenOnlyPlaceholder(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("（") && t.hasSuffix("）") && t.count <= 40 {
            // keep if it's a real sentence inside; drop pure junk markers
            let inner = String(t.dropFirst().dropLast())
            if inner.contains("已思考完毕") || inner.contains("模型未返回") || inner.isEmpty {
                return ""
            }
        }
        if t == "()" || t == "（）" || t == "[]" || t == "{}" { return "" }
        return t
    }

    private struct Knobs {
        let temperature: Double
        let maxTokens: Int
        let reasoningEffort: String?
    }

    private static func knobs(for intensity: AIIntensity) -> Knobs {
        switch intensity {
        case .light:
            return Knobs(temperature: 0.2, maxTokens: 400, reasoningEffort: "low")
        case .standard:
            return Knobs(temperature: 0.4, maxTokens: 900, reasoningEffort: "medium")
        case .deep:
            return Knobs(temperature: 0.5, maxTokens: 1800, reasoningEffort: "high")
        }
    }

    // MARK: - History compression

    public struct PackedHistory: Sendable {
        public let summary: String?
        public let recent: [AIMessage]
        public let didCompress: Bool
    }

    /// Keep last `keepRecentTurns` non-system messages; put older into summary blob.
    public static func packHistory(
        messages: [AIMessage],
        keepRecentTurns: Int,
        charBudget: Int,
        existingSummary: String?
    ) -> PackedHistory {
        let dialog = messages.filter { $0.role == .user || $0.role == .assistant }
        let keep = max(4, keepRecentTurns)
        if dialog.count <= keep {
            // still enforce char budget by trimming oldest
            return trimToBudget(dialog, budget: charBudget, existingSummary: existingSummary)
        }
        let older = Array(dialog.dropLast(keep))
        let recent = Array(dialog.suffix(keep))
        var summaryLines: [String] = []
        if let existingSummary, !existingSummary.isEmpty {
            summaryLines.append(existingSummary)
        }
        for m in older {
            let role = m.role == .user ? "用户" : "助手"
            let snippet = String(m.apiContent.prefix(220))
            summaryLines.append("\(role)：\(snippet)")
        }
        // hard cap summary length
        var summary = summaryLines.joined(separator: "\n")
        if summary.count > 3500 {
            summary = "…" + String(summary.suffix(3500))
        }
        return trimToBudget(recent, budget: charBudget, existingSummary: summary)
    }

    private static func trimToBudget(_ recent: [AIMessage], budget: Int, existingSummary: String?) -> PackedHistory {
        var r = recent
        var sum = existingSummary
        var total = r.reduce(0) { $0 + $1.apiContent.count } + (sum?.count ?? 0)
        var compressed = sum != nil && !(sum?.isEmpty ?? true)
        while total > budget && r.count > 4 {
            let dropped = r.removeFirst()
            let role = dropped.role == .user ? "用户" : "助手"
            let line = "\(role)：\(String(dropped.apiContent.prefix(160)))"
            sum = ((sum ?? "") + "\n" + line)
            if let s = sum, s.count > 3500 {
                sum = "…" + String(s.suffix(3500))
            }
            total = r.reduce(0) { $0 + $1.apiContent.count } + (sum?.count ?? 0)
            compressed = true
        }
        return PackedHistory(summary: sum, recent: r, didCompress: compressed)
    }

    public static func testConnection(settings: AISettings) async -> String {
        do {
            let probe = AppLanguage.current.isEnglish ? "Reply with only: ok" : "请只回复：ok"
            let sys = AppLanguage.current.isEnglish
                ? "Connectivity test. Reply with one word: ok."
                : "你是连通性测试。只回复一个词 ok。"
            let reply = try await chat(
                messages: [AIMessage(role: .user, content: probe)],
                settings: settings,
                intensity: .light,
                systemOverride: sys
            )
            guard !reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  reply.content != L10n.t("chat.empty_model") else {
                throw AIClientError.emptyResponse
            }
            return L10n.t("settings.test_ok", String(reply.content.prefix(80)))
        } catch {
            return L10n.t("settings.test_fail", error.localizedDescription)
        }
    }

    public static func systemPrompt(intensity: AIIntensity, extra: String?, summary: String?) -> String {
        var s = """
        你是 MacDefier 的 Mr. Defier（本机 Mac 管理助手）。

        【权限红线 — 系统级强制，不可违反】
        - 你只允许：读摘要、分析、给建议、输出可点按钮（跳转界面）。
        - 你绝对不允许：删除/移动/改写任何文件或文件夹；清空废纸篓；执行 rm、卸载命令、shell、脚本。
        - 你绝对不允许：声称「已删除」「已清理完成」「已卸载成功」——你做不到，只有用户在 App 里点确认后才会进废纸篓。
        - cleanup / uninstall 类按钮的含义仅是「打开预览页让用户自己勾选」，不是授权你删东西。
        - 禁止恐吓式安全话术；禁止假装已杀毒/已加速/已清理。

        【语气 · 一读性（强制）】
        - 像靠谱朋友顺口说一句，不要公文腔、播报腔、诊断报告腔。
        - 不用「偏紧/负载/占用较高/建议立即/务必/存在风险」这类生硬或吓人词；改成「有点满」「在忙」「可以先看看」。
        - 事实照说，语气放软；能肯定就肯定，别端着。
        - 仍禁止恐吓式安全话术；大软件≠故障。

        【回答形态】
        - \(AppLanguage.current.aiLanguageRule)
        - Body: **1–2 short sentences only**. Friendly. No report tone. No bullet walls.
        - Do **not** repeat action card titles in the body (cards already show them).
        - No <think>, no markdown headings, no bullet lists of apps (use actions for that).
        - Numbers/paths only from the live Mac summary. Large app ≠ malware/broken.
        - Games can be huge — say so calmly; don't push uninstall unless user wants free space.

        【输出格式 — 强制 · 必须两段】
        A) Human line(s): 1–2 sentences the user reads in the bubble. **Never** write the words defier-json, ```, or raw JSON here.
        B) Then a **complete** fenced block (open AND close with ```). Language tag: defier-json

        Example shape (structure only):
        Wuthering Waves is the big install (~155 GB); that's normal for a game. For free space, chat caches and Xcode leftovers are more realistic.
        ```defier-json
        {"summary":"one-line echo","actions":[{"type":"open_software","title":"Open Apps","detail":"Browse sizes"}]}
        ```

        Rules for the JSON block:
        - Must be valid JSON inside a **closed** ```defier-json ... ``` fence.
        - Never leave an unclosed fence or a bare "defier-json" line in the human part.
        - type only: cleanup | open_ai_tools | uninstall | open_software | open_software_services | open_monitor | open_diagnostic | quit_process | quit_automated_browser | shutdown_simulators | open_settings
        - quit_automated_browser / shutdown_simulators: only when explicitly listed in the live summary; if a KeepAlive LaunchAgent is respawning background processes, suggest open_software_services (set "label" to the exact LaunchAgent label from the live summary) so the user can pause it.
        - uninstall: path/bundleID must come from the live summary.
        - Prefer ≤ 4 actions. summary language = UI language.
        - If no actions, actions=[] and put the reason in the human lines.
        """
        switch intensity {
        case .light:
            s += AppLanguage.current.isEnglish
                ? "\nIntensity=Light: at most 3 actions; body max 2 short sentences."
                : "\n强度=轻：最多 3 个 actions，正文最多两句。"
        case .standard:
            s += AppLanguage.current.isEnglish
                ? "\nIntensity=Standard: at most 4 actions; body max 2 sentences."
                : "\n强度=标准：最多 4 个 actions，正文两句内。"
        case .deep:
            s += AppLanguage.current.isEnglish
                ? "\nIntensity=Deep: at most 5 actions; body still short (not an essay)."
                : "\n强度=深：最多 5 个 actions，正文仍要短，不要长文。"
        }
        // Always restate language LAST so the model does not ignore it
        s += "\n\n" + AppLanguage.current.aiLanguageRule
        s += AppLanguage.current.isEnglish
            ? "\n\nFinal check: human bubble must NOT contain defier-json, triple-backticks, or JSON braces."
            : "\n\n最终检查：用户气泡里禁止出现 defier-json、``` 或 JSON 大括号。"
        if let summary, !summary.isEmpty {
            s += AppLanguage.current.isEnglish
                ? "\n\n[Earlier conversation summary — for continuity; do not recite verbatim]\n" + summary
                : "\n\n【更早对话摘要，供连贯，勿原样复读】\n" + summary
        }
        if let extra, !extra.isEmpty {
            s += AppLanguage.current.isEnglish
                ? "\n\n[Live Mac summary — use only these paths/bundleIDs/pids]\n" + extra
                : "\n\n【当前本机摘要 — 只能据此给 path/bundleID/pid】\n" + extra
        }
        return s
    }
}
