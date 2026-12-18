import CoreGraphics
import Foundation

public struct Passage: Sendable {
    public struct Word: Sendable {
        public let text: String
        public let rect: CGRect
    }

    public static let blankMarker = "____"
    public let text: String
    /// Coordinates are normalized to the window, with the origin at top left.
    public let rect: CGRect
    public let words: [Word]
    /// Fill-in slots on this line, in the order of their markers in `text`.
    public let blanks: [CGRect]
    public init(_ text: String, _ rect: CGRect, words: [Word] = [], blanks: [CGRect] = []) {
        self.text = text
        self.rect = rect
        self.words = words
        self.blanks = blanks
    }

    func distance(to point: CGPoint) -> CGFloat {
        let dx = max(0, rect.minX - point.x, point.x - rect.maxX)
        let dy = max(0, rect.minY - point.y, point.y - rect.maxY)
        return hypot(dx, dy * 3)
    }

    var hasBlank: Bool { !blanks.isEmpty || text.contains("___") }

    private static let fillers = try! NSRegularExpression(
        pattern: #"_{3,}|[.…](?:\s?[.…]){3,}|[(\[]\s+[)\]]|（\s*）|【\s*】"#)

    /// OCR often drops an underlined slot entirely, leaving only a wide gap
    /// between word boxes. `aspect` is window width / height: boxes are
    /// normalized per axis, so a line height must be rescaled to compare with x.
    /// `locate` may supply an exact box for a character range of `text`.
    public func markingBlanks(aspect: CGFloat = 1.6,
                              locate: ((Range<String.Index>) -> CGRect?)? = nil) -> Passage {
        var cursor = text.startIndex
        let spans = words.map { word -> Range<String.Index>? in
            guard !word.text.isEmpty, let range = text.range(of: word.text, range: cursor..<text.endIndex) else { return nil }
            cursor = range.upperBound
            return range
        }
        let filler = words.map { word in !word.text.isEmpty && word.text.allSatisfy { "_.…".contains($0) } }
        let real = words.indices.filter { spans[$0] != nil && !filler[$0] }
        func x(at index: String.Index) -> CGFloat {
            rect.minX + rect.width * CGFloat(text.distance(from: text.startIndex, to: index)) / CGFloat(max(1, text.count))
        }
        var edits: [(range: Range<String.Index>, text: String, rect: CGRect)] = []

        let whole = NSRange(text.startIndex..<text.endIndex, in: text)
        var leaders: [Range<String.Index>] = []
        for match in Self.fillers.matches(in: text, range: whole) {
            guard let range = Range(match.range, in: text) else { continue }
            let raw = text[range], before = text[..<range.lowerBound]
            let after = text[range.upperBound...].filter { !$0.isWhitespace }
            // Not slots: a checkbox or radio button that opens the line, contents-page
            // leaders ("Methods ........ 7"), a dotted rule and "Loading....".
            let skip = "([".contains(raw.first!) ? before.allSatisfy(\.isWhitespace)
                : ".…".contains(raw.first!) && after.allSatisfy(\.isNumber) && (!after.isEmpty || before.last?.isWhitespace != true)
            if skip {
                leaders.append(range)
                continue
            }
            var box = locate?(range)
            if box == nil {
                let inside = words.indices.filter { i in spans[i].map { $0.overlaps(range) } == true && filler[i] }
                if let first = inside.first {
                    box = inside.dropFirst().reduce(words[first].rect) { $0.union(words[$1].rect) }
                } else {
                    let before = real.last { spans[$0]!.upperBound <= range.lowerBound }
                    let after = real.first { spans[$0]!.lowerBound >= range.upperBound }
                    var left = before.map { words[$0].rect.maxX } ?? x(at: range.lowerBound)
                    var right = after.map { words[$0].rect.minX } ?? x(at: range.upperBound)
                    if right - left < 0.004 { (left, right) = (x(at: range.lowerBound), x(at: range.upperBound)) }
                    box = CGRect(x: left, y: rect.minY, width: max(0, right - left), height: rect.height)
                }
            }
            let bracket = raw.first.map { "([（【".contains($0) } == true
            edits.append((range, bracket ? "\(raw.first!)\(Self.blankMarker)\(raw.last!)" : Self.blankMarker, box!))
        }

        // Geometry: a slot is far wider than this line's ordinary word spacing.
        let pairs = zip(real, real.dropFirst()).filter { a, b in
            abs(words[a].rect.midY - words[b].rect.midY) < words[a].rect.height * 0.5
        }
        let gaps = pairs.map { words[$1].rect.minX - words[$0].rect.maxX }.sorted()
        let usual = gaps.isEmpty ? 0 : max(0, gaps[(gaps.count - 1) / 4])
        let threshold = max(2.5 * usual, 1.5 * rect.height / max(aspect, 0.1), 0.02)
        func onlySpacing(_ part: Substring) -> Bool {
            part.allSatisfy { $0.isWhitespace || ".,;:!?。，、；：！？)]）".contains($0) }
        }
        func insertion(_ part: Substring) -> String {
            guard let space = part.firstIndex(where: \.isWhitespace) else { return " " + Self.blankMarker + part }
            let rest = part[space...].drop(while: \.isWhitespace)
            return part[..<space] + " " + Self.blankMarker + (rest.isEmpty ? " " : "") + rest
        }
        let textual = edits.map(\.range) + leaders
        if gaps.count >= 2 {
            for (a, b) in pairs {
                let range = spans[a]!.upperBound..<spans[b]!.lowerBound
                let gap = words[b].rect.minX - words[a].rect.maxX
                // "A. x      B. y" is a row of choices, not a sentence with a hole.
                let label = words[b].text.count <= 2 && text[spans[b]!.upperBound...].first.map { ".)）．、".contains($0) } == true
                guard gap > threshold, !label, onlySpacing(text[range]),
                      !textual.contains(where: { $0.overlaps(range) || $0.lowerBound == range.upperBound || $0.upperBound == range.lowerBound }) else { continue }
                edits.append((range, insertion(text[range]),
                              CGRect(x: words[a].rect.maxX, y: rect.minY, width: gap, height: rect.height)))
            }
        }
        if real.count >= 2, let last = real.last {
            let range = spans[last]!.upperBound..<text.endIndex
            let gap = rect.maxX - words[last].rect.maxX
            // A closing mark far to the right of the final word: "The capital is        ."
            if gap > threshold, !range.isEmpty, onlySpacing(text[range]), text[range].contains(where: { !$0.isWhitespace }),
               !textual.contains(where: { $0.overlaps(range) || $0.upperBound == range.lowerBound }) {
                edits.append((range, " " + Self.blankMarker + text[range].drop(while: \.isWhitespace),
                              CGRect(x: words[last].rect.maxX, y: rect.minY, width: gap, height: rect.height)))
            }
        }
        guard !edits.isEmpty || filler.contains(true) else { return self }
        edits.sort { $0.range.lowerBound < $1.range.lowerBound }
        var marked = "", position = text.startIndex
        for edit in edits {
            marked += text[position..<edit.range.lowerBound] + edit.text
            position = edit.range.upperBound
        }
        marked += text[position...]
        return Passage(marked, rect, words: words.indices.filter { !filler[$0] }.map { words[$0] },
                       blanks: edits.map(\.rect))
    }
}

extension Passage {
    /// Vision usually drops an underline-only slot and splits the sentence into
    /// two observations: "The sun is a" and "of gas." on one row. Rejoin them
    /// around a marker. Table cells and page columns look similar, so the right
    /// part must read as a continuation and the gap must not repeat down the page,
    /// except after numbered starts: a drill repeats "1. I ____ to school." by design.
    public static func joiningBlanks(_ lines: [Passage], aspect: CGFloat = 1.6) -> [Passage] {
        func continues(_ left: String, _ right: String) -> Bool {
            let a = left.trimmingCharacters(in: .whitespaces), b = right.trimmingCharacters(in: .whitespaces)
            guard let end = a.last, let start = b.first, let close = b.last, !".?!。？！".contains(end),
                  !a.contains("\n"), !b.contains("\n"), !Reading.startsNumbered(b), !Reading.startsChoice(b),
                  // A lone word is a label beside its value ("Status   active"), not a sentence.
                  a.contains(" ") || a.unicodeScalars.contains(where: { $0.value >= 0x2E80 }) else { return false }
            if start.isLowercase || ",.;:!?)。，；：？！）".contains(start) { return true }
            return start.isLetter && !start.isUppercase && ".?!。？！".contains(close)
        }
        var gaps: [(left: Int, right: Int, rect: CGRect)] = []
        for (i, left) in lines.enumerated() {
            let height = left.rect.height
            let next = lines.indices.filter { j in
                let other = lines[j].rect
                return j != i && other.minX >= left.rect.maxX && abs(other.midY - left.rect.midY) < min(height, other.height) * 0.4
                    && other.height > height * 0.6 && other.height < height * 1.6
            }.min { lines[$0].rect.minX < lines[$1].rect.minX }
            guard let next else { continue }
            let gap = lines[next].rect.minX - left.rect.maxX
            guard gap > max(2.5 * height / max(aspect, 0.1), 0.03), gap < 0.5 else { continue }
            gaps.append((i, next, CGRect(x: left.rect.maxX, y: left.rect.minY, width: gap, height: height)))
        }
        let aligned = gaps.filter { gap in
            gaps.filter { abs($0.rect.minX - gap.rect.minX) < 0.02 || abs($0.rect.maxX - gap.rect.maxX) < 0.02 }.count >= 3
        }.map(\.left)
        var merged: [Int: Passage] = [:], absorbed = Set<Int>()
        // Right to left, so "a ____ b ____ c" folds into its first fragment.
        for gap in gaps.sorted(by: { $0.rect.minX > $1.rect.minX }) where !aligned.contains(gap.left) || Reading.startsNumbered(lines[gap.left].text) {
            let left = lines[gap.left], right = merged[gap.right] ?? lines[gap.right]
            guard continues(left.text, lines[gap.right].text) else { continue }
            let space = right.text.first.map { $0.isPunctuation } == true ? "" : " "
            merged[gap.left] = Passage(left.text + " " + blankMarker + space + right.text, left.rect.union(right.rect),
                                       words: left.words + right.words, blanks: left.blanks + [gap.rect] + right.blanks)
            merged[gap.right] = nil
            absorbed.insert(gap.right)
        }
        guard !absorbed.isEmpty else { return lines }
        return lines.indices.filter { !absorbed.contains($0) }.map { merged[$0] ?? lines[$0] }
    }
}

public enum PointerKind: String, Sendable {
    case blank, question, choice, text, none
}

/// An image ready for a request, with the type its data URL must declare.
public struct EncodedImage: Equatable, Sendable {
    public let data: Data
    public let mimeType: String
    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
    public var dataURL: String { "data:\(mimeType);base64," + data.base64EncodedString() }
}

public struct Reading: Sendable {
    public let app: String
    public let lines: [Passage]
    /// The lines of the whole-page pass, without what a magnified pass around
    /// the pointer added. Page identity and exercise keys come from these, so
    /// neither depends on where the pointer is.
    let pageLines: [Passage]
    public internal(set) var looksBlank = false
    public internal(set) var chromeFallbackAvailable = false
    public internal(set) var usedChromeText = false
    public let pointer: CGPoint?
    private let crop: Data?
    /// The whole window, kept without a pointer too: it describes the page.
    var windowFrame: CGImage?
    public var includesImage: Bool { crop != nil || windowFrame != nil }
    /// Only a whole-window image sent with a pointer carries the pink ring.
    public var imageHasPointerRing: Bool { windowFrame != nil && pointer != nil }
    // Full frames are reduced and encoded only for an actual request, off the UI thread.
    public var image: EncodedImage? {
        guard let windowFrame else { return crop.map { EncodedImage(data: $0, mimeType: "image/png") } }
        return ScreenReader.encodeForSending(windowFrame, ring: pointer)
    }

