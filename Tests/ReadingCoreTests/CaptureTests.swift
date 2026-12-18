import CoreGraphics
import Foundation
import CoreText
import CoreVideo
import ImageIO
import Testing
@testable import ReadingCore

@Test func normalizeAcrossDisplays() {
    let window = WindowTarget(id: 1, pid: 10, bounds: CGRect(x: -1600, y: -100, width: 1200, height: 800))
    #expect(window.normalize(CGPoint(x: -1000, y: 100)) == CGPoint(x: 0.5, y: 0.25))
    #expect(window.normalize(CGPoint(x: 100, y: 100)) == nil)
}

@Test func chromeDisplayCaptureIsLocalToOneDisplay() {
    let display = CGRect(x: -1600, y: -100, width: 1600, height: 1000)
    let window = CGRect(x: -1500, y: -20, width: 1300, height: 800)
    #expect(ScreenReader.displayRegion(window: window, display: display) ==
            CGRect(x: 100, y: 80, width: 1300, height: 800))
    #expect(ScreenReader.displayRegion(window: window.offsetBy(dx: 300, dy: 0), display: display) == nil)
    #expect(ScreenReader.displayRegion(window: .zero, display: display) == nil)
}

@Test func chromeStaticTextChecksFocusAndCharacterOffsets() {
    let frame = CGRect(x: -1200, y: 100, width: 900, height: 600)
    #expect(ChromeText.matches(frame.offsetBy(dx: 1, dy: 0), frame))
    #expect(!ChromeText.matches(frame.offsetBy(dx: 30, dy: 0), frame))
    for field in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWindow"] {
        #expect(!ChromeText.allowsAncestor(field))
    }
    #expect(ChromeText.allowsAncestor("AXWebArea"))
    let text = "🌍 Our planets"
    #expect(ChromeText.word(in: text, offset: 7) == "planets")
    #expect(ChromeText.word(in: text, offset: 6) == nil)
    #expect(ChromeText.word(in: text, offset: -1) == nil)
    #expect(ChromeText.word(in: text, offset: text.utf16.count) == nil)
}

@Test func chromeFallbackIsOptInAndPreservesOtherReaders() throws {
    let cursor = CGPoint(x: 0.45, y: 0.5)
    let hit = Passage("Learning about planets", CGRect(x: 0.2, y: 0.4, width: 0.6, height: 0.2))
    let empty = Reading(app: "Chrome", lines: [], pointer: cursor, image: Data([1, 2]))
    let preview = Reading(app: "Preview", lines: [], pointer: cursor)
    let ordinary = Reading(app: "Chrome", lines: [hit], pointer: cursor)
    let outside = Reading(app: "Chrome", lines: [], pointer: nil)
    for (sample, chrome, enabled) in [(empty, true, false), (preview, false, true),
                                      (ordinary, true, true), (outside, true, true)] {
        let result = ScreenReader.withChromeText(sample, chrome: chrome, enabled: enabled) {
            Issue.record("Unexpected Accessibility lookup")
            return hit
        }
        #expect(!result.usedChromeText)
        #expect(result.image == sample.image)
        #expect(result.focus == sample.focus)
    }
    let fallback = ScreenReader.withChromeText(empty, chrome: true, enabled: true) { hit }
    #expect(fallback.usedChromeText)
    #expect(fallback.focus == hit.text)
    #expect(fallback.image == nil)
    let request = LessonRequest(reading: fallback, question: "", history: [], language: "English")
    #expect(try request.payload().contains("pointerOnly"))
    let miss = ScreenReader.withChromeText(empty, chrome: true, enabled: true) { Passage("Outside", .zero) }
    #expect(miss.lines.isEmpty)
    #expect(miss.image == empty.image)
}

private func frame(text: String) throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: 1200, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 600))
    let line = NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 54, nil),
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
    ])
    ctx.textPosition = CGPoint(x: 60, y: 460)
    CTLineDraw(CTLineCreateWithAttributedString(line), ctx)
    return try #require(ctx.makeImage())
}

