import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import Vision

public struct WindowTarget: Equatable, Sendable {
    public let id: CGWindowID
    public let pid: pid_t
    public let bounds: CGRect

    /// The caller checks the resulting owner's bundle ID against the allowlist.
    /// Never walk down the stack looking for an allowed *background* window.
    public static func frontWindow(excluding ownPID: pid_t) -> Self? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        if let folder = ProcessInfo.processInfo.environment["SCREEN_ASSISTANT_DUMP"], !folder.isEmpty {
            // Opt-in troubleshooting only. Owners, layers and frames, never titles.
            let rows = list.map { "\($0[kCGWindowOwnerPID as String] ?? "") \($0[kCGWindowOwnerName as String] ?? "") layer \($0[kCGWindowLayer as String] ?? "") alpha \($0[kCGWindowAlpha as String] ?? "") \($0[kCGWindowBounds as String] ?? "")" }
            try? rows.joined(separator: "\n").write(toFile: folder + "/windows.txt", atomically: true, encoding: .utf8)
        }
        return firstWindow(in: list, excluding: ownPID)
    }

    // ScreenCaptureKit's list isn't guaranteed to be in front-to-back order.
    // Use it only when the active app has exactly one eligible window.
    public static func shareableWindow(for pid: pid_t) async throws -> Self? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let windows = content.windows.compactMap { window -> Self? in
            guard window.isOnScreen, window.windowLayer == 0,
                  let owner = window.owningApplication else { return nil }
            return Self(id: window.windowID, pid: owner.processID, bounds: window.frame)
        }
        return uniqueWindow(in: windows, for: pid)
    }

    static func uniqueWindow(in windows: [Self], for pid: pid_t) -> Self? {
        let sized = windows.filter { $0.pid == pid && $0.bounds.width > 160 && $0.bounds.height > 100 }
        let matches = sized.filter { strip in !sized.contains { isStrip(strip.bounds, over: $0.bounds) } }
        return matches.count == 1 ? matches.first : nil
    }

    /// In full screen Chrome puts its tabs, toolbar and bookmarks in a separate
    /// window in front of the page. That strip spans the page window's width.
    static func isStrip(_ strip: CGRect, over page: CGRect) -> Bool {
        strip.height <= 200 && page.height > strip.height * 2 &&
        abs(strip.minX - page.minX) <= 4 && abs(strip.width - page.width) <= 8 &&
        strip.minY >= page.minY - 4 && strip.maxY <= page.maxY + 4
    }

    static func firstWindow(in list: [[String: Any]], excluding ownPID: pid_t) -> Self? {
        var smallWindow: Self?
        var strip: Self?
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  info[kCGWindowLayer as String] as? Int == 0,
                  (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw),
                  bounds.width > 1, bounds.height > 1 else { continue }
            if let strip {
                // Only the same owner's windows directly behind its own strip qualify.
                // Chrome keeps other small helper windows between the strip and the page.
                guard strip.pid == pid else { return strip }
                if isStrip(strip.bounds, over: bounds) { return Self(id: id, pid: pid, bounds: bounds) }
                continue
            }
            if let smallWindow, smallWindow.pid != pid { return smallWindow }
            let window = Self(id: id, pid: pid, bounds: bounds)
            if bounds.width > 160, bounds.height > 100 {
                if bounds.height <= 200 { strip = window; continue }
                return window
            }
            // Chrome can expose a tiny helper window before its main window.
            smallWindow = window
        }
        return strip ?? smallWindow
    }

    public func isForeground(workspacePID: pid_t?, assistantPID: pid_t,
                             activatedPID: pid_t?, pointer: CGPoint?) -> Bool {
        guard pid != assistantPID, bounds.width > 160, bounds.height > 100 else { return false }
        if workspacePID == pid { return true }
        // A nonactivating panel may momentarily own focus. Only fall back to the
        // very first normal window, never through another app's visible window.
        guard workspacePID == nil || workspacePID == assistantPID || activatedPID == pid else { return false }
        return pointer.map(bounds.contains) ?? false
    }

    public func normalize(_ point: CGPoint) -> CGPoint? {
        guard bounds.contains(point) else { return nil }
        return CGPoint(x: (point.x - bounds.minX) / bounds.width,
                       y: (point.y - bounds.minY) / bounds.height)
    }
}

