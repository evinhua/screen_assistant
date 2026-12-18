import CoreGraphics
import Foundation
import Security
import Testing
@testable import ReadingCore

/// Answers for one made-up host each, so parallel tests never share state or touch the network.
private final class Stub: URLProtocol {
    enum Reply { case http(Int, String, [String: String] = [:]), hang, fail(URLError.Code) }
    final class Route: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [Reply]
        private var seen: [(URLRequest, Data)] = []
        init(_ replies: [Reply]) { self.replies = replies }
        var calls: [(request: URLRequest, body: Data)] { lock.withLock { seen.map { (request: $0.0, body: $0.1) } } }
        func next(_ request: URLRequest, _ body: Data) -> Reply {
            lock.withLock {
                seen.append((request, body))
                return replies.count > 1 ? replies.removeFirst() : replies[0]
            }
        }
    }
    private static let lock = NSLock()
    private static var routes: [String: Route] = [:]
    static func add(_ route: Route) -> String {
        let host = UUID().uuidString.lowercased() + ".invalid"
        lock.withLock { routes[host] = route }
        return host
    }
    private static func route(_ request: URLRequest) -> Route? {
        lock.withLock { request.url?.host.flatMap { routes[$0] } }
    }

    override class func canInit(with request: URLRequest) -> Bool { route(request) != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(buffer, count: count) }
            stream.close()
        }
        guard let route = Self.route(request), let url = request.url else { return }
        switch route.next(request, body) {
        case .hang: break
        case .fail(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .http(let status, let text, let headers):
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

@MainActor private func service(_ replies: Stub.Reply..., effort: String = "", deployment: String = "unit-deployment",
                                path: String = "/openai/v1") -> (AzureClient, AzureSettings, Stub.Route) {
    let route = Stub.Route(replies)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [Stub.self]
    let settings = AzureSettings(endpoint: "https://" + Stub.add(route) + path, deployment: deployment,
                                 apiKey: " unit-test-key\n", reasoningEffort: effort)
    return (AzureClient(session: URLSession(configuration: config)), settings, route)
}

private func lesson(_ text: String = "Synthetic sample", question: String = "Explain", image: Bool = false) -> LessonRequest {
    let reading = Reading(app: "Reader", lines: [Passage(text, .zero)], pointer: nil, image: image ? Data([1, 2, 3]) : nil)
    return LessonRequest(reading: reading, question: question, history: [], language: "English")
}

private let adviceJSON = """
{"should_display":true,"kind":"blank","topic":"Astronomy","answer":"ball","explanation":"The Sun is a ball of gas.",\
"items":[{"label":"1","answer":"B. Mercury","reason":"Nearest"}],"suggestions":["Compare"],"related":["Star"]}
"""

private func envelope(_ text: String = adviceJSON, status: String = "completed", part: String = "output_text",
                      extra: [String: Any] = [:]) -> String {
    let content: [String: Any] = part == "refusal" ? ["type": "refusal", "refusal": text]
        : ["type": part, "text": text, "annotations": [String]()]
    var reply: [String: Any] = ["id": "resp_1", "status": status, "error": NSNull(), "incomplete_details": NSNull(), "output": [
        ["type": "reasoning", "summary": [String](), "content": [["type": "output_text", "text": "not the answer"]]],
        ["type": "message", "role": "assistant", "content": [content]]
    ]]
    reply.merge(extra) { _, new in new }
    return String(decoding: try! JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
}

private func failure(_ code: Any, type: String = "", message: String = "Request failed", inner: String? = nil) -> String {
    var error: [String: Any] = ["code": code, "message": message, "type": type, "param": NSNull()]
    if let inner { error["inner_error"] = ["code": inner] }
    return String(decoding: try! JSONSerialization.data(withJSONObject: ["error": error]), as: UTF8.self)
}

@MainActor private func outcome(_ client: AzureClient, _ request: LessonRequest, _ settings: AzureSettings) async -> ClientError? {
    do {
        _ = try await client.explain(request, settings: settings)
        return nil
    } catch {
        return error as? ClientError
    }
}

@Test @MainActor func requestUsesResponsesWireFormatAndDecodesAnswerFields() async throws {
    let (client, settings, route) = service(.http(200, envelope()), path: "/openai/v1//")
    let request = lesson("Which planet is closest to the Sun?", question: LessonRequest.answerPage)
    let answer = try await client.explain(request, settings: settings)
    #expect(answer.kind == "blank" && answer.answer == "ball" && answer.topic == "Astronomy")
    #expect(answer.items == [Advice.Item(label: "1", answer: "B. Mercury", reason: "Nearest")])
    #expect(answer.suggestions == ["Compare"] && answer.related == ["Star"])

    let call = try #require(route.calls.first)
    #expect(route.calls.count == 1)
    #expect(call.request.url?.path == "/openai/v1/responses" && call.request.url?.query == nil)
    #expect(call.request.httpMethod == "POST")
    #expect(call.request.value(forHTTPHeaderField: "api-key") == "unit-test-key")
    #expect(call.request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(call.request.value(forHTTPHeaderField: "Authorization") == nil)
    let body = try #require(JSONSerialization.jsonObject(with: call.body) as? [String: Any])
    #expect(Set(body.keys) == ["model", "instructions", "input", "text", "store", "max_output_tokens"])
    #expect(body["model"] as? String == "unit-deployment")
    #expect(body["instructions"] as? String == request.instructions)
    #expect(body["store"] as? Bool == false)
    #expect(body["max_output_tokens"] as? Int == AzureClient.outputTokens)
    let format = try #require((body["text"] as? [String: Any])?["format"] as? [String: Any])
    #expect(format["type"] as? String == "json_schema" && format["name"] as? String == "lesson")
    #expect(format["strict"] as? Bool == true)
    let schema = try #require(format["schema"] as? [String: Any])
    #expect(NSDictionary(dictionary: schema).isEqual(to: LessonRequest.schemaObject))
    let input = try #require(body["input"] as? [[String: Any]])
    #expect(input.count == 1 && input[0]["role"] as? String == "user")
    let parts = try #require(input[0]["content"] as? [[String: Any]])
    #expect(parts.count == 1 && parts[0]["type"] as? String == "input_text")
    let text = try #require(parts[0]["text"] as? String)
    #expect(text == (try request.payload()))
    #expect(text.contains(#""task":"answerPage""#) && text.contains("Which planet is closest to the Sun?"))
}

@Test @MainActor func imageAndReasoningAreSentOnlyWhenSet() async throws {
    let (client, settings, route) = service(.http(200, envelope()), effort: " Low ", deployment: " ")
    _ = try await client.explain(lesson(image: true), settings: settings)
    let call = try #require(route.calls.first)
    let body = try #require(JSONSerialization.jsonObject(with: call.body) as? [String: Any])
    #expect(body["model"] as? String == AzureSettings.defaultDeployment)
    #expect((body["reasoning"] as? [String: String]) == ["effort": "low"])
    #expect(body["temperature"] == nil)
    let parts = try #require((body["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
    #expect(parts.map { $0["type"] as? String } == ["input_text", "input_image"])
    #expect(parts[1]["image_url"] as? String == "data:image/png;base64," + Data([1, 2, 3]).base64EncodedString())
    #expect(parts[1]["detail"] as? String == "high")
}

private func windowFrame(_ width: Int, _ height: Int, flat: Bool = false) throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if !flat {
        ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
        ctx.fill(CGRect(x: width / 8, y: height / 2, width: width / 2, height: height / 16))
    }
    return try #require(ctx.makeImage())
}

@MainActor private func sentImage(_ reading: Reading, question: String = LessonRequest.autoPage) async throws -> (url: String?, context: [String: Any]) {
    let (client, settings, route) = service(.http(200, envelope()))
    _ = try await client.explain(LessonRequest(reading: reading, question: question, history: [], language: "English"),
                                 settings: settings)
    let call = try #require(route.calls.first)
    let body = try #require(JSONSerialization.jsonObject(with: call.body) as? [String: Any])
    let parts = try #require((body["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
    #expect(parts.count <= 2 && parts[0]["type"] as? String == "input_text")
    let context = try #require(JSONSerialization.jsonObject(with: Data((parts[0]["text"] as? String ?? "").utf8)) as? [String: Any])
    guard parts.count == 2 else { return (nil, context) }
    #expect(parts[1]["type"] as? String == "input_image" && parts[1]["detail"] as? String == "high")
    return (parts[1]["image_url"] as? String, context)
}

@Test @MainActor func pageRequestWithoutPointerCarriesTheWindowImageWithItsOwnType() async throws {
    let window = WindowTarget(id: 3, pid: 4, bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117))
    let question = Passage("1. Which planet has rings?", CGRect(x: 0.1, y: 0.4, width: 0.5, height: 0.05))
    // A Retina window with no pointer inside it: reduced, JPEG, no ring announced.
    let large = try windowFrame(3456, 2234)
    let page = try await ScreenReader().analyze(large, window: window, app: "Chrome", pointer: nil,
                                                imageMode: .window, now: 0) { _, _ in [question] }
    #expect(!page.hasTarget)
    let sent = try await sentImage(page)
    let url = try #require(sent.url)
    #expect(url.hasPrefix("data:image/jpeg;base64,/9j/") && url.count < 1_000_000)
    #expect(url == page.image?.dataURL)
    #expect(sent.context["task"] as? String == "autoPage")
    #expect(sent.context["imageScope"] as? String == "window" && sent.context["imageHasPointerRing"] as? Bool == false)
    #expect(sent.context["windowPointer"] == nil)
    #expect(sent.context["questionLines"] as? [String] == [question.text])
    // The settled-page copy the panel keeps sends the same picture.
    #expect(try await sentImage(page.pageOnly, question: LessonRequest.answerPage).url == url)
    // A small window stays PNG, and the type always matches the bytes.
    let small = try await ScreenReader().analyze(try windowFrame(900, 600), window: window, app: "Chrome", pointer: nil,
                                                 imageMode: .window, now: 0) { _, _ in [question] }
    #expect(try await sentImage(small).url?.hasPrefix("data:image/png;base64,iVBOR") == true)
    // Text only, and a pointer crop without a pointer, send no picture.
    for mode in [ImageMode.none, .pointer] {
        let plain = try await ScreenReader().analyze(large, window: window, app: "Chrome", pointer: nil,
                                                     imageMode: mode, now: 0) { _, _ in [question] }
        let none = try await sentImage(plain)
        #expect(none.url == nil && none.context["imageScope"] == nil && none.context["imageHasPointerRing"] == nil)
    }
}

@Test @MainActor func blankCaptureSendsNoImage() async throws {
    let window = WindowTarget(id: 3, pid: 4, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
    for pointer in [nil, CGPoint(x: 0.5, y: 0.5)] {
        let blank = try await ScreenReader().analyze(try windowFrame(1200, 800, flat: true), window: window, app: "Chrome",
                                                     pointer: pointer, imageMode: .window, now: 0) { _, _ in [] }
        #expect(blank.looksBlank && !blank.includesImage && !blank.canExplain && blank.image == nil)
        #expect(!blank.pageOnly.includesImage)
        let sent = try await sentImage(blank)
        #expect(sent.url == nil && sent.context["imageScope"] == nil)
    }
}

@Test func endpointMustBeHTTPSAndIsNormalized() throws {
    #expect(try AzureClient.url(for: " https://Example.test/openai/v1/ ").absoluteString == "https://Example.test/openai/v1/responses")
    #expect(try AzureClient.url(for: "https://example.test/openai/v1/responses").path == "/openai/v1/responses")
    #expect(try AzureClient.url(for: "https://example.test/openai/v1?api-version=preview").absoluteString
            == "https://example.test/openai/v1/responses?api-version=preview")
    #expect(try AzureClient.url(for: "").absoluteString == AzureSettings.defaultEndpoint + "/responses")
    for bad in ["http://example.test/openai/v1", "example.test/openai/v1", "https:///openai/v1", "file:///tmp/x",
                "https://user:secret@example.test/openai/v1", "not a url"] {
        #expect(throws: ClientError.configuration) { try AzureClient.url(for: bad) }
    }
}

@Test @MainActor func missingKeyAndInsecureEndpointMakeNoRequest() async {
    let (client, settings, route) = service(.http(200, envelope()))
    var blank = settings
    blank.apiKey = " \n"
    #expect(await outcome(client, lesson(), blank) == .missingKey)
    var insecure = settings
    insecure.endpoint = settings.endpoint.replacingOccurrences(of: "https://", with: "http://")
    #expect(await outcome(client, lesson(), insecure) == .configuration)
    #expect(route.calls.isEmpty)
}

@Test @MainActor func httpFailuresMapToUserFacingErrors() async {
    let cases: [(Int, String, ClientError)] = [
        (401, failure("401", message: "Access denied due to invalid subscription key."), .authorization),
        (403, failure("403"), .forbidden),
        (404, failure("DeploymentNotFound"), .model),
        (404, "<html>Not found</html>", .model),
        (400, failure("model_not_found", type: "invalid_request_error"), .model),
        (400, failure("content_filter", type: "invalid_request_error"), .filtered),
        (400, failure("BadRequest", inner: "ResponsibleAIPolicyViolation"), .filtered),
        (400, failure("unsupported_value", type: "invalid_request_error"), .configuration),
        (400, failure(400), .configuration),
        (408, "", .timeout),
        (429, failure("rate_limit_exceeded"), .limit),
        (429, failure("429"), .limit),
        (500, failure("server_error"), .service),
        (503, "", .service),
        (418, failure("teapot"), .unavailable),
        (302, "", .unavailable)
    ]
    for (status, body, expected) in cases {
        let (client, settings, route) = service(.http(status, body))
        #expect(await outcome(client, lesson(), settings) == expected, "HTTP \(status) \(body)")
        #expect(route.calls.count == 1)
    }
}

@Test @MainActor func echoedPageTextNeverChangesClassificationOrReachesTheUser() async {
    let page = "Sign in: 401 unauthorized, 429 rate limit, content_filter, DeploymentNotFound, model_not_found"
    let echo = failure("server_error", type: "server_error", message: "Failed on input: " + page)
    let (client, settings, _) = service(.http(500, echo))
    #expect(await outcome(client, lesson(page), settings) == .service)
    let (second, other, _) = service(.http(400, failure("invalid_prompt", message: page)))
    #expect(await outcome(second, lesson(page), other) == .configuration)
    let (third, plain, _) = service(.http(502, page))
    #expect(await outcome(third, lesson(page), plain) == .service)
    #expect(ClientError.classify(status: 200, body: Data(page.utf8)) == .unavailable)
    let all: [ClientError] = [.missingKey, .timeout, .invalid, .limit, .unavailable, .imageEncoding, .authorization,
                              .forbidden, .connection, .model, .configuration, .service, .filtered]
    for error in all {
        let text = error.localizedDescription
        #expect(!text.isEmpty && !text.contains("Sign in") && !text.contains("unit-test-key"))
    }
    #expect(ClientError.connection.localizedDescription.contains("VPN"))
}

@Test @MainActor func refusalsFiltersAndUnusableRepliesAreNotShownAsAnswers() async throws {
    let hidden = #"{"should_display":false,"kind":"explain","topic":"","answer":"","explanation":"","items":[],"suggestions":[],"related":[]}"#
    let empty = hidden.replacingOccurrences(of: "false", with: "true")
    let cases: [(String, ClientError)] = [
        (envelope("I can't help with that.", part: "refusal"), .filtered),
        (envelope(status: "incomplete", extra: ["incomplete_details": ["reason": "max_output_tokens"]]), .invalid),
        (envelope(status: "incomplete", extra: ["incomplete_details": ["reason": "content_filter"]]), .filtered),
        (envelope(status: "failed", extra: ["error": ["code": "server_error", "message": "401 unauthorized"]]), .service),
        (envelope(status: "failed", extra: ["error": ["code": "content_filter", "message": "blocked"]]), .filtered),
        (envelope(status: "in_progress"), .invalid),
        (envelope("garbage"), .invalid),
        (envelope(adviceJSON, part: "summary_text"), .invalid),
        (envelope(empty), .invalid),
        (#"{"status":"completed","output":[]}"#, .invalid),
        ("[]", .invalid),
        ("", .invalid)
    ]
    for (body, expected) in cases {
        let (client, settings, _) = service(.http(200, body))
        #expect(await outcome(client, lesson(), settings) == expected, "\(body)")
    }
    let (client, settings, _) = service(.http(200, envelope(hidden)))
    #expect(try await client.explain(lesson(), settings: settings).shouldDisplay == false)
    // Page-wide answers may carry only items, and text may arrive in several parts.
    let items = #"{"should_display":true,"kind":"answer","topic":"Quiz","answer":"","explanation":"","items":[{"label":"1","answer":"B","reason":""}],"suggestions":[],"related":[]}"#
    let half = items.index(items.startIndex, offsetBy: 40)
    let split = #"{"output":[{"type":"message","content":[{"type":"output_text","text":\#(quoted(String(items[..<half])))},"#
        + #"{"type":"output_text","text":\#(quoted(String(items[half...])))}]}]}"#
    let (pageClient, pageSettings, _) = service(.http(200, split))
    #expect(try await pageClient.explain(lesson(), settings: pageSettings).items.first?.answer == "B")
}

private func quoted(_ text: String) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed]), as: UTF8.self)
}