// 1200 × 600 pixels of a 600 × 300 point window: a Retina capture.
private let browserWindow = WindowTarget(id: 14, pid: 21, bounds: CGRect(x: 0, y: 0, width: 600, height: 300))

@Test func alternateRecognitionRecoversAnEmptyFirstPass() async throws {
    let image = try frame(text: "Learning about planets")
    let scan = try await ScreenReader().analyze(image, window: browserWindow, app: "Chrome",
        pointer: CGPoint(x: 0.5, y: 0.2), imageMode: .none, now: 0) { bitmap, pass in
        if pass == .page { return [] }
        #expect(pass == .alternate)
        #expect(bitmap.width == 1200 && bitmap.height == 600)
        #expect(bitmap.alphaInfo == .noneSkipLast)
        return [Passage("Learning about planets", CGRect(x: 0.05, y: 0.15, width: 0.6, height: 0.1))]
    }
    #expect(scan.focus == "Learning about planets")
    #expect(scan.image == nil)
    #expect(!scan.looksBlank)
}

@Test func zoomRecognitionMapsClippedWordBackToWindow() async throws {
    let image = try frame(text: "Learning about planets")
    let reader = ScreenReader()
    let point = CGPoint(x: 0.1, y: 0.2)
    let scan = try await reader.analyze(image, window: browserWindow, app: "Chrome",
        pointer: point, imageMode: .none, now: 0) { bitmap, pass in
        guard pass == .zoom else { return [] }
        // Center (120, 120), clipped to x 0...480 and y 0...360, then doubled.
        #expect(bitmap.width == 960 && bitmap.height == 720)
        let box = CGRect(x: 0.20, y: 0.30, width: 0.10, height: 0.08)
        return [Passage("Learning", box, words: [.init(text: "Learning", rect: box)])]
    }
    #expect(scan.word == "Learning")
    #expect(scan.image == nil)
    #expect(scan.lines.first?.words.first?.rect.contains(point) == true)
    let cached = try await reader.analyze(image, window: browserWindow, app: "Chrome",
        pointer: point, imageMode: .none, now: 1) { _, _ in
        Issue.record("Unchanged hover repeated OCR too soon")
        return []
    }
    #expect(cached.word == scan.word)
    let moved = try await reader.analyze(image, window: browserWindow, app: "Chrome",
        pointer: CGPoint(x: 0.8, y: 0.7), imageMode: .none, now: 2) { _, pass in
        #expect(pass == .zoom)
        return []
    }
    #expect(moved.lines.isEmpty)
    #expect(!moved.looksBlank)
    let retried = try await reader.analyze(image, window: browserWindow, app: "Chrome",
        pointer: point, imageMode: .none, now: 3) { _, pass in
        #expect(pass == .page)
        return [Passage("Recovered", CGRect(x: 0, y: 0.1, width: 0.3, height: 0.2))]
    }
    #expect(retried.focus == "Recovered")
}

@Test func emptyCaptureIsDistinguishedFromEmptyOCR() async throws {
    let blank = try frame(text: "")
    let result = try await ScreenReader().analyze(blank, window: browserWindow, app: "Chrome",
        pointer: CGPoint(x: 0.5, y: 0.5), imageMode: .window, now: 0) { _, _ in [] }
    #expect(result.looksBlank)
    #expect(!result.canExplain)
    #expect(result.image == nil)
}

@Test func compareFramesAndClipCrop() throws {
    let image = try frame(text: "Learning about planets")
    let a = try #require(Fingerprint(image))
    #expect(a.matches(Fingerprint(image)))
    #expect(!a.matches(Fingerprint(try frame(text: "New research on oceans"))))
    #expect(ScreenReader.cropBounds(image, at: .zero) == CGRect(x: 0, y: 0, width: 360, height: 240))
    // The same 360 × 240 points on a standard display.
    #expect(ScreenReader.cropBounds(image, at: CGPoint(x: 0.5, y: 0.5), scale: 1) == CGRect(x: 420, y: 180, width: 360, height: 240))
    #expect(ScreenReader.cropBounds(image, at: CGPoint(x: 0.5, y: 0.5)) == CGRect(x: 240, y: 60, width: 720, height: 480))
}

