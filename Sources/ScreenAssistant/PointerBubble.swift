import AppKit
import ReadingCore
import SwiftUI

extension Advice {
    var badge: String {
        switch kind {
        case "answer": return "Answer"
        case "blank": return "Fills the blank"
        default: return "Explanation"
        }
    }
    var badgeSymbol: String {
        switch kind {
        case "answer": return "checkmark.circle.fill"
        case "blank": return "rectangle.and.pencil.and.ellipsis"
        default: return "lightbulb.fill"
        }
    }
}

/// What the tooltip beside the pointer shows. An empty badge is the waiting state.
struct BubbleContent: Equatable {
    var badge = ""
    var symbol = ""
    var answer = ""
    var reason = ""
    var items: [Advice.Item] = []
    var full = false
    var updating = false
    var thinking: Bool { badge.isEmpty }

    /// The whole result, for when the panel is minimized and this is the only display.
    init?(full advice: Advice, updating: Bool) {
        self.init(advice)
        if advice.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !advice.items.isEmpty {
            answer = ""
            reason = advice.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        items = advice.items
        full = true
        self.updating = updating
    }

    init() {}

    init?(_ advice: Advice) {
        let parts = [advice.answer, advice.explanation, advice.topic]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let lead = parts.first(where: { !$0.isEmpty }) else { return nil }
        badge = advice.badge
        symbol = advice.badgeSymbol
        answer = lead
        reason = parts[0].isEmpty ? "" : parts[1]
    }
}

private struct BubbleView: View {
    let content: BubbleContent
    @Environment(\.colorScheme) private var scheme
    private var accent: Color {
        scheme == .dark ? Color(red: 0.49, green: 0.86, blue: 0.76) : Color(red: 0.04, green: 0.39, blue: 0.32)
    }

    var body: some View {
        Group {
            if content.thinking {
                Text(verbatim: "…").font(.system(size: 15, weight: .bold)).foregroundStyle(accent)
                    .padding(.horizontal, 10).padding(.vertical, 3)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Label(content.badge + (content.updating ? " · updating…" : ""), systemImage: content.symbol)
                        .font(.system(size: 10, weight: .bold)).foregroundStyle(accent)
                    if !content.answer.isEmpty {
                        Text(verbatim: content.answer).font(.system(size: 15, weight: .semibold))
                            .lineLimit(content.full ? 6 : 3).fixedSize(horizontal: false, vertical: true)
                    }
                    if !content.reason.isEmpty {
                        Text(verbatim: content.reason).font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(content.full ? 6 : 1).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(content.items.prefix(12).enumerated()), id: \.offset) { _, item in
                        (Text(verbatim: item.label + "  ").foregroundStyle(.secondary) + Text(verbatim: item.answer).bold())
                            .font(.system(size: 12)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    if content.items.count > 12 {
                        Text("+\(content.items.count - 12) more in the panel").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                // A fixed width lets the hosting view measure the wrapped height.
                .frame(width: content.full ? 340 : content.answer.count + content.reason.count < 40 ? 190 : 300,
                       alignment: .leading)
                .padding(.horizontal, 11).padding(.vertical, 8)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(accent.opacity(0.45)))
        .accessibilityHidden(true)
    }
}

private final class BubblePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// A click-through tooltip that follows the pointer while an answer is current.
@MainActor
final class PointerBubble {
    private let panel = BubblePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: true)
    private let host = NSHostingController(rootView: BubbleView(content: BubbleContent()))
    private var timer: Timer?
    private var shown: BubbleContent?

    init() {
        panel.ignoresMouseEvents = true
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .none
        host.sizingOptions = []
        panel.contentView = host.view
    }

    func update(_ content: BubbleContent?) {
        guard content != shown else { return }
        shown = content
        guard let content else {
            timer?.invalidate()
            timer = nil
            panel.orderOut(nil)
            return
        }
        host.rootView = BubbleView(content: content)
        // The hosting view's fittingSize is zero once its sizing options are off.
        let size = host.sizeThatFits(in: NSSize(width: 600, height: 1400))
        panel.setContentSize(size.width > 1 && size.height > 1 ? size : NSSize(width: 340, height: 90))
        place()
        panel.orderFrontRegardless()
        guard timer == nil else { return }
        let follow = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        // Keep following while a menu or a drag runs its own event loop.
        RunLoop.main.add(follow, forMode: .common)
        timer = follow
    }

    // Hovering above the pointer, moved below it only when there is no room
    // above, so the bubble never covers what is being pointed at.
    private func place() {
        let mouse = NSEvent.mouseLocation
        guard let area = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.visibleFrame
        else { return }
        let size = panel.frame.size, gap: CGFloat = 14, edge: CGFloat = 4
        var x = mouse.x - size.width / 2
        var y = mouse.y + gap
        if y + size.height > area.maxY - edge { y = mouse.y - gap - 10 - size.height }
        x = max(area.minX + edge, min(x, area.maxX - edge - size.width))
        y = max(area.minY + edge, min(y, area.maxY - edge - size.height))
        let origin = NSPoint(x: x.rounded(), y: y.rounded())
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }
}