    public var comparisonCopy: Reading {
        var copy = self
        copy.windowFrame = nil
        return copy
    }
    public let cropPointer: CGPoint?
    public let excerpt: String
    public let questionLines: [String]
    public let blankLines: [String]
    /// One normalized key per detected question or blank line, for deciding
    /// whether an automatic page answer still covers what is visible.
    public let exerciseKeys: Set<String>
    public let pointerKind: PointerKind
    /// The focus line with the hovered blank shown as [[BLANK]].
    public let focusMarked: String
    public let questionBlock: [String]
    private let blankIndex: Int?
    private let blankLabel: String
    let excerptIsSampled: Bool
    public let focus: String
    public let word: String
    public let nearby: [String]
    let sameRow: [String]
    let abovePointer: [String]
    private let targetRect: CGRect?
    private let lineRect: CGRect?
    var pageFingerprint: Fingerprint?
    var targetFingerprint: Fingerprint?
    private let tokens: Set<String>

    // Preserve the beginning, middle and end of unusually dense windows.
    // The exact target and its immediate surroundings have a separate budget.
    static let textLimit = 24_000
    private static func pageText(_ text: String) -> (String, Bool) {
        let count = text.count
        guard count > textLimit else { return (text, false) }
        let separator = "\n[…]\n"
        let sections = 8
        let size = (textLimit - separator.count * (sections - 1)) / sections
        let samples = (0..<sections).map { i -> String in
            let start = text.index(text.startIndex, offsetBy: i * (count - size) / (sections - 1))
            return String(text[start...].prefix(size))
        }
        return (samples.joined(separator: separator), true)
    }