private func decode(_ picture: EncodedImage?) throws -> CGImage {
    let bytes = try #require(picture).data
    let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
    let part = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
    let ctx = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let data = try #require(ctx.data)
    return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 4))
}

private func blankFrame(_ width: Int, _ height: Int) throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setFillColor(CGColor(gray: 0.2, alpha: 1))
    ctx.fill(CGRect(x: width / 10, y: height / 10, width: width / 3, height: height / 20))
    return try #require(ctx.makeImage())
}

@Test func captureUsesTheDisplaysOwnScale() {
    // Near full-screen Chrome on a 1728 × 1117 point Retina display: exactly 2×, not 1.85×.
    #expect(ScreenReader.captureScale(window: CGSize(width: 1728, height: 1085), displayScale: 2) == 2)
    #expect(ScreenReader.captureScale(window: CGSize(width: 900, height: 700), displayScale: 2) == 2)
    #expect(ScreenReader.captureScale(window: CGSize(width: 1920, height: 1080), displayScale: 1) == 1)
    #expect(ScreenReader.captureScale(window: CGSize(width: 300, height: 200), displayScale: 1) == 1)
    #expect(ScreenReader.captureScale(window: CGSize(width: 2560, height: 1440), displayScale: 2) == 2)
    // Only a window beyond the pixel cap is reduced, to exactly the cap.
    let huge = ScreenReader.captureScale(window: CGSize(width: 3008, height: 1692), displayScale: 2)
    #expect(huge < 2 && abs(huge * 3008 - ScreenReader.pixelCap) < 0.001)
    #expect(ScreenReader.captureScale(window: CGSize(width: 1000, height: 6000), displayScale: 1) * 6000 == ScreenReader.pixelCap)
    for odd in [0, -1, CGFloat.nan, .infinity] {
        #expect(ScreenReader.captureScale(window: CGSize(width: 800, height: 600), displayScale: odd) == 1)
    }
    #expect(ScreenReader.captureScale(window: .zero, displayScale: 2) == 2)
}

@Test func sentFramesAreReducedAndKeepTheRingInPlace() throws {
    #expect(ScreenReader.sendSize(width: 3456, height: 2234) == (2048, 1324))
    #expect(ScreenReader.sendSize(width: 2234, height: 3456) == (1324, 2048))
    #expect(ScreenReader.sendSize(width: 1200, height: 600) == (1200, 600))
    #expect(ScreenReader.sendSize(width: 5120, height: 1, maxSide: 512) == (512, 1))
    // A full Retina window: JPEG, long side 2048, aspect kept, ring at the same normalized point.
    let window = try blankFrame(3456, 2234)
    let point = CGPoint(x: 0.75, y: 0.25)
    let sent = try #require(ScreenReader.encodeForSending(window, ring: point))
    #expect(sent.mimeType == "image/jpeg" && sent.dataURL.hasPrefix("data:image/jpeg;base64,/9j/"))
    #expect(sent.data.count < 1_000_000)
    let picture = try decode(sent)
    #expect(picture.width == 2048 && picture.height == 1324)
    #expect(abs(Double(picture.width) / Double(picture.height) - 3456.0 / 2234.0) < 0.002)
    // Center (1536, 331), radius 19: pink on the ring, page colour inside and far away.
    for (x, y) in [(1536 + 19, 331), (1536 - 19, 331), (1536, 331 + 19), (1536, 331 - 19)] {
        let edge = try pixel(picture, x, y)
        #expect(edge[0] > 180 && Int(edge[0]) - Int(edge[1]) > 90 && edge[2] > edge[1], "\(x),\(y) \(edge)")
    }
    #expect(try pixel(picture, 1536, 331)[1] > 230)
    #expect(try pixel(picture, 1536, 993)[1] > 230)
    // Without a pointer nothing is drawn.
    let plain = try decode(ScreenReader.encodeForSending(window))
    #expect(plain.width == 2048 && plain.height == 1324)
    #expect(try pixel(plain, 1536 + 19, 331)[1] > 230)
    // A small frame stays lossless and is never enlarged.
    let small = try #require(ScreenReader.encodeForSending(try blankFrame(800, 500), ring: point))
    #expect(small.mimeType == "image/png" && small.dataURL.hasPrefix("data:image/png;base64,iVBOR"))
    #expect(try decode(small).width == 800)
    #expect(try decode(ScreenReader.encodeForSending(window, maxSide: 512)).width == 512)
}