struct Fingerprint: Sendable {
    private let pixels: [UInt8]
    var looksBlank: Bool { Int(pixels.max() ?? 0) - Int(pixels.min() ?? 0) < 4 }
    init?(_ image: CGImage) {
        let w = 128, h = 80
        var buffer = [UInt8](repeating: 0, count: w * h)
        let ok = buffer.withUnsafeMutableBytes { data -> Bool in
            guard let ctx = CGContext(data: data.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        pixels = buffer
    }

    func matches(_ previous: Fingerprint?) -> Bool {
        guard let previous else { return false }
        var changed = 0
        for (a, b) in zip(pixels, previous.pixels) where abs(Int(a) - Int(b)) > 7 {
            changed += 1
            if changed > 50 { return false }
        }
        return true
    }
}

public enum ImageMode: String, Sendable {
    case none, pointer, window
}

public actor ScreenReader {
    private var target: WindowTarget?
    private var fingerprint: Fingerprint?
    private var lines: [Passage] = []
    private var lastOCR = -Double.infinity
    private var zoomRegion: CGRect?
    private var zoomLines: [Passage] = []
    private var compositedWindow: WindowTarget?
    private var nextCaptureRetry = -Double.infinity
    public init() {}

    /// Longest side of a capture in pixels: a full 5K display at its native scale.
    static let pixelCap: CGFloat = 5120
    /// Longest side of an image sent to the model.
    public static let sendSide = 2048

    /// Pixels per point for a capture. Always the display's own scale, so the
    /// backing store is copied 1:1 and small text stays sharp; resampling by a
    /// fraction (1.85× on a 2× display) blurs web fonts before OCR. Only a
    /// window too large for the cap is reduced.
    public static func captureScale(window: CGSize, displayScale: CGFloat) -> CGFloat {
        let native = displayScale.isFinite ? min(max(displayScale, 1), 4) : 1
        let side = max(window.width, window.height, 1)
        return side * native > pixelCap ? pixelCap / side : native
    }

    /// The densest display the window touches, without capturing anything.
    static func displayScale(for bounds: CGRect) -> CGFloat {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        guard CGGetDisplaysWithRect(bounds, UInt32(ids.count), &ids, &count) == .success else { return 1 }
        return ids.prefix(Int(count)).compactMap { id -> CGFloat? in
            guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return nil }
            return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
        }.max() ?? 1
    }

    // ScreenCaptureKit expects a display-local source rectangle in points.
    // Don't change the pointer mapping for a partially visible or straddling window.
    static func displayRegion(window: CGRect, display: CGRect) -> CGRect? {
        guard !window.isEmpty, display.contains(window) else { return nil }
        return window.offsetBy(dx: -display.minX, dy: -display.minY)
    }

    public func sample(_ window: WindowTarget, app: String, mouse: CGPoint?, imageMode: ImageMode,
                       useChromeText: Bool = false) async throws -> Reading? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let selected = content.windows.first(where: {
            $0.windowID == window.id && $0.owningApplication?.processID == window.pid
        }) else { return nil }
        let pointer = mouse.flatMap(window.normalize)
        let chrome = selected.owningApplication?.bundleIdentifier == "com.google.Chrome"
        var display: SCDisplay?
        let chromium = ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser",
                        "org.chromium.Chromium", "com.vivaldi.Vivaldi", "com.operasoftware.Opera"]
            .contains(selected.owningApplication?.bundleIdentifier ?? "")
        if chromium, #available(macOS 14.2, *) {
            display = content.displays.first { $0.frame.contains(window.bounds) }
        }
        let reading = try await capture(selected, window: window, app: app, pointer: pointer,
                                        imageMode: imageMode, display: display)
        try Task.checkCancellation()
        return Self.withChromeText(reading, chrome: chrome, enabled: useChromeText) {
            guard let mouse else { return nil }
            return ChromeText.passage(window: window, point: mouse)
        }
    }

    static func withChromeText(_ sample: Reading, chrome: Bool, enabled: Bool,
                               hitTest: () -> Passage?) -> Reading {
        guard chrome, sample.lines.isEmpty else { return sample }
        var reading = sample
        if enabled, let point = sample.pointer, let passage = hitTest(), passage.rect.contains(point) {
            // The passage is under the pointer only: the page is still the empty scan.
            reading = Reading(app: sample.app, lines: [passage], pageLines: [], pointer: point)
            reading.usedChromeText = true
            reading.pageFingerprint = sample.pageFingerprint
        }
        reading.chromeFallbackAvailable = true
        return reading
    }

    private func capture(_ selected: SCWindow, window: WindowTarget, app: String, pointer: CGPoint?,
                         imageMode: ImageMode, display: SCDisplay?) async throws -> Reading {
        let now = ProcessInfo.processInfo.systemUptime
        let preferComposite = compositedWindow == window && display != nil
        let first = try await read(selected, window: window, app: app, pointer: pointer,
                                   imageMode: imageMode, display: preferComposite ? display : nil)
        guard let display, Self.pageLines(first, height: window.bounds.height) == 0,
              now >= nextCaptureRetry else { return first }
        // Chrome can return a frame with its tab strip and toolbar but an empty page.
        // Retry through the compositor, still including only this exact window ID.
        nextCaptureRetry = now + 4
        try Task.checkCancellation()
        guard WindowTarget.frontWindow(excluding: getpid()) == window else { return first }
        let retry: Reading
        do {
            retry = try await read(selected, window: window, app: app, pointer: pointer,
                                   imageMode: imageMode, display: preferComposite ? nil : display)
        } catch {
            try Task.checkCancellation()
            return first
        }
        let better = Self.pageLines(retry, height: window.bounds.height) > 0 ||
            retry.lines.count > first.lines.count
        guard better || (first.looksBlank && !retry.looksBlank) else { return first }
        compositedWindow = preferComposite ? nil : window
        return retry
    }

    /// Lines below the tab strip, toolbar and bookmarks bar of a browser window.
    static func pageLines(_ reading: Reading, height: CGFloat) -> Int {
        reading.lines.filter { $0.rect.midY * height > 150 }.count
    }

    private func read(_ selected: SCWindow, window: WindowTarget, app: String, pointer: CGPoint?,
                      imageMode: ImageMode, display: SCDisplay?) async throws -> Reading {
        let filter: SCContentFilter
        let config = SCStreamConfiguration()
        if let display, let region = Self.displayRegion(window: window.bounds, display: display.frame) {
            filter = SCContentFilter(display: display, including: [selected])
            config.sourceRect = region
            config.ignoreShadowsDisplay = true
            if #available(macOS 14.2, *) {
                filter.includeMenuBar = false
                config.includeChildWindows = false
            }
        } else {
            filter = SCContentFilter(desktopIndependentWindow: selected)
        }
        // Keep the whole window aligned with normalized pointer coordinates,
        // including on displays where one point equals one physical pixel.
        let native = max(CGFloat(filter.pointPixelScale), Self.displayScale(for: window.bounds))
        let scale = Self.captureScale(window: window.bounds.size, displayScale: native)
        config.width = Int((window.bounds.width * scale).rounded())
        config.height = Int((window.bounds.height * scale).rounded())
        config.captureResolution = .best
        config.scalesToFit = true
        config.shouldBeOpaque = true
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()

        let reading = try analyze(image, window: window, app: app, pointer: pointer,
                                  imageMode: imageMode, now: ProcessInfo.processInfo.systemUptime) {
            try Self.runVision($0, pass: $1)
        }
        // Opt-in troubleshooting only: shows what each capture path actually returned.
        if let folder = ProcessInfo.processInfo.environment["SCREEN_ASSISTANT_DUMP"], !folder.isEmpty {
            let name = display == nil ? "independent" : "composite"
            let base = URL(fileURLWithPath: folder)
            try? Self.encodeForSending(image)?.data.write(to: base.appendingPathComponent(name + ".img"))
            let text = "\(image.width)x\(image.height) scale \(scale) window \(window.bounds)\n" +
                reading.lines.map { "\(Int($0.rect.midY * window.bounds.height))pt  \($0.text)" }.joined(separator: "\n")
            try? text.write(to: base.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        }
        return reading
    }

    enum OCRPass { case page, alternate, zoom }

    func analyze(_ image: CGImage, window: WindowTarget, app: String, pointer: CGPoint?,
                 imageMode: ImageMode, now: Double,
                 ocr: @Sendable (CGImage, OCRPass) throws -> [Passage]) throws -> Reading {
        let sample = Fingerprint(image)
        // Periodically recheck subtle changes such as a single updated line.
        if target != window || sample?.matches(fingerprint) != true || now - lastOCR >= (lines.isEmpty ? 3 : 15) {
            var fresh = try ocr(image, .page)
            try Task.checkCancellation()
            if fresh.isEmpty, sample?.looksBlank != true, let flattened = Self.raster(image, scale: 1) {
                // A second Vision engine on an opaque bitmap can recover a missed page.
                fresh = (try? ocr(flattened, .alternate)) ?? []
            }
            try Task.checkCancellation()
            lines = fresh
            zoomRegion = nil
            zoomLines = []
            lastOCR = now
            fingerprint = sample
            target = window
        }
        // Pixels per point: 2 on a Retina display, 1 on a standard one.
        let scale = CGFloat(image.width) / max(1, window.bounds.width)
        var combined = lines
        if let point = pointer, !lines.contains(where: { $0.distance(to: point) < 0.045 }) {
            let region = Self.cropBounds(image, at: point, scale: scale)
            if zoomRegion != region, let crop = image.cropping(to: region),
               let enlarged = Self.raster(crop, scale: scale < 1.5 ? 4 : 2) {
                try Task.checkCancellation()
                let local = (try? ocr(enlarged, .zoom)) ?? []
                try Task.checkCancellation()
                zoomLines = local.map { Self.mapToWindow($0, region: region, image: image) }
                zoomRegion = region
            }
            if zoomRegion == region {
                combined += zoomLines.filter { hit in
                    !lines.contains { $0.rect.intersects(hit.rect) && $0.text.contains(hit.text) }
                }
            }
        }
        let blank = combined.isEmpty && sample?.looksBlank == true
        var result = Self.reading(image, app: app, lines: combined, pageLines: lines, pointer: pointer,
                                  imageMode: blank ? .none : imageMode, fingerprint: sample, scale: scale)
        result.looksBlank = blank
        return result
    }

    static func mapToWindow(_ passage: Passage, region: CGRect, image: CGImage) -> Passage {
        func map(_ box: CGRect) -> CGRect {
            CGRect(x: (region.minX + box.minX * region.width) / CGFloat(image.width),
                   y: (region.minY + box.minY * region.height) / CGFloat(image.height),
                   width: box.width * region.width / CGFloat(image.width),
                   height: box.height * region.height / CGFloat(image.height))
        }
        return Passage(passage.text, map(passage.rect), words: passage.words.map {
            Passage.Word(text: $0.text, rect: map($0.rect))
        }, blanks: passage.blanks.map(map))
    }

    static func raster(_ image: CGImage, scale: Int) -> CGImage? {
        let w = image.width * scale, h = image.height * scale
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(rect)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    /// Whole-window mode keeps the frame even without a pointer, for page-wide
    /// requests. A crop always needs a pointer. `scale` is pixels per point.
    static func reading(_ image: CGImage, app: String, lines: [Passage], pageLines: [Passage]? = nil,
                        pointer: CGPoint?, imageMode: ImageMode, fingerprint: Fingerprint?,
                        scale: CGFloat = 2) -> Reading {
        var data: Data?
        var cropPointer: CGPoint?
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        if imageMode == .pointer, let point = pointer {
            let region = cropBounds(image, at: point, scale: scale)
            // A standard display has half the pixels per point: enlarge so text keeps its size.
            let part = image.cropping(to: region).flatMap { scale < 1.5 ? raster($0, scale: 2) : $0 }
            data = part.flatMap { encode($0, type: "public.png") }
            cropPointer = CGPoint(x: (point.x * bounds.width - region.minX) / region.width,
                                  y: (point.y * bounds.height - region.minY) / region.height)
        }
        var reading = Reading(app: app, lines: lines, pageLines: pageLines, pointer: pointer,
                              image: data, cropPointer: cropPointer)
        if imageMode == .window { reading.windowFrame = image }
        // Compare the original pixels, never the marker or a moving crop boundary.
        reading.pageFingerprint = fingerprint
        if let point = pointer, reading.focus.isEmpty && reading.includesImage {
            let half = (64 * max(scale, 1)).rounded()
            let region = CGRect(x: point.x * bounds.width - half, y: point.y * bounds.height - half,
                                width: half * 2, height: half * 2).integral.intersection(bounds)
            reading.targetFingerprint = image.cropping(to: region).flatMap(Fingerprint.init)
        }
        return reading
    }

    /// Size of the image sent for a frame: the long side at most `maxSide`, never enlarged.
    public static func sendSize(width: Int, height: Int, maxSide: Int = sendSide) -> (width: Int, height: Int) {
        let factor = min(1, Double(max(1, maxSide)) / Double(max(width, height, 1)))
        return (max(1, Int((Double(width) * factor).rounded())), max(1, Int((Double(height) * factor).rounded())))
    }

    /// The frame as it is sent: reduced to `maxSide`, opaque, with a pink ring
    /// centered on the normalized `ring` point when there is a pointer.
    static func prepared(_ image: CGImage, ring: CGPoint?, maxSide: Int = sendSide) -> CGImage? {
        let (w, h) = sendSize(width: image.width, height: image.height, maxSide: maxSide)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(bounds)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: bounds)
        if let point = ring {
            let circle = CGRect(x: point.x * bounds.width - 19, y: (1 - point.y) * bounds.height - 19,
                                width: 38, height: 38)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
            ctx.setLineWidth(6)
            ctx.strokeEllipse(in: circle)
            ctx.setStrokeColor(CGColor(red: 1, green: 0, blue: 0.6, alpha: 1))
            ctx.setLineWidth(3)
            ctx.strokeEllipse(in: circle)
        }
        return ctx.makeImage()
    }

    /// Downscales and encodes a frame for a request. A small frame stays
    /// lossless; a large one, or a PNG that would be heavy, becomes JPEG so a
    /// full window is a few hundred kilobytes.
    public static func encodeForSending(_ image: CGImage, ring: CGPoint? = nil, maxSide: Int = sendSide) -> EncodedImage? {
        guard let picture = prepared(image, ring: ring, maxSide: maxSide) else { return nil }
        if picture.width * picture.height <= 1_000_000, let png = encode(picture, type: "public.png"),
           png.count <= 1_500_000 {
            return EncodedImage(data: png, mimeType: "image/png")
        }
        return encode(picture, type: "public.jpeg", quality: 0.8).map { EncodedImage(data: $0, mimeType: "image/jpeg") }
    }

    static func recognize(_ image: CGImage) throws -> [Passage] {
        try runVision(image, pass: .page)
    }

    static func runVision(_ image: CGImage, pass: OCRPass) throws -> [Passage] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = pass == .alternate ? .fast : .accurate
        request.automaticallyDetectsLanguage = pass == .page
        request.usesLanguageCorrection = pass == .page
        try VNImageRequestHandler(cgImage: image).perform([request])
        func fromVision(_ box: CGRect) -> CGRect {
            CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
        }
        let aspect = CGFloat(image.width) / CGFloat(max(1, image.height))
        return Passage.joiningBlanks((request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first, !candidate.string.isEmpty else { return nil }
            let text = candidate.string
            var words: [Passage.Word] = []
            // Cache Vision's word boxes with the frame. Pointer motion alone doesn't need new OCR.
            text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, range, _, _ in
                guard let word, let box = try? candidate.boundingBox(for: range) else { return }
                words.append(.init(text: word, rect: fromVision(box.boundingBox)))
            }
            // Vision can box the underscores of a slot even though they aren't words.
            return Passage(text, fromVision(observation.boundingBox), words: words)
                .markingBlanks(aspect: aspect) { range in
                    (try? candidate.boundingBox(for: range)).flatMap { $0 }.map { fromVision($0.boundingBox) }
                }
        }, aspect: aspect)
    }

    /// 360 × 240 points around the pointer: 720 × 480 pixels on a Retina display.
    static func cropBounds(_ image: CGImage, at point: CGPoint, scale: CGFloat = 2) -> CGRect {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let w = (360 * max(scale, 1)).rounded(), h = (240 * max(scale, 1)).rounded()
        return CGRect(x: floor(point.x * bounds.width) - floor(w / 2), y: floor(point.y * bounds.height) - floor(h / 2),
                      width: w, height: h).intersection(bounds)
    }

    static func encode(_ image: CGImage, type: String, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { return nil }
        let options = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