@Test @MainActor func transportFailuresMapToConnectionOrTimeout() async {
    for (code, expected) in [(URLError.Code.cannotFindHost, ClientError.connection), (.notConnectedToInternet, .connection),
                             (.cannotConnectToHost, .connection), (.networkConnectionLost, .connection),
                             (.secureConnectionFailed, .connection), (.timedOut, .timeout), (.badServerResponse, .unavailable)] {
        let (client, settings, _) = service(.fail(code))
        #expect(await outcome(client, lesson(), settings) == expected)
    }
    let (client, settings, _) = service(.hang)
    client.timeout = .milliseconds(120)
    #expect(await outcome(client, lesson(), settings) == .timeout)
}

@Test @MainActor func cancellationIsNeverReportedAsAFailure() async throws {
    let (client, settings, route) = service(.hang)
    let start = ContinuousClock.now
    let stopped = Task { try await client.explain(lesson(), settings: settings) }
    try await Task.sleep(for: .milliseconds(150))
    client.cancel()
    await #expect(throws: CancellationError.self) { try await stopped.value }

    let outer = Task { try await client.explain(lesson(), settings: settings) }
    try await Task.sleep(for: .milliseconds(150))
    outer.cancel()
    await #expect(throws: CancellationError.self) { try await outer.value }

    // A newer request replaces the one in flight.
    let replaced = Task { try await client.explain(lesson(), settings: settings) }
    try await Task.sleep(for: .milliseconds(150))
    let latest = Task { try await client.explain(lesson(), settings: settings) }
    await #expect(throws: CancellationError.self) { try await replaced.value }
    try await Task.sleep(for: .milliseconds(150))
    latest.cancel()
    await #expect(throws: CancellationError.self) { try await latest.value }
    #expect(route.calls.count == 4)
    #expect(start.duration(to: .now) < .seconds(5))

    let cancelled = Task { () -> Advice in
        withUnsafeCurrentTask { $0?.cancel() }
        return try await client.explain(lesson(), settings: settings)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    #expect(route.calls.count == 4)
}

@Test @MainActor func retriesOnceOnlyAfterAShortRetryAfter() async throws {
    let (client, settings, route) = service(.http(429, failure("429"), ["Retry-After": "0"]), .http(200, envelope()))
    #expect(try await client.explain(lesson(), settings: settings).answer == "ball")
    #expect(route.calls.count == 2)
    let (busy, busySettings, busyRoute) = service(.http(503, "", ["Retry-After": "0"]))
    #expect(await outcome(busy, lesson(), busySettings) == .service)
    #expect(busyRoute.calls.count == 2)
    for headers in [["Retry-After": "30"], [:], ["Retry-After": "Wed, 21 Oct 2026 07:28:00 GMT"]] {
        let (slow, slowSettings, slowRoute) = service(.http(429, failure("429"), headers), .http(200, envelope()))
        #expect(await outcome(slow, lesson(), slowSettings) == .limit)
        #expect(slowRoute.calls.count == 1)
    }
    let (down, downSettings, downRoute) = service(.http(500, "", ["Retry-After": "0"]), .http(200, envelope()))
    #expect(await outcome(down, lesson(), downSettings) == .service)
    #expect(downRoute.calls.count == 1)
}

@Test func handoffFileIsImportedOnlyWhenPrivateAndAlwaysRemoved() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    func attempt(_ text: String = " handoff-value\n", mode: Int = 0o600, owner: uid_t = getuid(),
                 link: Bool = false, fails: Bool = false) throws -> (saved: String?, imported: Bool, left: Bool) {
        let file = folder.appendingPathComponent(UUID().uuidString)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        var path = file.path
        if link {
            path += ".link"
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: file.path)
        }
        var saved: String?
        let imported = KeyStore.importHandoff(environment: [KeyStore.handoffKey: path], owner: owner) {
            if fails { throw KeyStore.Failure(status: -1) }
            saved = $0
        }
        return (saved, imported, (try? FileManager.default.attributesOfItem(atPath: path)) != nil)
    }
    let good = try attempt()
    #expect(good.saved == "handoff-value" && good.imported && !good.left)
    for bad in [try attempt(mode: 0o644), try attempt(mode: 0o400), try attempt(owner: getuid() + 1),
                try attempt(link: true), try attempt("  \n"), try attempt(""), try attempt(fails: true),
                try attempt(String(repeating: "k", count: 9000))] {
        #expect(bad.saved == nil && !bad.imported && !bad.left)
    }
    var called = false
    #expect(!KeyStore.importHandoff(environment: [:]) { _ in called = true })
    #expect(!KeyStore.importHandoff(environment: [KeyStore.handoffKey: folder.path]) { _ in called = true })
    #expect(!KeyStore.importHandoff(environment: [KeyStore.handoffKey: folder.path + "/missing"]) { _ in called = true })
    #expect(!called && FileManager.default.fileExists(atPath: folder.path))
}