@Test func wholeWindowFrameServesPageRequestsWithoutAPointer() async throws {
    let image = try frame(text: "1. Which planet has rings?")
    let question = Passage("1. Which planet has rings?", CGRect(x: 0.05, y: 0.15, width: 0.6, height: 0.1))
    func scan(_ mode: ImageMode, _ pointer: CGPoint?) async throws -> Reading {
        try await ScreenReader().analyze(image, window: browserWindow, app: "Chrome", pointer: pointer,
                                         imageMode: mode, now: 0) { _, pass in pass == .page ? [question] : [] }
    }
    func context(_ reading: Reading, _ question: String = LessonRequest.autoPage) throws -> [String: Any] {
        let raw = try LessonRequest(reading: reading, question: question, history: [], language: "English").payload()
        return try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }
    // No pointer: the frame is kept for the page, without a ring and without a target.
    let page = try await scan(.window, nil)
    #expect(page.includesImage && page.canExplain && !page.hasTarget && !page.imageHasPointerRing)
    #expect(page.targetLabel.isEmpty && page.pointerKind == .none)
    let sent = try #require(page.image)
    #expect(sent.mimeType == "image/png")
    let picture = try decode(sent)
    #expect(picture.width == 1200 && picture.height == 600)
    #expect(try pixel(picture, 919, 150)[1] > 230)
    var json = try context(page)
    #expect(json["task"] as? String == "autoPage")
    #expect(json["imageScope"] as? String == "window" && json["imageHasPointerRing"] as? Bool == false)
    #expect(json["windowPointer"] == nil && json["cropPointer"] == nil)
    // A hover keeps the ring; its page-only copy keeps the frame and loses the ring.
    let hover = try await scan(.window, CGPoint(x: 0.75, y: 0.25))
    #expect(hover.hasTarget && hover.imageHasPointerRing)
    json = try context(hover, "")
    #expect(json["imageScope"] as? String == "window" && json["imageHasPointerRing"] as? Bool == true)
    let edge = try pixel(try decode(hover.image), 919, 150)
    #expect(edge[0] > 200 && edge[1] < 80)
    let copy = hover.pageOnly
    #expect(copy.includesImage && !copy.hasTarget && !copy.imageHasPointerRing && copy.pointer == nil)
    #expect(try pixel(try decode(copy.image), 919, 150)[1] > 230)
    #expect(copy.sameFrame(as: page) && copy.samePage(as: hover))
    #expect(copy.comparisonCopy.image == nil && !copy.comparisonCopy.includesImage)
    #expect(copy.comparisonCopy.sameFrame(as: page))
    // A crop belongs to a pointer: none without one, and a page-only copy drops it.
    let none = try await scan(.pointer, nil)
    #expect(!none.includesImage && none.image == nil)
    #expect(try context(none)["imageScope"] == nil && (try context(none)["imageHasPointerRing"]) == nil)
    let cropped = try await scan(.pointer, CGPoint(x: 0.5, y: 0.5))
    #expect(cropped.image?.mimeType == "image/png" && !cropped.imageHasPointerRing)
    #expect(try context(cropped, "")["imageScope"] as? String == "pointerCrop")
    #expect(try context(cropped, "")["imageHasPointerRing"] as? Bool == false)
    #expect(!cropped.pageOnly.includesImage && cropped.pageOnly.image == nil)
    #expect(try await !scan(.none, nil).includesImage)
    // Frames are compared by their pixels, with or without text.
    let other = try frame(text: "New research on oceans")
    let changed = ScreenReader.reading(other, app: "Chrome", lines: [], pointer: nil, imageMode: .window,
                                       fingerprint: Fingerprint(other))
    #expect(!changed.sameFrame(as: page) && !page.sameFrame(as: changed))
    #expect(!Reading(app: "Chrome", lines: [], pointer: nil).sameFrame(as: page))
    #expect(!page.sameFrame(as: Reading(app: "Chrome", lines: [], pointer: nil)))
}