    public init(app: String, lines: [Passage], pointer: CGPoint?, image: Data? = nil, cropPointer: CGPoint? = nil) {
        self.init(app: app, lines: lines, pageLines: nil, pointer: pointer, image: image, cropPointer: cropPointer)
    }

    init(app: String, lines: [Passage], pageLines: [Passage]?, pointer: CGPoint?,
         image: Data? = nil, cropPointer: CGPoint? = nil) {
        self.app = app
        self.lines = lines
        self.pageLines = pageLines ?? lines
        self.pointer = pointer
        self.crop = image
        self.cropPointer = image == nil ? nil : cropPointer
        (excerpt, excerptIsSampled) = Self.pageText(lines.map(\.text).joined(separator: "\n"))
        // These are hints from untrusted OCR. The whole page is still available
        // for wrapped questions, answer choices and prompts without punctuation.
        var questions: [String] = [], blanks: [String] = [], keys = Set<String>()
        let local = pageLines != nil
        let exercises = Exercises(lines)
        for (index, line) in lines.enumerated() {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let entry = String(text.prefix(500))
            if line.hasBlank, blanks.count < 12, !blanks.contains(entry) { blanks.append(entry) }
            let asked = text.count > 2 && exercises.isQuestion(index)
            if !local, line.hasBlank || asked, keys.count < 80, let key = Self.exerciseKey(text) { keys.insert(key) }
            guard asked, questions.count < 12, !questions.contains(entry) else { continue }
            questions.append(entry)
        }
        questionLines = questions
        blankLines = blanks
        if let pageLines {
            let page = Exercises(pageLines)
            for (index, line) in pageLines.enumerated() where keys.count < 80 {
                let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasBlank || text.count > 2 && page.isQuestion(index), let key = Self.exerciseKey(text) else { continue }
                keys.insert(key)
            }
        }
        exerciseKeys = keys
        let identity = pageLines.map { Self.pageText($0.map(\.text).joined(separator: "\n")).0 } ?? excerpt
        tokens = Set(identity.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        if let point = pointer,
           let index = lines.indices.min(by: { lines[$0].distance(to: point) < lines[$1].distance(to: point) }),
           lines[index].distance(to: point) < 0.045 {
            let line = lines[index]
            lineRect = line.rect
            focus = String(line.text.prefix(500))
            let near = line.blanks.indices.filter { line.blanks[$0].insetBy(dx: -0.006, dy: -0.006).contains(point) }
                .min { abs(line.blanks[$0].midX - point.x) < abs(line.blanks[$1].midX - point.x) }
            // A sentence with a single slot has one obvious thing to ask about.
            let blank = near ?? (line.blanks.count == 1 && line.rect.insetBy(dx: -0.002, dy: -0.004).contains(point) ? 0 : nil)
            let match = blank == nil ? line.words.first { $0.rect.insetBy(dx: -0.001, dy: -0.003).contains(point) } : nil
            word = String((match?.text ?? "").prefix(100))
            targetRect = blank.map { line.blanks[$0] } ?? match?.rect ?? line.rect
            blankIndex = blank
            let slot = blank.flatMap { Self.marker($0, in: line.text) }
            if let slot {
                focusMarked = String((line.text[..<slot.lowerBound] + "[[BLANK]]" + line.text[slot.upperBound...]).prefix(500))
                let before = line.text[..<slot.lowerBound], after = line.text[slot.upperBound...]
                blankLabel = "Blank: " + (before.count > 28 ? "…" : "") + before.suffix(28) + Passage.blankMarker
                    + after.prefix(28) + (after.count > 28 ? "…" : "")
            } else {
                focusMarked = focus
                blankLabel = blank == nil ? "" : "Blank: " + String(line.text.prefix(60))
            }
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if blank != nil {
                pointerKind = .blank
            } else if line.hasBlank || exercises.numberedQuestion(index) {
                pointerKind = .question
            } else if exercises.isChoice(index) {
                pointerKind = .choice
            } else {
                pointerKind = Self.endsQuestion(text) ? .question : .text
            }
            questionBlock = exercises.block(around: index).map { String(exercises.texts[$0].prefix(240)) }
        } else {
            lineRect = nil
            focus = ""
            word = ""
            targetRect = nil
            blankIndex = nil
            blankLabel = ""
            focusMarked = ""
            pointerKind = .none
            questionBlock = []
        }
        if let pointer {
            nearby = lines.filter { $0.distance(to: pointer) < 0.24 }
                .sorted { $0.distance(to: pointer) < $1.distance(to: pointer) }
                .prefix(5).map { String($0.text.prefix(240)) }
            // Align to the selected text's baseline even when hovering near its edge.
            let y = targetRect?.midY ?? pointer.y
            let row = lines.filter { $0.rect.minY <= y && y <= $0.rect.maxY }
                .sorted { $0.rect.minX < $1.rect.minX }
            sameRow = row.prefix(8).map { String($0.text.prefix(160)) }
            let above = lines.filter {
                $0.rect.maxY < y && $0.rect.minX <= pointer.x && pointer.x <= $0.rect.maxX
            }.sorted { $0.rect.minY < $1.rect.minY }
            // Include high-level headings and the closest labels above the target.
            let labels = above.count > 5 ? Array(above.prefix(2) + above.suffix(3)) : above
            abovePointer = labels.map { String($0.text.prefix(160)) }
        } else {
            nearby = []
            sameRow = []
            abovePointer = []
        }
    }

    static func endsQuestion(_ text: String) -> Bool {
        text.count > 2 && text.last.map { "?？؟".contains($0) } == true
    }

    /// "3." "3)" "(3)" "Q3" "Question 3:" "第3题" followed by text. Not "3.5 million".
    static func startsNumbered(_ text: String) -> Bool {
        text.range(of: #"^\s*(?:\(?\d{1,3}[.)．、）](?!\d)|（\d{1,3}）|(?:Q|Question|Problem|Exercise)\s*\d{1,3}(?![\d.]\d)[.:)]?|第\s*[0-9一二三四五六七八九十百]+\s*[题題问問])\s*\S"#,
                   options: .regularExpression) != nil
    }

    /// A numbered line that reads as a task even without a question mark:
    /// "2. Which planet has rings", "3) Solve for x". Not "1. How to install".
    static func asks(_ text: String) -> Bool {
        text.range(of: #"^\W*(?:[A-Za-z]+\s*)?\d+\W+(?:what|which|who|whom|whose|where|when|why|how(?! to\b)|solve|calculate|compute|evaluate|simplify|prove|define|explain|describe|name|state|identify|determine|true or false)\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// "A." "B)" "(c)", empty option marks and check boxes. Not "e.g.", "a.m." or
    /// a filled bullet.
    static func startsChoice(_ text: String) -> Bool {
        text.range(of: #"^\s*(?:\(?[A-Ha-h][.)．、）](?![A-Za-z]\.)|（[A-Ha-h]）|[(\[]\s*[)\]]|[○◯◦□☐☑▢⚪◻]|[①-⑳])\s*\S"#,
                   options: .regularExpression) != nil
    }

    /// Lowercase letters and digits only, so spacing, punctuation and the width
    /// of a blank never change a key between two frames of the same page.
    static func exerciseKey(_ text: String) -> String? {
        let key = String(text.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(64))
        return key.isEmpty ? nil : key
    }

    /// The same line read twice: identical, cut short at the window edge, or
    /// with a character or two misread. A digit may stand in for the letter it
    /// resembles ("capita1"), but a changed, added or missing figure is never a
    /// misreading: a drill repeats one sentence with other numbers.
    static func sameExercise(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let (short, long) = a.count <= b.count ? (Array(a), Array(b)) : (Array(b), Array(a))
        if short.count >= 8, long.starts(with: short) { return true }
        guard short.count > 12, long.count - short.count <= 2 else { return false }
        func cost(_ c: Character) -> Int { c.isNumber ? 3 : 1 }
        let alike: Set<Set<Character>> = [["l", "1"], ["i", "1"], ["o", "0"], ["s", "5"], ["z", "2"], ["b", "8"], ["g", "9"]]
        var row = long.reduce(into: [0]) { $0.append($0.last! + cost($1)) }
        for x in short {
            var diagonal = row[0]
            row[0] += cost(x)
            for (j, y) in long.enumerated() {
                let above = row[j + 1]
                let swap = x == y ? 0 : !x.isNumber && !y.isNumber || alike.contains([x, y]) ? 1 : 3
                row[j + 1] = min(diagonal + swap, above + cost(x), row[j] + cost(y))
                diagonal = above
            }
        }
        return row[long.count] <= 2
    }

    /// Whether a question or blank line is visible that `covered`, the keys of
    /// the reading last answered automatically, does not include.
    public func hasNewExercises(since covered: Set<String>) -> Bool {
        exerciseKeys.contains { key in
            !covered.contains(key) && !covered.contains { Self.sameExercise(key, $0) }
        }
    }

    /// Whether two captures show the same pixels, for pages where local OCR
    /// finds no question or blank lines. False when either has no frame sample.
    public func sameFrame(as other: Reading) -> Bool {
        pageFingerprint?.matches(other.pageFingerprint) ?? false
    }

    private static func marker(_ index: Int, in text: String) -> Range<String.Index>? {
        var from = text.startIndex, found: Range<String.Index>?
        for _ in 0...index {
            guard let next = text.range(of: Passage.blankMarker, range: from..<text.endIndex) else { return nil }
            found = next
            from = next.upperBound
        }
        return found
    }

    public var canExplain: Bool { includesImage || !excerpt.isEmpty }
    public var previewText: String {
        if !focus.isEmpty { return focus }
        if !questionLines.isEmpty { return questionLines.prefix(3).joined(separator: "\n") }
        return String(excerpt.prefix(500))
    }

    /// Keep page actions available during movement. Drop the sampled pointer
    /// and its crop when they no longer describe the user's current position.
    /// A whole-window frame describes the page, so it stays, without a ring.
    /// Lines that only a magnified pass around the pointer found go as well:
    /// the result is the same wherever the pointer was.
    public var pageOnly: Reading {
        var page = Reading(app: app, lines: usedChromeText ? lines : pageLines, pageLines: pageLines, pointer: nil)
        page.usedChromeText = usedChromeText
        page.windowFrame = windowFrame
        page.pageFingerprint = pageFingerprint
        return page
    }
    public var hasTarget: Bool { pointer != nil && (!focus.isEmpty || includesImage || targetFingerprint != nil) }
    public var targetLabel: String {
        if !blankLabel.isEmpty { return blankLabel }
        if !word.isEmpty { return word }
        if !focus.isEmpty { return focus }
        return includesImage && pointer != nil ? "Image near pointer" : ""
    }

    public func sameTarget(as other: Reading) -> Bool {
        guard hasTarget, other.hasTarget, focus == other.focus, word == other.word,
              blankIndex == other.blankIndex,
              let a = pointer, let b = other.pointer else { return false }
        if let first = targetRect, let second = other.targetRect {
            return abs(first.midX - second.midX) < 0.015 && abs(first.midY - second.midY) < 0.01
        }
        guard hypot(a.x - b.x, a.y - b.y) < 0.025 else { return false }
        if let targetFingerprint { return targetFingerprint.matches(other.targetFingerprint) }
        return crop == other.crop
    }

    /// A question or choice line is one item, whichever of its words is hovered.
    /// Other targets are compared exactly.
    public func sameItem(as other: Reading) -> Bool {
        guard pointerKind == .question || pointerKind == .choice, pointerKind == other.pointerKind,
              let a = lineRect, let b = other.lineRect else { return sameTarget(as: other) }
        return focus == other.focus && abs(a.midX - b.midX) < 0.015 && abs(a.midY - b.midY) < 0.01
    }

    public func samePage(as other: Reading) -> Bool {
        // Compared on the page pass alone. Text that exists only around the
        // pointer, from the magnified pass or Chrome's accessibility text,
        // comes and goes as the pointer moves over one unchanged page.
        guard app == other.app else { return false }
        let a = tokens, b = other.tokens
        if a.isEmpty && b.isEmpty {
            if let pageFingerprint { return pageFingerprint.matches(other.pageFingerprint) }
            return crop == other.crop
        }
        return Double(a.intersection(b).count) >= Double(a.union(b).count) * 0.78
    }
}

/// Lines in reading order within their page column, so that a question, its
/// wrapped lines and its choices can be found from any one of them.
private struct Exercises {
    let lines: [Passage]
    let texts: [String]
    private let numbered: [Bool], choice: [Bool]
    private let columns: [[Int]]
    private let place: [(column: Int, at: Int)]

    init(_ lines: [Passage]) {
        let texts = lines.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let numbered = texts.map(Reading.startsNumbered)
        var rows = [Int](repeating: 0, count: lines.count), row = 0
        var previous: CGRect?
        for i in lines.indices.sorted(by: { lines[$0].rect.midY < lines[$1].rect.midY }) {
            let rect = lines[i].rect
            if let previous, rect.midY - previous.midY > min(rect.height, previous.height) * 0.5 { row += 1 }
            rows[i] = row
            previous = rect
        }
        // Another column begins where numbered lines start well to the right of
        // the previous one. A row of choices under a full-width question is not
        // one: more lines run across that x than start at it.
        var starts: [CGFloat] = []
        for x in lines.indices.filter({ numbered[$0] }).map({ lines[$0].rect.minX }).sorted() {
            guard let last = starts.last else { starts.append(x); continue }
            guard x - last > 0.15 else { continue }
            let crossing = lines.filter { $0.rect.minX < x - 0.02 && $0.rect.maxX > x + 0.02 }.count
            if lines.filter({ abs($0.rect.minX - x) <= 0.02 }).count > crossing { starts.append(x) }
        }
        let column = lines.map { line in starts.lastIndex { $0 <= line.rect.minX + 0.02 } ?? 0 }
        var columns = [[Int]](repeating: [], count: max(1, starts.count))
        var place = [(column: Int, at: Int)](repeating: (0, 0), count: lines.count)
        for i in lines.indices.sorted(by: { (rows[$0], lines[$0].rect.minX) < (rows[$1], lines[$1].rect.minX) }) {
            place[i] = (column[i], columns[column[i]].count)
            columns[column[i]].append(i)
        }
        (self.lines, self.texts, self.numbered, self.columns, self.place) = (lines, texts, numbered, columns, place)
        choice = texts.map(Reading.startsChoice)
    }

    private func hint(_ i: Int) -> Bool { lines[i].hasBlank || Reading.endsQuestion(texts[i]) }

    /// A number alone is usually a list item or heading. It is an exercise when
    /// it asks something, or a question mark, a blank or several choices follow
    /// before the next number.
    func numberedQuestion(_ i: Int) -> Bool {
        guard numbered[i] else { return false }
        if hint(i) || Reading.asks(texts[i]) { return true }
        let (column, at) = place[i]
        let rest = columns[column][(at + 1)...].prefix(6).prefix { !numbered[$0] }
        return rest.contains(where: hint) || rest.filter { choice[$0] }.count >= 2
    }

    func isQuestion(_ i: Int) -> Bool { hint(i) || numberedQuestion(i) }

    /// "H. pylori" opens a sentence. An option has a sibling or sits under a question.
    func isChoice(_ i: Int) -> Bool {
        guard choice[i] else { return false }
        let (column, at) = place[i]
        if at > 0, hint(columns[column][at - 1]) { return true }
        return block(around: i).contains { $0 != i && choice[$0] }
    }

    // A hover on choice "C." or on a wrapped line needs the whole exercise:
    // from where it starts through its choices, stopping at the next exercise.
    func block(around i: Int) -> [Int] {
        let at = place[i].at, column = columns[place[i].column]
        var start = at
        if !numbered[i] {
            let above = (max(0, at - 12)..<at).reversed()
            if let found = above.first(where: { numbered[column[$0]] }) {
                start = found
            } else if var found = ([at] + above).first(where: { Reading.endsQuestion(texts[column[$0]]) }) {
                // An unnumbered question: include the lines it wrapped from.
                while found > 0, at - found < 12, wraps(column[found - 1], into: column[found]) { found -= 1 }
                start = found
            }
        }
        var end = at
        while end + 1 < column.count, end - at < 6, !numbered[column[end + 1]] { end += 1 }
        return Array(column[start...end])
    }

    private func wraps(_ a: Int, into b: Int) -> Bool {
        let upper = lines[a].rect, lower = lines[b].rect
        guard !choice[a], let last = texts[a].last, !".?!:。？！：".contains(last) else { return false }
        return lower.minY > upper.midY && lower.minY - upper.maxY < min(upper.height, lower.height)
    }
}

/// Automatic suggestions wait for both stable content and a stationary pointer.
/// Remember several recent targets so moving away and back doesn't repeat a tip.
/// Limits on automatic page requests. Kept across pages and windows: the
/// limits are on requests, not on pages.
public struct PagePacer: Sendable {
    private var starts: [Double] = []
    private var misses = 0
    public init() {}

    /// Seconds between two requests. Each reply in a row with nothing to answer
    /// doubles it, up to eight times, unless local recognition `detected` a
    /// question or blank line that has not been answered.
    public func interval(cooldown: Double, detected: Bool) -> Double {
        max(cooldown, 8) * (detected ? 1 : Double(1 << min(misses, 3)))
    }

    /// `input` is when the user last did something. After the first request
    /// another needs the user to have acted since it began, so a page that
    /// changes by itself is never sent again while nobody is there.
    public func allows(now: Double, cooldown: Double, detected: Bool, input: Double) -> Bool {
        guard let last = starts.last else { return true }
        return input > last && now - last >= interval(cooldown: cooldown, detected: detected)
            && (starts.count < 8 || now - starts[0] >= 120)
    }

    public mutating func didStart(now: Double) { starts = Array((starts + [now]).suffix(8)) }
    public mutating func didFinish(empty: Bool) { misses = empty ? misses + 1 : 0 }
    /// A request the user made: the next automatic one waits no longer than usual.
    public mutating func userAsked() { misses = 0 }
}

public struct SuggestionGate {
    public enum State: Equatable {
        case noTarget, settling, waiting(Int), seen, ready
    }
    public private(set) var state: State = .noTarget
    private var candidate: Reading?
    private var since = 0.0
    private var lastStart = -Double.infinity
    private var recent: [Reading] = []
    public init() {}

    public mutating func resetPage() {
        candidate = nil
        recent.removeAll()
        state = .noTarget
    }

    public mutating func observe(_ reading: Reading, now: Double, cooldown: Double) -> Bool {
        guard reading.hasTarget else {
            candidate = nil
            state = .noTarget
            return false
        }
        guard let previous = candidate, previous.samePage(as: reading), previous.sameItem(as: reading) else {
            candidate = reading.comparisonCopy
            since = now
            state = .settling
            return false
        }
        if now - since < 2 {
            state = .settling
        } else if recent.contains(where: { $0.samePage(as: reading) && $0.sameItem(as: reading) }) {
            state = .seen
        } else if now - lastStart < cooldown {
            state = .waiting(Int(ceil(cooldown - (now - lastStart))))
        } else {
            state = .ready
        }
        return state == .ready
    }

    public mutating func didStart(_ reading: Reading, now: Double) {
        lastStart = now
        recent = Array((recent + [reading.comparisonCopy]).suffix(10))
    }

    public mutating func discardUnanswered(_ reading: Reading) {
        if recent.last?.sameItem(as: reading) == true { recent.removeLast() }
    }
}
