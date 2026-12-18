import Foundation

public struct AzureSettings: Sendable, Equatable {
    public static let defaultEndpoint = "https://ptco-ecn-azure-openai.openai.azure.com/openai/v1"
    public static let defaultDeployment = "ptco-ecn-gpt-6.2-astra"
    public var endpoint: String
    public var deployment: String
    public var apiKey: String
    /// "" leaves the parameter out so the deployment's own default applies.
    public var reasoningEffort: String

    public init(endpoint: String = AzureSettings.defaultEndpoint, deployment: String = AzureSettings.defaultDeployment,
                apiKey: String, reasoningEffort: String = "") {
        self.endpoint = endpoint
        self.deployment = deployment
        self.apiKey = apiKey
        self.reasoningEffort = reasoningEffort
    }
}

public enum ClientError: LocalizedError, Equatable {
    case missingKey, timeout, invalid, limit, unavailable, imageEncoding
    case authorization, forbidden, connection, model, configuration, service, filtered
    public var errorDescription: String? {
        switch self {
        case .missingKey: return "No Azure OpenAI API key is saved. Add the key in Settings."
        case .timeout: return "The model took over 60 seconds. Try again, or send less (Page text only) in Settings."
        case .invalid: return "The model returned an unreadable or incomplete answer. Try asking again."
        case .limit: return "The Azure OpenAI deployment reached a rate or quota limit. Wait a moment and try again."
        case .unavailable: return "The model could not answer. Check the endpoint and deployment in Settings."
        case .imageEncoding: return "Unable to prepare the image. Try again or choose Page text only in Settings."
        case .authorization: return "Azure OpenAI rejected the API key. Check that the key in Settings belongs to this resource."
        case .forbidden: return "Access was denied for this request. Check the key's permissions and that you are on the corporate network."
        case .connection: return "Could not reach Azure OpenAI. Check your connection and that you are on the corporate network (ECN or VPN)."
        case .model: return "The deployment was not found. Check the deployment name and endpoint in Settings."
        case .configuration: return "Azure OpenAI rejected a setting. Check the endpoint (https), deployment and reasoning effort in Settings."
        case .service: return "Azure OpenAI is temporarily unavailable. Try again later."
        case .filtered: return "The content filter blocked this request or its answer. Point at something else or rephrase the question."
        }
    }

    // An error message can quote the request, and the request holds page text.
    // Only the status and the short machine-readable codes decide the case.
    static func classify(status: Int, body: Data) -> ClientError {
        let error = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? [String: Any]
        let inner = (error?["inner_error"] ?? error?["innererror"]) as? [String: Any]
        let codes = [error?["code"], error?["type"], inner?["code"]].compactMap { ($0 as? String)?.lowercased() }
        if codes.contains("deploymentnotfound") || codes.contains("model_not_found") { return .model }
        switch status {
        case 400:
            return codes.contains("content_filter") || codes.contains("responsibleaipolicyviolation") ? .filtered : .configuration
        case 401: return .authorization
        case 403: return .forbidden
        case 404: return .model
        case 408: return .timeout
        case 429: return .limit
        case 500...599: return .service
        default: return .unavailable
        }
    }

    static func classify(_ error: Error) -> ClientError {
        if let known = error as? ClientError { return known }
        guard let code = (error as? URLError)?.code else { return .unavailable }
        switch code {
        case .timedOut: return .timeout
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
             .dnsLookupFailed, .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired, .cannotLoadFromNetwork, .internationalRoamingOff, .dataNotAllowed,
             .appTransportSecurityRequiresSecureConnection:
            return .connection
        default: return .unavailable
        }
    }
}

/// Only one request is active per panel. Nothing is cached, stored or logged.
@MainActor
public final class AzureClient {
    nonisolated static let outputTokens = 8000
    private let session: URLSession
    private var running: Task<Advice, Error>?
    var timeout: Duration = .seconds(60)

    public init(session: URLSession = AzureClient.privateSession()) {
        self.session = session
    }