@Test func standardDisplayKeepsCropAndZoomAreaInPoints() async throws {
    let image = try frame(text: "Learning about planets")
    // 1200 × 600 pixels of a 1200 × 600 point window: one pixel per point.
    let window = WindowTarget(id: 15, pid: 21, bounds: CGRect(x: 0, y: 0, width: 1200, height: 600))
    let scan = try await ScreenReader().analyze(image, window: window, app: "Chrome",
        pointer: CGPoint(x: 0.5, y: 0.5), imageMode: .pointer, now: 0) { bitmap, pass in
        // 360 × 240 points around the pointer, enlarged four times as before.
        if pass == .zoom { #expect(bitmap.width == 1440 && bitmap.height == 960) }
        return []
    }
    let crop = try decode(scan.image)
    #expect(crop.width == 720 && crop.height == 480)
    #expect(scan.cropPointer == CGPoint(x: 0.5, y: 0.5))
}

@Test func imageSharingModesAndMarkerPosition() throws {
    let image = try frame(text: "A page title")
    let point = CGPoint(x: 0.75, y: 0.25)
    func sample(_ mode: ImageMode, _ position: CGPoint?) -> Reading {
        ScreenReader.reading(image, app: "Browser", lines: [], pointer: position,
                             imageMode: mode, fingerprint: Fingerprint(image))
    }
    #expect(sample(.none, point).image == nil)
    #expect(sample(.none, nil).image == nil)
    #expect(sample(.pointer, nil).image == nil)
    let cropped = sample(.pointer, CGPoint(x: 0.5005, y: 0.5005))
    let crop = try decode(cropped.image)
    #expect(crop.width == 720 && crop.height == 480)
    #expect(cropped.cropPointer != nil)
    let reading = sample(.window, point)
    #expect(reading.comparisonCopy.image == nil)
    #expect(reading.comparisonCopy.sameTarget(as: reading))
    let marked = try decode(reading.image)
    #expect(marked.width == image.width && marked.height == image.height)
    #expect(reading.cropPointer == nil)
    let request = LessonRequest(reading: reading, question: "", history: [], language: "English")
    let prompt = try request.payload()
    #expect(prompt.contains(#""imageScope":"window""#) && prompt.contains(#""imageHasPointerRing":true"#))
    let edge = try pixel(marked, 919, 150)
    #expect(edge[0] > 200 && edge[1] < 80 && edge[2] > 80)
    #expect(try pixel(marked, 900, 150)[1] > 230)
    #expect(try pixel(marked, 919, 450)[1] > 230)
    #expect(reading.samePage(as: sample(.window, CGPoint(x: 0.2, y: 0.5))))
}

@Test func changedChartAtSamePointWithUnchangedPageText() throws {
    let heading = Passage("Sales", CGRect(x: 0, y: 0, width: 1, height: 0.04))
    func chart(_ label: String) throws -> Reading {
        let image = try frame(text: label)
        return ScreenReader.reading(image, app: "Browser", lines: [heading], pointer: CGPoint(x: 0.1, y: 0.2),
                                    imageMode: .window, fingerprint: Fingerprint(image))
    }
    let first = try chart("100%"), second = try chart("30%")
    #expect(first.samePage(as: second))
    #expect(!first.sameTarget(as: second))
    var gate = SuggestionGate()
    gate.didStart(first, now: 0)
    #expect(gate.observe(second, now: 16, cooldown: 15) == false)
    #expect(gate.observe(second, now: 18, cooldown: 15) == true)
}

// Vision requires IOSurface-backed buffers, which restricted test runners can deny.
private func supportsVisionBuffers() -> Bool {
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    return CVPixelBufferCreate(nil, 100, 100, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                               attributes, &buffer) == kCVReturnSuccess
}

@Test(.enabled(if: supportsVisionBuffers(), "Vision requires access to IOSurface buffers"))
func visionReadsSyntheticText() throws {
    let words = try ScreenReader.recognize(frame(text: "Learning about planets"))
    let line = try #require(words.first { $0.text.localizedCaseInsensitiveContains("planets") })
    #expect(line.rect.midY < 0.4)
    let planet = try #require(line.words.first { $0.text.lowercased() == "planets" })
    let cursor = CGPoint(x: planet.rect.midX, y: planet.rect.midY)
    #expect(Reading(app: "Chrome", lines: words, pointer: cursor).word.lowercased() == "planets")
}

@Test(.enabled(if: supportsVisionBuffers(), "Vision requires access to IOSurface buffers"))
func visionMarksAnUnderlinedSlot() throws {
    let lines = try ScreenReader.recognize(frame(text: "The sun is a ________ of gas."))
    let line = try #require(lines.first { $0.text.localizedCaseInsensitiveContains("sun") })
    // Vision may read the underline, or drop it and leave only a gap.
    let slot = try #require(line.blanks.first)
    #expect(line.blanks.count == 1)
    #expect(line.text.contains(Passage.blankMarker) && !line.text.contains("_____"))
    #expect(slot.width > 0.1 && slot.minX > 0.25 && slot.maxX < 0.6)
    let cursor = CGPoint(x: slot.midX, y: slot.midY)
    let reading = Reading(app: "Preview", lines: lines, pointer: cursor)
    #expect(reading.pointerKind == .blank)
    #expect(reading.focusMarked.contains("[[BLANK]]"))
    let plain = try ScreenReader.recognize(frame(text: "The sun is a ball of hot gas."))
    #expect(plain.allSatisfy { $0.blanks.isEmpty })
}

private func windowInfo(_ pid: pid_t, id: UInt32, layer: Int = 0, width: CGFloat = 1200,
                        alpha: Double = 1) -> [String: Any] {
    let frame = CGRect(x: 40, y: 80, width: width, height: 800)
    return [
        kCGWindowOwnerPID as String: NSNumber(value: pid),
        kCGWindowNumber as String: NSNumber(value: id),
        kCGWindowLayer as String: NSNumber(value: layer),
        kCGWindowAlpha as String: NSNumber(value: alpha),
        kCGWindowBounds as String: frame.dictionaryRepresentation
    ]
}

@Test func chromeActivationWithOverlayAndStaleWorkspace() throws {
    let windows = [
        windowInfo(11, id: 1),                       // assistant
        windowInfo(12, id: 2, layer: 25),            // menu bar
        windowInfo(13, id: 3, alpha: 0),             // invisible
        windowInfo(14, id: 4, width: 12),            // same-process helper
        windowInfo(14, id: 5),                       // Chrome
        windowInfo(15, id: 6)                        // prior app
    ]
    let chrome = try #require(WindowTarget.firstWindow(in: windows, excluding: 11))
    #expect(chrome.id == 5)
    let point = CGPoint(x: 300, y: 240)
    #expect(chrome.isForeground(workspacePID: 15, assistantPID: 11, activatedPID: 14, pointer: point))
    #expect(chrome.isForeground(workspacePID: 11, assistantPID: 11, activatedPID: 14, pointer: point))
    #expect(chrome.isForeground(workspacePID: nil, assistantPID: 11, activatedPID: nil, pointer: point))
    #expect(chrome.isForeground(workspacePID: 14, assistantPID: 11, activatedPID: 15, pointer: nil))
}

@Test func neverSearchBehindAnotherOwner() throws {
    let windows = [windowInfo(33, id: 7), windowInfo(14, id: 8)]
    let first = try #require(WindowTarget.firstWindow(in: windows, excluding: 11))
    #expect(first.pid == 33)
    let blocked = [windowInfo(33, id: 9, width: 100), windowInfo(14, id: 8)]
    let small = try #require(WindowTarget.firstWindow(in: blocked, excluding: 11))
    #expect(small.pid == 33)
    #expect(!small.isForeground(workspacePID: 33, assistantPID: 11, activatedPID: 33, pointer: nil))
}

@Test func foregroundFallbackRequiresCorroboration() throws {
    let chrome = try #require(WindowTarget.firstWindow(in: [windowInfo(14, id: 8)], excluding: 11))
    #expect(!chrome.isForeground(workspacePID: 15, assistantPID: 11, activatedPID: 15,
                                 pointer: CGPoint(x: 200, y: 200)))
    #expect(!chrome.isForeground(workspacePID: 11, assistantPID: 11, activatedPID: 14,
                                 pointer: CGPoint(x: -100, y: 200)))
    #expect(!chrome.isForeground(workspacePID: nil, assistantPID: 11, activatedPID: 14, pointer: nil))
}

