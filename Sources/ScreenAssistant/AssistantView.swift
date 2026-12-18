import AppKit
import SwiftUI
import ReadingCore

private struct DragHandle: NSViewRepresentable {
    final class Handle: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {}
}

struct AssistantView: View {
    @ObservedObject var model: AssistantModel
    @Environment(\.colorScheme) var scheme
    private var dark: Bool { scheme == .dark }
    private var sharingNotice: String {
        switch model.imageMode {
        case .none: return "Visible page text goes to Azure OpenAI at \(model.endpointHost). Images stay local."
        case .pointer: return "Visible page text and an image of the area around the pointer go to Azure OpenAI at \(model.endpointHost)."
        case .window: return "A screenshot of the entire allowed window, with its visible text, is sent to Azure OpenAI at \(model.endpointHost). To keep images local, choose Settings → Send to Azure OpenAI → Page text only."
        }
    }
    private var automaticNotice: String {
        let scope = model.imageMode == .window ? "screenshot and text" : "text"
        return model.autoPage
            ? "Each page you bring up in an allowed app is sent once on its own, without a click or a hover (\(scope)), and again when new questions scroll into view. Turn off Answer the page automatically in Settings to send only what you point at or ask for."
            : "Content is sent when you hold the pointer on an item or ask."
    }
    /// A hover or manual request, as opposed to the page request that runs by itself.
    private var waiting: Bool { model.busy && !model.pageRunning }
    private var kindTag: String? {
        switch model.reading?.pointerKind {
        case .blank: return "Blank"
        case .question: return "Question"
        case .choice: return "Choice"
        case .text: return "Text"
        default: return nil
        }
    }
    private var answerable: Bool { [.blank, .question, .choice].contains(model.reading?.pointerKind ?? .none) }