    public nonisolated static func privateSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }

    public func cancel() {
        running?.cancel()
        running = nil
    }

    /// The key only ever goes to an https host, at `{endpoint}/responses`.
    nonisolated static func url(for endpoint: String) throws -> URL {
        var text = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = AzureSettings.defaultEndpoint }
        guard var parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil else {
            throw ClientError.configuration
        }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        if !parts.path.hasSuffix("/responses") { parts.path += "/responses" }
        parts.fragment = nil
        guard let url = parts.url else { throw ClientError.configuration }
        return url
    }

    nonisolated static func body(_ request: LessonRequest, settings: AzureSettings, image: String?) throws -> Data {
        var content: [[String: Any]] = [["type": "input_text", "text": try request.payload()]]
        // Low detail shrinks the picture to 512 pixels, which loses small text.
        if let image { content.append(["type": "input_image", "image_url": image, "detail": "high"]) }
        let deployment = settings.deployment.trimmingCharacters(in: .whitespacesAndNewlines)
        var body: [String: Any] = [
            "model": deployment.isEmpty ? AzureSettings.defaultDeployment : deployment,
            "instructions": request.instructions,
            "input": [["role": "user", "content": content]],
            "text": ["format": ["type": "json_schema", "name": "lesson", "strict": true,
                                "schema": LessonRequest.schemaObject] as [String: Any]],
            "store": false,
            // Reasoning tokens count against this, so a tight cap can leave no visible answer.
            "max_output_tokens": outputTokens
        ]
        let effort = settings.reasoningEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !effort.isEmpty { body["reasoning"] = ["effort": effort] }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    nonisolated static func advice(from data: Data) throws -> Advice {
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ClientError.invalid }
        let status = reply["status"] as? String
        let filter = "content_filter"
        if status == "failed" || reply["error"] is [String: Any] {
            let code = ((reply["error"] as? [String: Any])?["code"] as? String)?.lowercased()
            throw code == filter ? ClientError.filtered : ClientError.service
        }
        let parts = (reply["output"] as? [[String: Any]] ?? [])
            .filter { $0["type"] as? String == "message" }
            .flatMap { $0["content"] as? [[String: Any]] ?? [] }
        if parts.contains(where: { $0["type"] as? String == "refusal" }) { throw ClientError.filtered }
        if status == "incomplete" {
            let reason = (reply["incomplete_details"] as? [String: Any])?["reason"] as? String
            throw reason == filter ? ClientError.filtered : ClientError.invalid
        }
        guard status == nil || status == "completed" else { throw ClientError.invalid }
        let text = parts.filter { $0["type"] as? String == "output_text" }.compactMap { $0["text"] as? String }.joined()
        guard let answer = try? JSONDecoder().decode(Advice.self, from: Data(text.utf8)),
              !answer.shouldDisplay || !answer.isEmpty else { throw ClientError.invalid }
        return answer
    }

    // A redirect would carry the key header to another address.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private func send(_ lesson: LessonRequest, to url: URL, key: String, settings: AzureSettings) async throws -> Advice {
        var image: String?
        if lesson.reading.includesImage {
            // Reducing and encoding a full window takes tens of milliseconds: keep it off the main actor.
            image = await Task.detached { lesson.reading.image?.dataURL }.value
            try Task.checkCancellation()
            if image == nil { throw ClientError.imageEncoding }
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.httpBody = try Self.body(lesson, settings: settings, image: image)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(key, forHTTPHeaderField: "api-key")
        request.httpShouldHandleCookies = false
        var retried = false
        while true {
            let (data, response) = try await session.data(for: request, delegate: NoRedirects())
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw ClientError.unavailable }
            if (200...299).contains(http.statusCode) { return try Self.advice(from: data) }
            // One short wait when the service names it; never a retry loop.
            if !retried, [429, 503].contains(http.statusCode),
               let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
               (0...5).contains(wait) {
                retried = true
                try await Task.sleep(for: .milliseconds(Int(wait * 1000)))
                continue
            }
            throw ClientError.classify(status: http.statusCode, body: data)
        }
    }

    private final class Flag { var raised = false }

    public func explain(_ request: LessonRequest, settings: AzureSettings) async throws -> Advice {
        try Task.checkCancellation()
        let key = settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ClientError.missingKey }
        let url = try Self.url(for: settings.endpoint)
        cancel()
        let work = Task { try await self.send(request, to: url, key: key, settings: settings) }
        running = work
        let expired = Flag()
        let deadline = Task { [timeout] in
            try await Task.sleep(for: timeout)
            expired.raised = true
            work.cancel()
        }
        defer {
            deadline.cancel()
            if running == work { running = nil }
        }
        // Stopping, replacing or outliving a request is never a service failure.
        func interruption() -> Error? {
            if Task.isCancelled { return CancellationError() }
            if expired.raised { return ClientError.timeout }
            return work.isCancelled ? CancellationError() : nil
        }
        do {
            let answer = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            if let stop = interruption() { throw stop }
            return answer
        } catch {
            if let stop = interruption() { throw stop }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw ClientError.classify(error)
        }
    }
}