@Test func shareableFallbackRequiresOneWindowFromActiveOwner() {
    let frame = CGRect(x: 20, y: 40, width: 800, height: 600)
    let chrome = WindowTarget(id: 1, pid: 10, bounds: frame)
    let otherChrome = WindowTarget(id: 2, pid: 10, bounds: frame)
    let helper = WindowTarget(id: 3, pid: 10, bounds: CGRect(x: 0, y: 0, width: 10, height: 10))
    let unrelated = WindowTarget(id: 4, pid: 20, bounds: frame)
    #expect(WindowTarget.uniqueWindow(in: [unrelated, helper, chrome], for: 10) == chrome)
    #expect(WindowTarget.uniqueWindow(in: [chrome, otherChrome], for: 10) == nil)
    #expect(WindowTarget.uniqueWindow(in: [helper, unrelated], for: 10) == nil)
}

@Test func pageIdentityIgnoresWhatOnlyThePointerPassFinds() async throws {
    let image = try frame(text: "1. Which planet has rings?")
    let question = Passage("1. Which planet has rings?", CGRect(x: 0.05, y: 0.15, width: 0.6, height: 0.1))
    let missed = Passage("7. Which of the following is a gas giant?", CGRect(x: 0.2, y: 0.4, width: 0.6, height: 0.2))
    func scan(_ pointer: CGPoint?, page: [Passage]) async throws -> Reading {
        try await ScreenReader().analyze(image, window: browserWindow, app: "Chrome", pointer: pointer,
                                         imageMode: .window, now: 0) { _, pass in pass == .zoom ? [missed] : page }
    }
    let plain = try await scan(nil, page: [question])
    let hover = try await scan(CGPoint(x: 0.5, y: 0.75), page: [question])
    // The hover still gets the line the page pass missed.
    #expect(hover.lines.count == 2 && hover.pointerKind == .question && hover.focus == missed.text)
    #expect(hover.excerpt.contains("gas giant"))
    // The page does not: same keys, same page, same page-only text wherever the pointer is.
    #expect(hover.exerciseKeys == plain.exerciseKeys && !hover.hasNewExercises(since: plain.exerciseKeys))
    #expect(hover.samePage(as: plain) && plain.samePage(as: hover))
    #expect(hover.pageOnly.excerpt == plain.excerpt && hover.pageOnly.lines.count == 1)
    #expect(hover.pageOnly.exerciseKeys == plain.exerciseKeys && hover.pageOnly.includesImage)
    // A page pass that finds nothing is one page, with or without pointer text.
    let bare = try await scan(nil, page: [])
    let zoomed = try await scan(CGPoint(x: 0.5, y: 0.75), page: [])
    #expect(zoomed.focus == missed.text && zoomed.exerciseKeys.isEmpty)
    #expect(zoomed.samePage(as: bare) && bare.samePage(as: zoomed))
    #expect(zoomed.pageOnly.excerpt.isEmpty && zoomed.pageOnly.canExplain)
    // Chrome's accessibility text under the pointer is not a page change either.
    let fallback = ScreenReader.withChromeText(bare, chrome: true, enabled: true) { missed }
    #expect(!fallback.usedChromeText)
    let pointed = ScreenReader.withChromeText(zoomedEmpty(bare, at: CGPoint(x: 0.5, y: 0.5)), chrome: true, enabled: true) { missed }
    #expect(pointed.usedChromeText && pointed.exerciseKeys.isEmpty)
    #expect(pointed.samePage(as: bare) && bare.samePage(as: pointed))
    #expect(pointed.pageOnly.excerpt == missed.text && !pointed.pageOnly.includesImage)
    // Different pixels without page text are still a different page.
    let other = try frame(text: "New research on oceans")
    let changed = ScreenReader.reading(other, app: "Chrome", lines: [], pointer: nil, imageMode: .window,
                                       fingerprint: Fingerprint(other))
    #expect(!changed.samePage(as: bare) && !pointed.samePage(as: changed))
}

