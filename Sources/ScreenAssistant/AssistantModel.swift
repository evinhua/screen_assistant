import AppKit
import ApplicationServices
import ReadingCore
import SwiftUI

@MainActor
final class AssistantModel: ObservableObject {
    static let defaults = [
        "com.apple.Safari": "Safari", "com.google.Chrome": "Chrome",
        "org.mozilla.firefox": "Firefox", "com.microsoft.edgemac": "Edge",
        "com.brave.Browser": "Brave", "company.thebrowser.Browser": "Arc",
        "com.apple.Preview": "Preview"
    ]
    @Published var allowed = UserDefaults.standard.dictionary(forKey: "allowed") as? [String: String] ?? defaults {
        didSet { UserDefaults.standard.set(allowed, forKey: "allowed") }
    }
    enum KeySource { case none, keychain, environment }
    // Published rather than @AppStorage, which does not refresh views from inside an ObservableObject.
    private static func stored<T>(_ key: String, _ fallback: T) -> T {
        UserDefaults.standard.object(forKey: key) as? T ?? fallback
    }
    @Published var cooldown: Double = stored("cooldown", 5.0) {
        didSet { UserDefaults.standard.set(cooldown, forKey: "cooldown") }
    }
    @Published var language: String = stored("language", "English") {
        didSet { UserDefaults.standard.set(language, forKey: "language") }
    }
    @Published var endpoint: String = stored("azureEndpoint", AzureSettings.defaultEndpoint) {
        didSet { UserDefaults.standard.set(endpoint, forKey: "azureEndpoint") }
    }
    @Published var deployment: String = stored("azureDeployment", AzureSettings.defaultDeployment) {
        didSet { UserDefaults.standard.set(deployment, forKey: "azureDeployment") }
    }
    @Published var reasoningEffort: String = stored("reasoningEffort", "low") {
        didSet { UserDefaults.standard.set(reasoningEffort, forKey: "reasoningEffort") }
    }
    @Published var autoMode: String = stored("autoMode", "questions") {
        didSet { UserDefaults.standard.set(autoMode, forKey: "autoMode") }
    }
    @Published var pointerBubble: Bool = stored("pointerBubble", true) {
        didSet {
            UserDefaults.standard.set(pointerBubble, forKey: "pointerBubble")
            if !pointerBubble { hideBubble() }
        }
    }
    @Published var autoPage: Bool = stored("autoPage", true) {
        didSet { UserDefaults.standard.set(autoPage, forKey: "autoPage") }
    }
    @Published private(set) var keySource = KeySource.none
    // SwiftUI's @State needs a macro plugin the command line toolchain lacks.
    @Published var draftKey = ""
    @Published private(set) var keyMessage = ""
    // Why the Keychain could not supply or keep the key, as opposed to no key being saved.
    private var keyProblem: String?
    private var keyLoad: Task<Void, Never>?
    @Published private(set) var loadingKey = true
    @Published private(set) var bubble: BubbleContent?
    var hasKey: Bool { keySource != .none }
    var deploymentName: String {
        let name = deployment.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? AzureSettings.defaultDeployment : name
    }
    var endpointHost: String {
        let text = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(string: text.isEmpty ? AzureSettings.defaultEndpoint : text)?.host ?? "the configured endpoint"
    }
    @Published var imageMode: ImageMode = {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: "imageMode") { return ImageMode(rawValue: raw) ?? .none }
        // Without a saved choice the model gets the window itself: local OCR
        // misses input boxes, radio buttons and small text on web pages.
        guard defaults.object(forKey: "crop") != nil else { return .window }
        return defaults.bool(forKey: "crop") ? .pointer : .none
    }() {
        didSet { UserDefaults.standard.set(imageMode.rawValue, forKey: "imageMode") }
    }

    @Published private(set) var observing = false
    @Published private(set) var busy = false
    @Published private(set) var reading: Reading?
    @Published private(set) var answerError: String?
    @Published private(set) var automaticReading: Reading?
    var ready: Bool { reading?.canExplain == true }
    var canAsk: Bool { ready && (!busy || automaticReading != nil || pageRunning) }
    /// The answers for the whole visible page, requested without a click. Kept
    /// apart from hover history so it stays on screen while hovers come and go.
    @Published private(set) var pageAnswer: Advice?
    /// The last automatic request found no questions or blanks on this page.
    @Published private(set) var pageEmpty = false
    @Published private(set) var pageRunning = false
    @Published private(set) var status = "Paused"
    @Published private(set) var error: String?
    @Published private(set) var needsPermission = false
    @Published private(set) var history: [Exchange] = []
    @Published private(set) var source = ""
    @Published private(set) var windowHint = ""
    @Published private(set) var lineCount: Int?
    @Published private(set) var blankCapture = false
    @Published private(set) var chromeFallbackAvailable = false
    @Published private(set) var usedChromeText = false
    @Published private(set) var chromeTextEnabled = false
    @Published private(set) var chromeNeedsAccess = false
    @Published private(set) var pointerPosition: CGPoint?
    @Published private(set) var focusLabel = ""
    @Published var settings = false
    @Published private(set) var diagnostic = ""
    @Published var collapsed = false
    @Published var question = ""
    @Published var shortcutAvailable = false
    weak var panel: NSPanel?

    private var reader = ScreenReader()
    private let client = AzureClient()
    // Held in memory only. Reading the Keychain per request could prompt mid-hover.
    private var apiKey = ""
    private var azure: AzureSettings {
        AzureSettings(endpoint: endpoint, deployment: deployment, apiKey: apiKey, reasoningEffort: reasoningEffort)
    }
    // The newest result of any kind, shown beside the pointer while the panel is minimized.
    private var latest: Advice?
    var shownBubble: BubbleContent? {
        if let bubble, !(collapsed && bubble.thinking && latest != nil) { return bubble }
        guard collapsed, observing, pointerBubble, !overPanel else { return nil }
        if let latest { return BubbleContent(full: latest, updating: busy) }
        return busy ? BubbleContent() : nil
    }
    private var bubbleAnchor = CGPoint.zero
    private var bubbleExpiry = 0.0
    private var bubbleSource: Reading?
    private var gate = SuggestionGate()
    private var loop: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var tracker: Task<Void, Never>?
    private var target: WindowTarget?
    private var activatedApp: NSRunningApplication?
    private var skipped: Reading?
    private var currentPage: Reading?
    private var pointer: CGPoint?
    private var settledPointer: CGPoint?
    private var lastMove = 0.0
    private var captureFailures = 0
    private struct PageRun {
        /// What the page looked like when it last changed, and when that was.
        var candidate: Reading?
        var since = 0.0
        /// Question and blank lines of the last answered capture; nil before the first.
        var covered: Set<String>?
        var frame: Reading?
    }
    private var pageRun = PageRun()
    private var pacer = PagePacer()
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init() {
        // After a rebuild the ad-hoc signature changes and macOS asks before the
        // Keychain item can be used. Keep that wait off the main thread so the
        // panel and the launch receipt do not depend on it.
        keyLoad = Task { [weak self] in
            let found = await Task.detached { KeyStore.launch() }.value
            self?.loaded(found)
        }
    }

    /// Returns once the launch-time Keychain access has finished.
    func keyLoaded() async { await keyLoad?.value }

    private func loaded(_ found: KeyStore.Launch) {
        loadingKey = false
        // A key saved or removed in Settings meanwhile is newer than what launch found.
        guard keyLoad != nil else { return }
        keyLoad = nil
        apiKey = found.key ?? ""
        keySource = apiKey.isEmpty ? .none : found.stored ? .keychain : .environment
        keyProblem = found.failure.map {
            let text = $0.localizedDescription
            return apiKey.isEmpty ? text : text + " The key from the launcher or environment is used for this session only."
        }
        keyMessage = keyProblem ?? ""
    }

    private func useKey(_ key: String?, stored: Bool) {
        keyLoad = nil
        loadingKey = false
        apiKey = key ?? ""
        keySource = apiKey.isEmpty ? .none : stored ? .keychain : .environment
        keyProblem = nil
    }

    func saveKey() { saveKey(draftKey) }

    func saveKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try KeyStore.save(trimmed)
            // Kept in memory: reading it back could raise another Keychain prompt.
            useKey(trimmed, stored: true)
            keyMessage = ""
            draftKey = ""
        } catch {
            keyMessage = (error as? KeyStore.Failure)?.localizedDescription ?? "The Keychain could not save the key."
        }
    }

    func clearKey() {
        KeyStore.delete()
        draftKey = ""
        keyMessage = ""
        // Only a directly run binary inherits a key. The launcher strips it.
        useKey(KeyStore.inherited, stored: false)
    }

    private func showBubble(_ content: BubbleContent, for reading: Reading, at anchor: CGPoint, lasting seconds: Double) {
        bubbleAnchor = anchor
        bubbleSource = reading.comparisonCopy
        bubbleExpiry = now + seconds
        bubble = content
    }

    private func hideBubble() {
        bubbleSource = nil
        if bubble != nil { bubble = nil }
    }

    private func bubbleFits(_ anchor: CGPoint, within distance: CGFloat = 40) -> Bool {
        let mouse = Self.mousePosition
        return pointerBubble && observing && !overPanel && hypot(mouse.x - anchor.x, mouse.y - anchor.y) <= distance
    }

    /// Whether the last settled sample is still on the item a request was made for.
    private func stillOn(_ item: Reading) -> Bool {
        guard let reading else { return false }
        return reading.hasTarget ? reading.sameItem(as: item) : !item.hasTarget
    }

    func toggle() {
        if observing { pause() } else { start() }
    }

    func setChromeText(_ enabled: Bool) {
        chromeTextEnabled = enabled
        chromeNeedsAccess = enabled && !AXIsProcessTrusted()
        if chromeNeedsAccess {
            // Value of kAXTrustedCheckOptionPrompt, imported as a mutable global by Swift.
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func reportFailure(_ title: String, _ message: String) {
        status = title
        error = message
        if collapsed { collapsed = false }
    }

    func start() {
        guard !observing else { return }
        if settings { closeSettings() }
        error = nil
        needsPermission = false
        guard !loadingKey else {
            status = "Waiting for the Keychain…"
            return
        }
        guard hasKey else {
            reportFailure(keyProblem == nil ? "API key missing" : "Keychain access failed",
                          keyProblem ?? ClientError.missingKey.localizedDescription)
            return
        }
        guard !allowed.isEmpty else {
            reportFailure("No apps selected", "Choose at least one app in Settings.")
            return
        }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            needsPermission = true
            reportFailure("Screen access needed", "macOS has not granted this copy screen access. Enable Screen Assistant in Screen Recording, then quit and reopen the app.")
            return
        }
        observing = true
        status = "Looking for a page"
        lastMove = now
        activatedApp = NSWorkspace.shared.frontmostApplication
        tracker = Task { [weak self] in
            while !Task.isCancelled {
                self?.trackPointer()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        startSampling()
    }

    private func startSampling() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                let start = ContinuousClock.now
                await self?.sample()
                try? await Task.sleep(until: start.advanced(by: .seconds(1)), clock: .continuous)
            }
        }
    }

    func pause() {
        observing = false
        answerError = nil
        loop?.cancel()
        tracker?.cancel()
        loop = nil
        tracker = nil
        activatedApp = nil
        windowHint = ""
        clearWindow()
        status = "Paused"
    }

    func configure() {
        pause()
        diagnostic = ""
        error = nil
        needsPermission = false
        keyMessage = keyProblem ?? ""
        settings = true
    }

    func closeSettings() {
        pause()
        draftKey = ""
        keyMessage = ""
        diagnostic = ""
        settings = false
    }

    func testConnection() {
        guard settings, !observing, !busy else { return }
        guard hasKey else {
            diagnostic = loadingKey ? "Waiting for the Keychain…" : keyProblem ?? ClientError.missingKey.localizedDescription
            return
        }
        busy = true
        diagnostic = "Contacting \(endpointHost)…"
        let name = deploymentName
        let sample = Reading(app: "Sample", lines: [
            Passage("A lunar eclipse occurs when Earth passes between the Sun and Moon.", .zero)
        ], pointer: nil)
        let lesson = LessonRequest(reading: sample, question: "Explain this in one sentence.",
                                   history: [], language: language)
        request = Task {
            defer { if !Task.isCancelled { busy = false } }
            do {
                let answer = try await client.explain(lesson, settings: azure)
                guard !Task.isCancelled else { return }
                diagnostic = "\(name) replied. " + answer.summary
            } catch {
                guard !Task.isCancelled else { return }
                diagnostic = (error as? ClientError)?.localizedDescription ?? "The request did not complete."
            }
        }
    }

    private func clearPage() {
        request?.cancel()
        request = nil
        client.cancel()
        hideBubble()
        busy = false
        history = []
        reading = nil
        settledPointer = nil
        automaticReading = nil
        pageRunning = false
        pageAnswer = nil
        latest = nil
        pageEmpty = false
        pageRun = PageRun()
        skipped = nil
        focusLabel = ""
        currentPage = nil
        question = ""
        gate.resetPage()
    }

    private func clearWindow() {
        clearPage()
        lineCount = nil
        blankCapture = false
        chromeFallbackAvailable = false
        usedChromeText = false
        captureFailures = 0
        pointer = nil
        pointerPosition = nil
        target = nil
        reader = ScreenReader()
        source = ""
    }

    func appChanged(to app: NSRunningApplication?) {
        guard observing, app?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        activatedApp = app
        if target != nil, target?.pid != app?.processIdentifier { clearWindow() }
        status = "Checking active window…"
        startSampling()
    }

    private enum Detection {
        case found(WindowTarget, String)
        case waiting(String, String)
    }

    private func detectWindow() async -> Detection {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let active = NSWorkspace.shared.frontmostApplication
        let activeName = active?.localizedName ?? "Unknown app"
        guard let window = WindowTarget.frontWindow(excluding: ownPID) else {
            guard let active, active.processIdentifier != ownPID,
                  let bundle = active.bundleIdentifier, allowed[bundle] != nil else {
                return .waiting("No allowed window", "macOS reports \(activeName) in front. Click inside an allowed browser window.")
            }
            do {
                let pid = active.processIdentifier
                guard let only = try await WindowTarget.shareableWindow(for: pid),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                    return .waiting("Window unclear", "Keep one \(activeName) window visible and click inside it. Minimize any other \(activeName) windows.")
                }
                return .found(only, activeName)
            } catch {
                return .waiting("Window access failed", "Check Screen Recording access for Screen Assistant, then quit and reopen it.")
            }
        }
        let last = activatedApp?.isTerminated == false ? activatedApp : nil
        let owner = [active, last].compactMap { $0 }.first { $0.processIdentifier == window.pid }
            ?? NSRunningApplication(processIdentifier: window.pid)
        guard let owner, let bundle = owner.bundleIdentifier ?? owner.bundleURL.flatMap({ Bundle(url: $0)?.bundleIdentifier }) else {
            return .waiting("Unknown window owner", "macOS could not identify the front window. Click inside Chrome to activate it.")
        }
        let name = owner.localizedName ?? bundle
        guard allowed[bundle] != nil else {
            return .waiting("\(name) is excluded", "The front window belongs to \(name) (\(bundle)). Switch to Chrome or enable this app in Settings.")
        }
        let point = overPanel ? (settledPointer ?? pointer) : Self.mousePosition
        guard window.isForeground(workspacePID: active?.processIdentifier, assistantPID: ownPID,
                                  activatedPID: last?.processIdentifier, pointer: point) else {
            return .waiting("Click inside \(name)", "The front window belongs to \(name). macOS reports \(activeName) as active. Click in the page and move the pointer over some text.")
        }
        return .found(window, name)
    }

    private func stillActive(_ expected: WindowTarget) async -> Bool {
        guard case let .found(window, _) = await detectWindow() else { return false }
        return !Task.isCancelled && observing && target == expected && window == expected
    }

    private static var mousePosition: CGPoint {
        let point = NSEvent.mouseLocation
        // AppKit uses the bottom-left of the primary screen, Core Graphics the top-left.
        return CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
    }

    private var overPanel: Bool {
        guard let panel, panel.isVisible else { return false }
        return panel.frame.contains(NSEvent.mouseLocation)
    }

    private func trackPointer() {
        if bubble != nil, now > bubbleExpiry || !bubbleFits(bubbleAnchor) { hideBubble() }
        guard let target else { return }
        if overPanel {
            if let p = reading?.pointer {
                let local = CGPoint(x: floor(p.x * target.bounds.width), y: floor(p.y * target.bounds.height))
                if pointerPosition != local { pointerPosition = local }
            }
            return
        }
        let point = Self.mousePosition
        let local = target.bounds.contains(point)
            ? CGPoint(x: floor(point.x - target.bounds.minX), y: floor(point.y - target.bounds.minY)) : nil
        if pointerPosition != local { pointerPosition = local }
        if let old = pointer, hypot(old.x - point.x, old.y - point.y) < 5 { return }
        pointer = point
        lastMove = now
    }

    private func sample() async {
        let window: WindowTarget
        let name: String
        let detection = await detectWindow()
        guard !Task.isCancelled, observing else { return }
        switch detection {
        case let .waiting(reason, hint):
            if target != nil { clearWindow() }
            status = reason
            windowHint = hint
            return
        case let .found(found, owner):
            window = found
            name = owner
            windowHint = ""
        }
        if target?.id != window.id || target?.pid != window.pid {
            clearWindow()
            source = name
            status = "Reading window…"
        }
        target = window
        trackPointer()
        do {
            let location = overPanel ? settledPointer : pointer
            let sampled = try await reader.sample(window, app: source, mouse: location, imageMode: imageMode,
                                                  useChromeText: chromeTextEnabled)
            guard !Task.isCancelled, target == window, await stillActive(window) else { return }
            guard let fresh = sampled else {
                clearPage()
                lineCount = nil
                status = "Window unavailable"
                return
            }
            lineCount = fresh.lines.count
            blankCapture = fresh.looksBlank
            chromeFallbackAvailable = fresh.chromeFallbackAvailable
            usedChromeText = fresh.usedChromeText
            if chromeFallbackAvailable && chromeTextEnabled { chromeNeedsAccess = !AXIsProcessTrusted() }
            captureFailures = 0
            if let currentPage, !fresh.samePage(as: currentPage) {
                clearPage()
            }
            if currentPage == nil { currentPage = fresh.comparisonCopy }
            // Page text is useful even on the first frame, before a deliberate
            // hover. Never send an image from a moving or obsolete pointer.
            if reading == nil {
                let page = fresh.pageOnly
                if page.canExplain {
                    reading = page
                    status = page.excerpt.isEmpty ? "Page image ready" : "Page text ready"
                }
            }
            // A hover that is due goes first. The page is judged without the
            // pointer and what only a magnified pass around it found.
            answerHoverIfDue(fresh, at: location)
            answerPageIfDue(fresh.pageOnly, in: window)
        } catch {
            guard !Task.isCancelled, target == window else { return }
            captureFailures += 1
            needsPermission = !CGPreflightScreenCaptureAccess()
            if !needsPermission && captureFailures < 3 {
                clearPage()
                status = "Retrying capture…"
                return
            }
            pause()
            reportFailure(needsPermission ? "Screen access needed" : "Capture failed",
                needsPermission ? "Enable Screen Recording, then reopen the app." :
                "Unable to read this window. Bring a readable page forward and try again.")
        }
    }

    private func answerHoverIfDue(_ fresh: Reading, at location: CGPoint?) {
        // Preserve the last deliberate hover while the user reaches for the panel.
        if overPanel { return }
        guard location == pointer, now - lastMove >= 0.35 else {
        status = "Tracking pointer"
        return
        }
        if let pending = automaticReading, !pending.sameItem(as: fresh) {
            cancelAutomatic()
        }
        reading = fresh
        settledPointer = location
        focusLabel = fresh.targetLabel
        // Scrolling changes what is under a pointer that has not moved. On an
        // unchanged line, allow a small drift onto a neighbouring word.
        if let shown = bubbleSource, !shown.sameItem(as: fresh),
           shown.focus != fresh.focus || location.map({ hypot($0.x - bubbleAnchor.x, $0.y - bubbleAnchor.y) > 10 }) != false {
            hideBubble()
        }
        let wanted = autoMode == "everything" || [.blank, .question, .choice].contains(fresh.pointerKind)
        guard wanted || !fresh.hasTarget else {
            status = "Hover a question or blank, or click Explain"
            return
        }
        let eligible = gate.observe(fresh, now: now, cooldown: cooldown)
        switch gate.state {
        case .noTarget:
            if fresh.looksBlank { status = "Capture looks blank" }
            else if fresh.pointer == nil { status = "Point inside the window" }
            else if fresh.lines.isEmpty { status = "No text detected" }
            else { status = "No text under pointer" }
        case .settling: status = "Hold pointer still…"
        case .waiting(let seconds): status = "Next answer in \(seconds)s"
        case .seen: status = skipped?.sameItem(as: fresh) == true ? "No answer here" : "Already answered"
        case .ready: status = "Ready to answer"
        }
        if eligible, !busy, answerError == nil, !overPanel, question.isEmpty, now - lastMove >= 2 {
            submit("", automatic: true)
        }
    }

    private func cancelAutomatic() {
        guard let pending = automaticReading else { return }
        request?.cancel()
        client.cancel()
        gate.discardUnanswered(pending)
        hideBubble()
        automaticReading = nil
        busy = false
    }

    /// When the user last did something, from the system's event counters. No
    /// event is read and no permission is needed.
    private func lastInput(_ kinds: [CGEventType]) -> Double {
        now - (kinds.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity)
    }

    /// Without a click: one request for every question and blank on a page that
    /// has stopped changing, repeated only when something unanswered scrolls in.
    /// It does not wait for the pointer, and never carries a crop or a ring.
    /// `fresh` is the page-only copy of a sample.
    private func answerPageIfDue(_ fresh: Reading, in window: WindowTarget) {
        guard autoPage, !fresh.usedChromeText, !fresh.looksBlank else {
            pageRun.candidate = nil
            return
        }
        let still = pageRun.candidate?.sameFrame(as: fresh) == true
        let steady = still || pageRun.candidate.map {
            !fresh.excerpt.isEmpty && $0.excerpt == fresh.excerpt
                || !fresh.exerciseKeys.isEmpty && $0.exerciseKeys == fresh.exerciseKeys
        } == true
        guard steady else {
            pageRun.candidate = fresh.comparisonCopy
            pageRun.since = now
            return
        }
        guard now - pageRun.since >= 2, !busy, answerError == nil, !overPanel else { return }
        let detected = fresh.hasNewExercises(since: pageRun.covered ?? [])
        var acts: [CGEventType] = [.scrollWheel, .keyDown, .leftMouseDown]
        if pageRun.covered != nil, !detected {
            // OCR sees nothing unanswered, but input boxes and radio buttons are
            // not text: a picture that changed after the user scrolled, typed or
            // clicked, and then held still, is worth another look. A playing
            // video never holds still, and a carousel is not the user.
            guard imageMode == .window, still, pageRun.frame?.sameFrame(as: fresh) == false else { return }
        } else {
            acts += [.mouseMoved, .leftMouseDragged]
        }
        // At most one per interval and eight in two minutes, none while nobody
        // is there, and fewer while the replies find nothing to answer.
        guard pacer.allows(now: now, cooldown: cooldown, detected: detected, input: lastInput(acts)) else { return }
        let page = fresh
        guard page.canExplain else { return }
        busy = true
        pageRunning = true
        pacer.didStart(now: now)
        status = "Answering this page…"
        let lesson = LessonRequest(reading: page, question: LessonRequest.autoPage, history: [], language: language)
        request = Task {
            defer {
                if !Task.isCancelled {
                    busy = false
                    pageRunning = false
                }
            }
            do {
                guard await stillActive(window) else { return }
                let answer = try await client.explain(lesson, settings: azure)
                guard !Task.isCancelled, await stillActive(window) else { return }
                pacer.didFinish(empty: !answer.shouldDisplay)
                pageRun.covered = page.exerciseKeys
                pageRun.frame = page.comparisonCopy
                pageAnswer = answer.shouldDisplay ? answer : nil
                if answer.shouldDisplay { latest = answer }
                pageEmpty = !answer.shouldDisplay
                status = answer.shouldDisplay ? "Page answers ready" : "No questions on this page"
            } catch {
                guard !Task.isCancelled else { return }
                answerError = (error as? ClientError)?.localizedDescription ?? "The request to Azure OpenAI did not complete."
                if collapsed { collapsed = false }
            }
        }
    }

    /// A pointer move never stops a page request. A manual request does.
    private func cancelPageRun() {
        guard pageRunning else { return }
        request?.cancel()
        client.cancel()
        pageRunning = false
        busy = false
    }

    func ask() {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canAsk else { return }
        submit(text)
        question = ""
    }

    /// Answers or explains the item under the pointer, whatever the automatic mode.
    func explainNow() { submit("") }

    func submit(_ text: String, automatic: Bool = false) {
        guard observing, canAsk, let reading, let target else { return }
        if !automatic {
            cancelAutomatic()
            cancelPageRun()
            pacer.userAsked()
        }
        guard !busy else { return }
        answerError = nil
        busy = true
        automaticReading = automatic ? reading : nil
        skipped = nil
        hideBubble()
        let pageTitle = [LessonRequest.answerPage: "Answer questions", LessonRequest.fillBlanks: "Fill blanks"][text]
        // Only a result about the hovered item belongs beside the pointer.
        let anchor = text.isEmpty ? settledPointer : nil
        if automatic, let anchor, bubbleFits(anchor) {
            showBubble(BubbleContent(), for: reading, at: anchor, lasting: 75)
        }
        let lesson = LessonRequest(reading: reading, question: text, history: history, language: language)
        request = Task {
            defer {
                if !Task.isCancelled {
                    busy = false
                    automaticReading = nil
                    if bubble?.thinking == true { hideBubble() }
                }
            }
            do {
                guard await stillActive(target) else {
                    if !Task.isCancelled { status = "Window changed. Try again." }
                    return
                }
                gate.didStart(reading, now: now)
                let answer = try await client.explain(lesson, settings: azure)
                guard !Task.isCancelled, await stillActive(target) else { return }
                if answer.shouldDisplay {
                    let item = Exchange(question: pageTitle ?? text, answer: answer,
                                        target: pageTitle == nil ? reading.targetLabel : "")
                    history = Array((history + [item]).suffix(6))
                    latest = answer
                    status = "Answer ready"
                    // 40 pt spans two lines of text. An automatic answer belongs to a
                    // pointer that stayed put; a manual one allows the trip to the
                    // panel and back, and the next settled sample checks the line.
                    if let anchor, bubbleFits(anchor, within: automatic ? 12 : 40), stillOn(reading),
                       let content = BubbleContent(answer) {
                        showBubble(content, for: reading, at: anchor, lasting: 12)
                    }
                } else {
                    skipped = reading.comparisonCopy
                    status = "No answer here"
                    // Declining a hover is an expected outcome, not a failure that
                    // should pause automatic answers.
                    if !automatic, !text.isEmpty {
                        answerError = "\(deploymentName) returned no answer. Check the recognized text and ask about a specific question."
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                // A failed model request should not erase working local OCR.
                // Stop automatic requests until a manual retry or restart.
                answerError = (error as? ClientError)?.localizedDescription ?? "The request to Azure OpenAI did not complete."
                if collapsed { collapsed = false }
            }
        }
    }
}
