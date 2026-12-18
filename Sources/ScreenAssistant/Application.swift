import AppKit
import Carbon
import SwiftUI
import Combine
import ReadingCore

// The panel normally floats above a different, active application.
private final class PanelHost: NSHostingView<AssistantView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class ReadingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let key = event.charactersIgnoringModifiers,
           let action = ["a": "selectAll:", "x": "cut:", "c": "copy:", "v": "paste:", "z": "undo:"][key] {
            return NSApp.sendAction(Selector(action), to: firstResponder, from: self)
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let model = AssistantModel()
    private let panel = ReadingPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 530),
        styleMask: [.nonactivatingPanel, .resizable, .borderless], backing: .buffered, defer: false)
    private var item: NSStatusItem!
    private var toggleItem: NSMenuItem!
    private var subscriptions = Set<AnyCancellable>()
    private var normalSize = NSSize(width: 380, height: 530)
    private var shortcut: EventHotKeyRef?
    private let bubble = PointerBubble()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        panel.title = "Screen Assistant"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        // The title's DragHandle handles dragging. Let the controls receive clicks.
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        model.panel = panel
        let host = PanelHost(rootView: AssistantView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        addMenu()
        registerShortcut()
        model.$observing.sink { [weak self] active in
            self?.item.button?.image = NSImage(systemSymbolName: active ? "book.fill" : "book",
                                                accessibilityDescription: active ? "Reading" : "Paused")
            self?.toggleItem.title = active ? "Pause Reading" : "Start Reading"
        }.store(in: &subscriptions)
        model.$collapsed.sink { [weak self] in self?.resize(collapsed: $0) }.store(in: &subscriptions)
        // Read after the change lands. The bubble also depends on the minimized state and newest result.
        model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in
            guard let self else { return }
            self.bubble.update(self.model.shownBubble)
        }.store(in: &subscriptions)
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(activeAppChanged(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification] {
            center.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        anchor()
        panel.orderFrontRegardless()
        if CommandLine.arguments.contains("--bubble-test") {
            bubble.update(BubbleContent(full: Advice(shouldDisplay: true, kind: "answer", topic: "Sample", answer: "B. Nitrogen",
                explanation: "Nitrogen makes up about 78% of the air.",
                items: [.init(label: "1.", answer: "Paris"), .init(label: "2.", answer: "4")]), updating: false))
            return
        }
        if CommandLine.arguments.contains("--confirm-launch") {
            Task { [weak self] in
                guard let self, self.panel.isVisible else { return }
                let pid = ProcessInfo.processInfo.processIdentifier
                func report(_ result: String) {
                    FileHandle.standardOutput.write(Data("Screen Assistant \(ScreenAssistant.version) \(result)\n".utf8))
                }
                guard CommandLine.arguments.contains("--read") else { return report("ready \(pid)") }
                // Reading needs the key, and macOS may be asking the user about the
                // Keychain. Tell the launcher to keep waiting instead of timing out.
                if self.model.loadingKey {
                    report("keychain \(pid)")
                    await self.model.keyLoaded()
                }
                self.model.start()
                report(self.model.observing ? "reading \(pid)" : "blocked \(pid) \(self.model.error ?? self.model.status)")
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    private func addMenu() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.addItem(withTitle: "Show Screen Assistant", action: #selector(show), keyEquivalent: "")
        toggleItem = menu.addItem(withTitle: "Start Reading", action: #selector(toggle), keyEquivalent: "")
        menu.addItem(withTitle: "Move to Bottom Right", action: #selector(anchor), keyEquivalent: "")
        menu.addItem(withTitle: "Settings…", action: #selector(configure), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Screen Assistant", action: #selector(quit), keyEquivalent: "q")
        for entry in menu.items where !entry.isSeparatorItem { entry.target = self }
        item.menu = menu
    }

    private func registerShortcut() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.toggle() }
            return noErr
        }, 1, &spec, nil, nil)
        guard result == noErr else { return }
        let id = EventHotKeyID(signature: 0x52454144, id: 1)
        model.shortcutAvailable = RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(cmdKey | shiftKey | optionKey),
            id, GetApplicationEventTarget(), 0, &shortcut) == noErr
    }

    private func resize(collapsed: Bool) {
        let original = panel.frame
        if collapsed { normalSize = original.size }
        let size = collapsed ? NSSize(width: 260, height: 56) : normalSize
        panel.minSize = collapsed ? size : NSSize(width: 326, height: 376)
        panel.maxSize = collapsed ? size : NSSize(width: 590, height: 850)
        let frame = NSRect(x: original.maxX - size.width, y: original.minY, width: size.width, height: size.height)
        panel.setFrame(panel.constrainFrameRect(frame, to: panel.screen), display: true)
    }

    @objc private func anchor() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: frame.maxX - panel.frame.width - 18, y: frame.minY + 18))
    }

    @objc private func activeAppChanged(_ note: Notification) {
        model.appChanged(to: note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
    }
    @objc private func suspend() { model.pause() }
    @objc private func toggle() { model.toggle() }
    @objc private func configure() { show(); model.configure() }
    @objc private func show() { model.collapsed = false; panel.orderFrontRegardless() }
    @objc private func quit() { NSApp.terminate(nil) }

    func applicationWillTerminate(_ notification: Notification) {
        model.pause()
        bubble.update(nil)
        if let shortcut { UnregisterEventHotKey(shortcut) }
    }
}


@main
struct ScreenAssistant {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