/// The same empty scan with a pointer, as a sample without zoom text would be.
private func zoomedEmpty(_ reading: Reading, at point: CGPoint) -> Reading {
    var copy = Reading(app: reading.app, lines: [], pointer: point)
    copy.pageFingerprint = reading.pageFingerprint
    return copy
}

@Test func fullScreenChromeReadsThePageBehindItsToolbarStrip() {
    func info(_ id: Int, _ pid: Int32, _ r: CGRect) -> [String: Any] {
        [kCGWindowNumber as String: CGWindowID(id), kCGWindowOwnerPID as String: pid_t(pid), kCGWindowLayer as String: 0,
         kCGWindowAlpha as String: NSNumber(value: 1), kCGWindowBounds as String: r.dictionaryRepresentation]
    }
    let strip = CGRect(x: 0, y: 33, width: 1728, height: 158), page = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    #expect(WindowTarget.firstWindow(in: [info(1, 7, strip), info(2, 7, page)], excluding: 1)?.id == 2)
    // Another app's window behind the strip is never substituted.
    #expect(WindowTarget.firstWindow(in: [info(1, 7, strip), info(2, 8, page)], excluding: 1)?.id == 1)
    // A short window with nothing matching behind it is still read itself.
    #expect(WindowTarget.firstWindow(in: [info(1, 7, strip), info(2, 7, CGRect(x: 300, y: 200, width: 800, height: 600))], excluding: 1)?.id == 1)
    #expect(WindowTarget.firstWindow(in: [info(1, 7, strip)], excluding: 1)?.id == 1)
    // Chrome's other helper windows can sit between the strip and the page.
    #expect(WindowTarget.firstWindow(in: [info(1, 7, strip), info(3, 7, CGRect(x: 0, y: 617, width: 500, height: 500)),
                                          info(4, 7, CGRect(x: 0, y: 74, width: 1728, height: 80)), info(2, 7, page)], excluding: 1)?.id == 2)
    #expect(WindowTarget.firstWindow(in: [info(1, 7, strip), info(3, 7, CGRect(x: 0, y: 617, width: 500, height: 500)),
                                          info(2, 8, page)], excluding: 1)?.id == 1)
    let both = [WindowTarget(id: 1, pid: 7, bounds: strip), WindowTarget(id: 2, pid: 7, bounds: page)]
    #expect(WindowTarget.uniqueWindow(in: both, for: 7)?.id == 2)
}