@Test func launchKeepsAHandedOverKeyAndReportsKeychainFailures() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    func handoff() throws -> [String: String] {
        try Data("handed".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return [KeyStore.handoffKey: file.path]
    }
    let denied = KeyStore.Failure(status: errSecAuthFailed, reading: true)
    var reads = 0
    // Saved: no read-back, which could prompt a second time.
    #expect(KeyStore.launch(environment: try handoff(), read: { reads += 1; return "old" }, save: { _ in })
            == .init(key: "handed", stored: true))
    // The Keychain refused it: the key still works for this session and the reason is kept.
    let refused = KeyStore.launch(environment: try handoff(), read: { reads += 1; return "old" },
                                  save: { _ in throw KeyStore.Failure(status: errSecUserCanceled) })
    #expect(refused == .init(key: "handed", stored: false, failure: .init(status: errSecUserCanceled)))
    #expect(reads == 0 && !FileManager.default.fileExists(atPath: file.path))
    #expect(refused.failure?.denied == true && refused.failure?.localizedDescription.contains("denied") == true)

    let env = [KeyStore.environmentKey: "from-env"]
    #expect(KeyStore.launch(environment: env, read: { " saved\n" }, save: { _ in }) == .init(key: "saved", stored: true))
    #expect(KeyStore.launch(environment: env, read: { nil }, save: { _ in }) == .init(key: "from-env"))
    #expect(KeyStore.launch(environment: [:], read: { nil }, save: { _ in }) == .init())
    // A denied read is not the same as having no key.
    #expect(KeyStore.launch(environment: [:], read: { throw denied }, save: { _ in }) == .init(failure: denied))
    #expect(KeyStore.launch(environment: env, read: { throw denied }, save: { _ in }) == .init(key: "from-env", failure: denied))
    #expect(!KeyStore.Failure(status: errSecDuplicateItem).denied)
    #expect(KeyStore.Failure(status: -1).localizedDescription.contains("could not save"))
    #expect(KeyStore.Failure(status: -1, reading: true).localizedDescription.contains("could not read"))
}

// Opt-in: writes and removes a dummy item under a scratch service, never the app's own item.
@Test(.enabled(if: ProcessInfo.processInfo.environment["KEYSTORE_ROUNDTRIP"] != nil))
func keychainRoundTripUnderScratchService() throws {
    let service = "local.screenassistant.reader.selftest." + UUID().uuidString
    defer { KeyStore.remove(service: service) }
    #expect(try KeyStore.read(service: service) == nil)
    try KeyStore.write("  dummy-one\n", service: service)
    #expect(try KeyStore.read(service: service) == "dummy-one")
    try KeyStore.write("dummy-two", service: service)
    #expect(try KeyStore.read(service: service) == "dummy-two")
    try KeyStore.write("  ", service: service)
    #expect(try KeyStore.read(service: service) == nil)
}