    // OCR text is shown literally. Only the hovered slot gets a visible mark.
    private func marked(_ text: String) -> AttributedString {
        let parts = text.components(separatedBy: "[[BLANK]]")
        var result = AttributedString()
        for (index, part) in parts.enumerated() {
            result += AttributedString(part)
            guard index < parts.count - 1 else { break }
            var slot = AttributedString("\u{00A0}▢▢▢\u{00A0}")
            slot.foregroundColor = accent
            slot.backgroundColor = accent.opacity(0.2)
            slot.font = .system(size: 14, weight: .bold)
            result += slot
        }
        return result
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func tag(_ text: String, symbol: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol) }
            Text(text)
        }
        .font(.system(size: 10, weight: .bold)).foregroundStyle(accent)
        .padding(.horizontal, 7).padding(.vertical, 3).background(accent.opacity(0.13), in: Capsule())
    }
    private var accent: Color { dark ? Color(red: 0.49, green: 0.86, blue: 0.76) : Color(red: 0.04, green: 0.39, blue: 0.32) }
    private var paper: Color { dark ? Color(red: 0.095, green: 0.13, blue: 0.13) : Color(red: 0.975, green: 0.973, blue: 0.95) }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !model.collapsed {
                Divider()
                if model.settings {
                    SettingsView(model: model)
                } else if !model.observing {
                    welcome
                } else {
                    if !model.source.isEmpty { pointerStrip }
                    reader
                    composer
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(dark ? Color.white.opacity(0.94) : Color(red: 0.105, green: 0.16, blue: 0.15))
        .tint(accent)
        .background(paper.opacity(0.96))
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.14)).allowsHitTesting(false))
        .buttonStyle(.plain)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "book.pages.fill")
                .font(.system(size: 17, weight: .medium)).foregroundStyle(accent)
                .frame(width: 32, height: 32).background(accent.opacity(0.11), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(model.settings ? "Settings" : "Screen Assistant").font(.system(size: 13, weight: .semibold))
                    if !model.collapsed {
                        Text(ScreenAssistant.version).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }.lineLimit(1)
                HStack(spacing: 4) {
                    Circle().fill(model.observing ? accent : .secondary).frame(width: 6, height: 6)
                    Text(model.pageRunning ? "Answering this page…" : model.busy ? "Asking \(model.deploymentName)…" : model.answerError != nil ? "Auto answers paused" : model.status).lineLimit(1)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .overlay(DragHandle())
            Spacer(minLength: 0)
            if model.settings {
                Button("Done") { model.closeSettings() }.foregroundStyle(accent).bold()
            } else {
                if model.observing || model.collapsed {
                    symbol(model.observing ? "pause.fill" : "play.fill", model.observing ? "Pause" : "Start") { model.toggle() }
                }
                if !model.collapsed { symbol("slider.horizontal.3", "Settings") { model.configure() } }
                symbol(model.collapsed ? "arrow.up.left.and.arrow.down.right" : "minus",
                       model.collapsed ? "Expand" : "Collapse") { model.collapsed.toggle() }
            }
            Button { NSApp.terminate(nil) } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.red)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .fixedSize()
            .help("Stop reading and quit Screen Assistant")
            .accessibilityLabel("Quit Screen Assistant")
        }
        .padding(.horizontal, 12).frame(height: 56)
    }

    private func symbol(_ name: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 13, weight: .medium))
                .frame(width: 22, height: 26).contentShape(Rectangle())
        }.help(label).accessibilityLabel(label)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(dark ? Color.orange : .brown).font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        if model.needsPermission {
                            Button("Open Screen Recording settings ↗") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                    NSWorkspace.shared.open(url)
                                }
                            }.foregroundStyle(accent)
                        } else {
                            Button("Check settings") { model.configure() }.foregroundStyle(accent).bold()
                        }
                    } else {
                        Text("READING COMPANION").tracking(1.5).font(.system(size: 10, weight: .bold)).foregroundStyle(accent)
                        Text(model.autoPage ? "Answers as you read" : "Answers as you point")
                            .font(.system(size: 24, weight: .medium, design: .serif))
                        Text((model.autoPage ? "Click Start reading and bring a page forward in Chrome. Its questions and blanks are answered here after about two seconds, without a click. For one item, hold" : "Click Start reading, then hold")
                             + " the pointer over a question or a blank for two seconds. The answer appears here\(model.pointerBubble ? " and beside the pointer" : "").")
                            .font(.system(size: 14)).lineSpacing(3)
                    }
                    Label(sharingNotice, systemImage: model.imageMode == .window ? "macwindow" : "lock.shield")
                        .font(.system(size: 12, weight: .medium))
                    Text(automaticNotice).font(.system(size: 12)).lineSpacing(2)
                    Text("This includes private tabs and form text. The \(model.deploymentName) deployment processes it remotely and each request counts against its quota.")
                        .foregroundStyle(.secondary).font(.system(size: 12)).lineSpacing(2)
                    Button("Review allowed apps (\(model.allowed.count)) →") { model.configure() }
                        .font(.callout).foregroundStyle(accent)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.id(model.error)
            Button { model.start() } label: {
                Label(model.error == nil ? "Start reading" : "Try again", systemImage: "play.fill").font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity).frame(height: 40)
                    .foregroundStyle(paper).background(accent, in: RoundedRectangle(cornerRadius: 11))
                    .contentShape(Rectangle())
            }
        }.padding(20)
    }

    private var pointerStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(model.source, systemImage: "cursorarrow").lineLimit(1)
                if let p = model.pointerPosition {
                    Text("x \(Int(p.x))  y \(Int(p.y))").monospacedDigit()
                        .help("Pointer position in points from the top left of this window")
                }
                Spacer()
                if model.usedChromeText {
                    Text("Chrome text").help("Static webpage text under the pointer via Accessibility")
                } else if let count = model.lineCount {
                    Text("\(count) lines").help("Lines of text recognized in this window")
                }
                if model.imageMode != .none && !model.usedChromeText {
                    Image(systemName: model.imageMode == .window ? "macwindow" : "crop").help(sharingNotice)
                }
            }.font(.system(size: 10, weight: .semibold)).foregroundStyle(accent)
            HStack {
                Text(model.focusLabel.isEmpty ? "Point to text" : model.focusLabel)
                    .font(.system(size: 13, weight: .medium)).lineLimit(1)
                    .help(model.focusLabel)
                Spacer()
                if let kindTag, !model.focusLabel.isEmpty { tag(kindTag) }
                Button(answerable ? "Answer now" : "Explain") { model.explainNow() }
                .help("Ask about the item under the pointer")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(paper).padding(.horizontal, 10).padding(.vertical, 5)
                .background(accent, in: Capsule())
                .disabled(waiting || model.focusLabel.isEmpty)
                .opacity(waiting || model.focusLabel.isEmpty ? 0.45 : 1)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10).background(accent.opacity(0.06))
    }

    @ViewBuilder private var recognizedText: some View {
        if let page = model.reading, !page.excerpt.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Label(page.focus.isEmpty ? (page.questionLines.isEmpty ? "Recognized text" : "Questions found") :
                        "Under the pointer", systemImage: "text.viewfinder")
                    .font(.caption.bold()).foregroundStyle(accent)
                Text(page.focus.isEmpty ? AttributedString(page.previewText) :
                        marked(page.focusMarked.isEmpty ? page.focus : page.focusMarked))
                    .font(.system(size: 14)).lineSpacing(2).lineLimit(4).textSelection(.enabled)
                DisclosureGroup("Show page text") {
                    Text(verbatim: page.excerpt)
                        .font(.system(size: 13)).lineSpacing(2).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                }.font(.caption).foregroundStyle(.secondary)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func itemRows(_ items: [Advice.Item]) -> some View {
        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("\(index + 1).").foregroundStyle(accent).bold().monospacedDigit()
                VStack(alignment: .leading, spacing: 2) {
                    (Text(item.label.isEmpty ? "" : item.label + " · ").foregroundStyle(.secondary)
                        + Text(item.answer).bold())
                        .textSelection(.enabled)
                    if !item.reason.isEmpty {
                        Text(item.reason).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }.font(.system(size: 13)).lineSpacing(2)
        }
    }

    // The automatic answers for the visible page. They stay while hover answers
    // come and go above, and while a newer run is on its way.
    @ViewBuilder private var pageSection: some View {
        if model.pageAnswer != nil || model.pageRunning || (model.pageEmpty && model.autoPage) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Label("On this page", systemImage: "list.bullet.rectangle")
                        .font(.caption.bold()).foregroundStyle(accent)
                    if model.pageRunning {
                        ProgressView().controlSize(.mini)
                        Text(model.pageAnswer == nil ? "Answering this page…" : "Updating…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if let page = model.pageAnswer { copyButton(page.summary, "Copy all answers") }
                }
                if let page = model.pageAnswer {
                    itemRows(page.items)
                    if !page.explanation.isEmpty {
                        Text(page.explanation).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                } else if !model.pageRunning {
                    Text("No questions or blanks found on this page.").font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            .padding(11).frame(maxWidth: .infinity, alignment: .leading)
            .background(accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var reader: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                if let error = model.answerError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(dark ? Color.orange : .brown)
                    Text("Local reading continues. Ask again to resume automatic answers.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if waiting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for an answer…").font(.callout)
                    }
                }
                if model.chromeFallbackAvailable && !model.usedChromeText && !waiting {
                    if !model.chromeTextEnabled || model.chromeNeedsAccess {
                        Button(model.chromeNeedsAccess ? "Open Accessibility settings" : "Use Chrome text") {
                            model.setChromeText(true)
                        }.foregroundStyle(accent).bold()
                        Text("Optional. Allow Accessibility to read static webpage text under the pointer and send it to Azure OpenAI for this session.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Chrome text enabled. Hover over a paragraph in the active tab.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if model.lineCount == 0 && !waiting && !model.ready {
                    Image(systemName: "text.viewfinder").font(.title).foregroundStyle(accent)
                    Text(model.blankCapture ? "Capture looks blank" : "No text detected")
                        .font(.system(size: 21, weight: .medium, design: .serif))
                    if model.blankCapture {
                        Text("The captured window looks like a single color. Click inside a normal webpage and try another window if this persists. Protected content can appear blank.")
                    } else {
                        Text("The window is visible, but local text recognition found no words. Hold the pointer over text while it retries, or choose Text + whole window to send a screenshot of the window to Azure OpenAI.")
                        Button("Image settings") { model.configure() }.foregroundStyle(accent).bold()
                    }
                } else if let last = model.history.last, !waiting {
                    if !last.target.isEmpty && last.target != model.focusLabel {
                        Text("Previous focus · " + last.target).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    result(last)
                    if !last.answer.suggestions.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("Try next").font(.callout).bold().foregroundStyle(accent)
                            ForEach(Array(last.answer.suggestions.prefix(2).enumerated()), id: \.offset) { index, idea in
                                HStack(alignment: .firstTextBaseline, spacing: 7) {
                                    Text("\(index + 1).").foregroundStyle(accent).bold()
                                    Text(idea).textSelection(.enabled)
                                }.font(.system(size: 13)).lineSpacing(2)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(11)
                            .background(accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if !last.answer.related.isEmpty {
                        Divider()
                        Text("Explore next").font(.caption).bold().foregroundStyle(.secondary)
                        ForEach(Array(last.answer.related.prefix(2).enumerated()), id: \.offset) { _, term in
                            Button { model.submit("Explain the connection to " + term) } label: {
                                Label(term, systemImage: "arrow.turn.down.right").foregroundStyle(accent)
                            }.disabled(waiting)
                        }
                    }
                    if model.history.count > 1 {
                        DisclosureGroup("Earlier on this page") {
                            ForEach(Array(model.history.dropLast().reversed().enumerated()), id: \.offset) { _, exchange in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(exchange.question.isEmpty ? exchange.answer.topic : exchange.question).bold()
                                    Text(exchange.answer.summary).textSelection(.enabled)
                                }.padding(.vertical, 5)
                            }
                        }.font(.callout)
                    }
                } else if !model.ready && !waiting {
                    Image(systemName: "text.viewfinder")
                        .font(.system(size: 27)).foregroundStyle(accent).padding(.top, 12)
                    Text(model.source.isEmpty ? model.status : "Point to a question or blank")
                        .font(.system(size: 21, weight: .medium, design: .serif))
                    Text(model.source.isEmpty ? (model.windowHint.isEmpty ? "Bring Chrome or another allowed app to the front." : model.windowHint) :
                            "Hold the pointer on a question or a blank for two seconds to see its answer.")
                        .foregroundStyle(.secondary).lineSpacing(3)
                    if model.source.isEmpty && !model.windowHint.isEmpty {
                        Button("Review allowed apps") { model.configure() }.foregroundStyle(accent)
                    }
                }
                pageSection
                recognizedText
                if model.ready && model.history.isEmpty && !model.busy && model.answerError == nil
                    && model.pageAnswer == nil && !model.pageEmpty {
                    Text(model.autoPage ? "Answers for this page appear here once it has been still for two seconds. Hover a question or a blank for its answer beside the pointer."
                         : "Hover a question or a blank to get its answer, or choose Answer questions or Fill blanks for the whole page.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }
        .defaultScrollAnchor(.top)
        .id(model.history.last?.answer.summary)
    }

    @ViewBuilder private func result(_ last: Exchange) -> some View {
        let advice = last.answer
        HStack(spacing: 6) {
            tag(advice.badge, symbol: advice.badgeSymbol)
            if !last.question.isEmpty {
                Text(last.question).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        if !advice.topic.isEmpty {
            Text(advice.topic).font(.system(size: 16, weight: .medium, design: .serif)).textSelection(.enabled)
        }
        if !advice.answer.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Text(advice.answer).font(.system(size: 22, weight: .semibold)).lineSpacing(2)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                copyButton(advice.answer, "Copy answer")
            }
            .padding(11).frame(maxWidth: .infinity, alignment: .leading)
            .background(accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        }
        if !advice.explanation.isEmpty {
            Text(advice.explanation).font(.system(size: 15)).lineSpacing(4).textSelection(.enabled)
        }
        if !advice.items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                itemRows(advice.items)
                HStack {
                    Spacer()
                    copyButton(advice.summary, "Copy all answers")
                }
            }
            .padding(11).frame(maxWidth: .infinity, alignment: .leading)
            .background(accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func copyButton(_ text: String, _ label: String) -> some View {
        Button { copy(text) } label: {
            Image(systemName: "doc.on.doc").font(.system(size: 12)).foregroundStyle(accent)
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }.help(label).accessibilityLabel(label)
    }

    private var composer: some View {
        VStack(spacing: 11) {
            // The narrowest panel has no room for a separate Summarize button.
            ViewThatFits(in: .horizontal) {
                actions(compact: false)
                actions(compact: true)
            }
            HStack {
                TextField("Ask about this page…", text: $model.question)
                    .textFieldStyle(.plain).onSubmit { model.ask() }
                Button { model.ask() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 22)).foregroundStyle(accent)
                }.disabled(model.question.isEmpty || !model.canAsk).accessibilityLabel("Send question")
            }
            .padding(.horizontal, 11).frame(height: 40)
            .background(.background.opacity(0.8), in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.10)))
        }
        .disabled(!model.ready).padding([.bottom, .horizontal], 15).padding(.top, 6)
    }

    private func actions(compact: Bool) -> some View {
        HStack(spacing: 5) {
            primary("Answer questions", LessonRequest.answerPage, "Answer the questions on the visible page")
            primary("Fill blanks", LessonRequest.fillBlanks, "Fill in the blanks on the visible page")
            if !compact { quick("Summarize", "Summarize the visible page.") }
            Menu("More") {
                if compact { Button("Summarize") { model.submit("Summarize the visible page.") } }
                Button("Explain more") { model.submit("Explain the current concept in more detail.") }
                Button("Example") { model.submit("Give me a concrete example.") }
            }
            .menuStyle(.borderlessButton).fixedSize().font(.caption).foregroundStyle(accent)
            .disabled(!model.canAsk)
            Spacer(minLength: 0)
        }.lineLimit(1)
    }

    private func primary(_ title: String, _ prompt: String, _ help: String) -> some View {
        Button(title) { model.submit(prompt) }
            .font(.system(size: 12, weight: .semibold)).fixedSize()
            .foregroundStyle(paper).padding(.horizontal, 10).padding(.vertical, 7)
            .background(accent, in: Capsule()).contentShape(Capsule())
            .disabled(!model.canAsk).help(help)
    }

    private func quick(_ title: String, _ prompt: String) -> some View {
        Button { model.submit(prompt) } label: {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(accent).fixedSize()
                .padding(.horizontal, 9).padding(.vertical, 6).background(accent.opacity(0.09), in: Capsule())
        }.disabled(!model.canAsk)
    }
}
