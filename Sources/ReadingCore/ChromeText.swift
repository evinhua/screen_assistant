import ApplicationServices
import Foundation

/// Optional fallback for a missed Chrome page. Only hit-test the foreground
/// process and accept static text fully inside the focused web viewport.
enum ChromeText {
    static func passage(window: WindowTarget, point: CGPoint) -> Passage? {
        guard AXIsProcessTrusted(), window.bounds.contains(point), !Task.isCancelled else { return nil }
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard attribute(app, kAXFrontmostAttribute) as? Bool == true,
              let focused = element(app, kAXFocusedWindowAttribute),
              let frame = bounds(focused), matches(frame, window.bounds) else { return nil }

        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              let hit else { return nil }
        AXUIElementSetMessagingTimeout(hit, 0.2)
        var pid: pid_t = 0
        guard AXUIElementGetPid(hit, &pid) == .success, pid == window.pid,
              attribute(hit, kAXRoleAttribute) as? String == kAXStaticTextRole,
              let owner = element(hit, kAXWindowAttribute), CFEqual(owner, focused),
              let box = bounds(hit), box.contains(point), window.bounds.contains(box),
              insideWebPage(hit, box: box), !Task.isCancelled,
              let text = attribute(hit, kAXValueAttribute) as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf16.count <= 1600 else { return nil }
        let rect = CGRect(x: (box.minX - frame.minX) / frame.width,
                          y: (box.minY - frame.minY) / frame.height,
                          width: box.width / frame.width, height: box.height / frame.height)
        var words: [Passage.Word] = []
        var position = point
        var range = CFRange()
        var answer: CFTypeRef?
        if let parameter = AXValueCreate(.cgPoint, &position),
           AXUIElementCopyParameterizedAttributeValue(hit, kAXRangeForPositionParameterizedAttribute as CFString,
                                                       parameter, &answer) == .success,
           let answer, CFGetTypeID(answer) == AXValueGetTypeID(),
           AXValueGetValue(answer as! AXValue, .cfRange, &range),
           let word = word(in: text, offset: range.location) {
            // This passage is valid for this exact hit test, never for another point.
            words = [.init(text: word, rect: rect)]
        }
        return Passage(text, rect, words: words)
    }

    static func matches(_ actual: CGRect, _ expected: CGRect) -> Bool {
        abs(actual.minX - expected.minX) <= 2 && abs(actual.minY - expected.minY) <= 2 &&
        abs(actual.maxX - expected.maxX) <= 2 && abs(actual.maxY - expected.maxY) <= 2
    }

    static func word(in text: String, offset: Int) -> String? {
        guard offset >= 0, offset < text.utf16.count else { return nil }
        var result: String?
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, range, _, stop in
            if NSLocationInRange(offset, NSRange(range, in: text)) {
                result = word
                stop = true
            }
        }
        return result
    }

    static func allowsAncestor(_ role: String) -> Bool {
        ![kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXWindowRole, "AXSearchField"].contains(role)
    }

    private static func insideWebPage(_ hit: AXUIElement, box: CGRect) -> Bool {
        var node = hit
        for _ in 0..<24 {
            guard !Task.isCancelled, let parent = element(node, kAXParentAttribute) else { return false }
            AXUIElementSetMessagingTimeout(parent, 0.2)
            guard let role = attribute(parent, kAXRoleAttribute) as? String, allowsAncestor(role),
                  attribute(parent, "AXEditable") as? Bool != true else { return false }
            if role == "AXWebArea" { return bounds(parent)?.contains(box) == true }
            node = parent
        }
        return false
    }

    private static func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ node: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(node, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func bounds(_ node: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = attribute(node, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let extent = attribute(node, kAXSizeAttribute), CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
